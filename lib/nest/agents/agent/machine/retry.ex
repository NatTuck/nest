defmodule Nest.Agents.Agent.Machine.Retry do
  @moduledoc """
  The provider-failure funnel: what the agent does when a model call fails
  (issue #237).

  Split out of `Machine.Transitions` for the same reason `Compaction`,
  `Failure` and `Stopping` are — the transition table is at the credo
  source-file cap — and because the decision deserves one home: this is the
  only module that knows a failure's fate.

  ## The three outcomes

    * **retry now** — `error/3` is called with `retryable?: true` and the
      schedule has an entry left: the machine enters the busy `:retrying` phase
      and arms a `:retry_timer`. Nothing is appended, so the request can be
      re-sent exactly as it was.
    * **retry** — `resend/1`, reached by the timer and by the operator's Retry
      button alike. It re-enters `:generating` and emits `:iterate`, which
      re-validates the tail and dispatches a request rebuilt from the message
      list as it stands: `Turn.prepare/1` rebuilds `work.ctx` on every settle, so
      there is nothing to stash.

      For a **stream failure** — the path that matters, and the one this issue
      is about — nothing was appended, so that is byte-for-byte the *same*
      request. The one exception is `Response.branch(:empty_assistant, …)`,
      which runs its `base` actions (metrics, api-log sequences, and
      `notice_plan/2`'s appends) *before* calling `error/3`: a retry of an empty
      reply can therefore carry a notice pair the failed attempt did not have.
      That is a notice, not a transcript change, and it is left as-is
      deliberately — reordering the actions to avoid it would be a behaviour
      change for no benefit.
    * **jam** — `Phase.block(:llm_failed)`, either because the failure is not
      retryable or because the schedule is spent. A jam is a *blocked* phase: it
      gives up any reply the turn owed, refuses new work through the same
      `Machine.blocked_phases/0` path every other blocked phase uses, and needs
      an operator — Retry (another `resend/1`, with a fresh budget) or Dismiss
      (`dismiss/1`, the terminal heal back to `:idle`).

  ## Why a non-transient failure jams and a transient one does not

  A transient failure is one another attempt could plausibly survive, so the
  agent keeps the turn: it stays busy, still owes its reply, and tries again. A
  401 or a 400 fails identically however many times it is sent, and a spent
  budget already told us the provider is not coming back — so the agent stops
  burning calls and asks a human. That distinction lives in
  `Nest.LLM.Runner.retryable?/1`, and it is the reason a jam exists at all: the
  agent has nothing left to try, which is exactly what "blocked" means here.

  ## The partial is not persisted

  An attempt that may be retried cannot persist the text it streamed: that would
  extend the message list and make the re-send a *different* request. So a failed
  attempt's partial is shown live (the deltas are already on the wire) and then
  dropped, and the transcript records responses rather than attempts. The banner
  says so, so the text does not simply vanish unexplained.
  """

  alias Nest.Agents.Agent.Config
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Phase
  alias Nest.Agents.Agent.Turn.Terminal

  # The `[Source: …]` tag the banner and the server log pair on, so a user can
  # paste it and we can grep for the matching stack.
  @source "Machine.Retry.error/3"

  @doc """
  Record a provider failure and decide its fate.

  `message` is the user-facing text (`Runner.format_error/1`'s output) and
  `retryable?` the classification (`Runner.retryable?/1`). The failure is
  recorded on the machine either way, so the jam that follows an unretryable
  failure carries the same message the retry path would have shown.
  """
  @spec error(Machine.t(), String.t(), boolean()) :: {:ok, [Machine.action()], Machine.t()}
  def error(m, message, retryable?) do
    delays = Config.configured_llm_retry_delays_ms()
    attempt = m.work.retry_attempt + 1
    work = %{m.work | retry_attempt: attempt}

    failure = %{message: message, source: @source, timer: nil}

    # The attempt's stream is abandoned, not finalized: its text is not a
    # response, so the accumulator is dropped rather than persisted. The frame
    # that follows tells the client the same thing, so the text disappears on
    # both sides for a stated reason.
    abandon = {:abandon_stream}
    broadcast = {:broadcast, {:turn_error, message, @source}, nil}

    if retryable? and attempt <= length(delays) do
      delay = Enum.at(delays, attempt - 1)

      {:ok, [abandon, broadcast, {:arm_timer, delay, :retry_timer}],
       Phase.enter(%{m | work: work, failure: failure}, :chat, :retrying)}
    else
      # `Phase.block/4` prepends the reply give-up to the site's own actions: a
      # jammed agent will not answer, so whoever is waiting must be told.
      Phase.block(%{m | work: work, failure: failure}, :llm_failed, :llm_failed, [
        abandon,
        broadcast
      ])
    end
  end

  @doc """
  Re-send the existing request: the one transition behind both the automatic
  retry and the operator's Retry button.

  The machine re-enters `:generating` with an `:iterate`, and
  `Transitions.iterate/1` re-validates the tail and dispatches the identical
  `work.ctx`. `Phase.enter/4` clears `failure` on the way in, which is right:
  what the *wire* sees is phase-gated anyway (`Machine.current_failure/1`), so
  the banner goes away while the attempt is in flight and comes back if it
  fails. The attempt *count* is on `work`, which `enter/4` does not touch, so
  the budget is per turn rather than per dispatch.
  """
  @spec resend(Machine.t()) :: {:ok, [Machine.action()], Machine.t()}
  def resend(m) do
    # A retry is not tool work: `do_dispatch_http/1` increments `iteration` and
    # `max_iterations` bounds the *tool* loop, so back the counter off by one and
    # let the dispatch's own increment undo it. Otherwise a user clicking Retry
    # could end the turn with "Max tool iterations reached".
    work = %{m.work | iteration: m.work.iteration - 1}

    {:ok, [:iterate], Phase.enter(%{m | work: work}, :chat, :generating, :http)}
  end

  @doc """
  The operator's Dismiss: close the jammed turn and go back to idle.

  `{:unblocked}`'s `:llm_failed` clause calls this. The `{:finalize, …}` action
  is the same terminal heal a stop uses, so the open tail (the user's own row —
  nothing was appended while the call was failing) is closed with one
  `idle_bridge_ack`, or with nothing at all when the tail is already an
  assistant. That makes Dismiss idempotent.
  """
  @spec dismiss(Machine.t()) :: {:ok, [Machine.action()], Machine.t()}
  def dismiss(m) do
    Phase.rest(m, :chat, :unblocked, [
      {:finalize, Terminal.error_metadata()},
      {:drain_inbox}
    ])
  end
end
