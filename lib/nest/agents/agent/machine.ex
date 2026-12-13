defmodule Nest.Agents.Agent.Machine do
  @moduledoc """
  The Agent's single, explicit, in-process turn state machine.

  This module is the *pure* core: it owns the phase vocabulary, the
  event vocabulary, the action vocabulary, the transition function, the
  observable-status derivation, and the invariant check. `step/2` is the
  only transition function and the only turn-decision authority; it is
  dispatched by `Nest.Agents.Agent.Machine.Transitions`.

  ## Observable vs internal state

  Anything observable (the UI, other agents, the channel/protocol) is
  explicit state here and is *derived* from `(kind, phase)` via
  `status_for/1` — never mirrored. Purely internal working set
  (`worker_ref`, `iteration`, `entry`) is allowed to be opaque.

  ## Kinds and phases

  `kind` is `:chat` or `:compaction`. A chat turn alternates
  `:generating` (an LLM call is in flight) and `:executing_tools` (a
  tool worker is in flight). A compaction is `:generating` then
  `:committing`. `:stopping` is the terminal-preemption phase. The
  blocked phases are user-actionable stalls.

  ## Drift protection

  The behavior contract for this module lives in its tests, not in this
  moduledoc (see `test/nest/agents/agent/machine_test.exs`). Per-behavior
  intent is recorded there as inline `#` comments adjacent to the
  assertion, so a line-range read of the code cannot see the code without
  the intent. This moduledoc carries no transition table.

  `step/2` returns:

    * `{:ok, actions, new_state}` — a defined transition
    * `{:ignore, reason, state}` — a declared event with intentionally
      no effect in this phase
    * `:quarantine` — an undeclared event tag (drift)
  """

  alias Nest.Agents.Agent.Config
  alias Nest.Agents.Agent.Machine.Children
  alias Nest.Agents.Agent.Machine.Transitions

  # The blocked phases are terminal-ish stalls that require an external
  # action (change model, repair, retry, acknowledge) to leave.
  #
  # `:llm_failed` is the one an agent puts *itself* in: a provider call it
  # cannot retry any further — a non-transient error, or a transient one whose
  # retries are spent. It is blocked rather than idle because there is nothing
  # the agent can do (the retry is spent; whether to try again is the operator's
  # decision), and blocked rather than `:retrying` because `:retrying` is still
  # going to answer. `Machine.Retry` is the only door in, and it is where the
  # transient/non-transient split is decided.
  @blocked [
    :needs_repair,
    :model_missing,
    :context_overflow,
    :compaction_failed,
    :compaction_loop_detected,
    :llm_failed
  ]

  # `:retrying` is the one *busy* phase with no worker: the agent is between
  # attempts, waiting out a backoff. It still owes its reply and will still
  # answer, so it is not blocked (no give-up), and it queues arrivals like any
  # busy phase (`Inbox.busy_status?/1`).
  @phases [:idle, :generating, :executing_tools, :retrying, :committing, :stopping | @blocked]

  # The declared event vocabulary. A tag not in this list is quarantined
  # by `step/2`; a tag in this list must be classified for every phase by
  # the transition-coverage test.
  @events [
    :chat_request,
    :iterate,
    :inbox_drain,
    :http_ok,
    :http_error,
    :worker_crashed,
    :worker_down,
    :worker_started,
    :worker_start_failed,
    :llm_error,
    :append_result,
    :preflight_result,
    :stop,
    :stop_timer,
    :retry_timer,
    :timer_armed,
    :commit_done,
    :commit_error,
    :retry_compaction,
    :retry_llm,
    :compact_request,
    :loop_ack,
    :blocked,
    :unblocked,
    :workspace_notice,
    :model_notice,
    :tool_results,
    :reply_sent,
    :child_spawned,
    :child_completed,
    :child_failed,
    :child_terminated,
    :abandon_child
  ]

  # The declared action vocabulary. Every action must have a `Turn.Executor`
  # clause (pinned by `guard_test.exs`); `:drain_inbox` has two, one per drain
  # shape (peek, and peek-and-append for the loop breaker's give-up path), and
  # `:give_up_replies` is emitted by every terminal transition that can leave a
  # reply owed (`Machine.GiveUp`).
  @actions [
    :append,
    :append_many,
    :spawn_http,
    :spawn_tools,
    :preflight,
    :stage_compaction,
    :commit_compaction,
    :kill,
    :arm_timer,
    :cancel_timer,
    :ack,
    :broadcast,
    :merge_metrics,
    :set_crossed_thresholds,
    :set_context_projection,
    :set_api_log_sequences,
    :set_cancelled,
    :clear_space_notice,
    :set_streaming,
    :abandon_stream,
    :fail_turn,
    :finalize,
    :drain_inbox,
    :deliver_backgrounded,
    :consume_inbox,
    :give_up_replies,
    :child_message,
    :merge_usage,
    :stop_child,
    :archive_child,
    :stop_all_children,
    :stop_watchers,
    :record_file_access,
    :log,
    :iterate
  ]

  @type kind :: :chat | :compaction

  @type phase ::
          :idle
          | :generating
          | :executing_tools
          | :committing
          | :stopping
          | :needs_repair
          | :model_missing
          | :context_overflow
          | :compaction_failed
          | :compaction_loop_detected

  @type action :: tuple() | :iterate

  # The start-state intent for a turn's first iteration. See
  # `Nest.Agents.Agent.Turn` for the per-shape behavior.
  #
  # `{:compact_resume, iteration, max_iterations}` is the entry a
  # `context-compact` call leaves behind: the call and its synthetic result
  # are persisted *before* the compaction (they are ordinary actions of the
  # turn being archived), so the entry carries no messages — it exists to
  # resume generation on the far side of the commit, which is why it must
  # not be `nil` (a `nil` carried entry appends the idle bridge ack, and a
  # segment ending on an assistant is not a valid generation request).
  @type entry ::
          {:user_message, Nest.Messages.User.t()}
          | {:tool_call, Nest.Messages.Assistant.t(), non_neg_integer(), pos_integer()}
          | {:compact_resume, non_neg_integer(), pos_integer()}
          | {:assistant_response, Nest.Messages.Assistant.t(), non_neg_integer(), pos_integer()}
          | {:compaction, entry() | nil, map() | nil}

  defstruct kind: :chat,
            phase: :idle,
            work: %Nest.Agents.Agent.Machine.Work{},
            entry: nil,
            loop_count: 0,
            pending_user_message: nil,
            mid_turn_entry: nil,
            owed_replies: %{},
            children: %Nest.Agents.Agent.Machine.Children{},
            stop_timer: nil,
            failure: nil

  @typedoc """
  A provider failure the current phase is showing (issue #237).

  `timer` is the armed backoff timer, if any — kept so a Stop can cancel it.
  The attempt *count* is not here: it is `work.retry_attempt`, because it has to
  survive the retry dispatch and `Phase.enter/4` clears this field on the way
  into `:generating`.

  It lives on the machine rather than in `live` so the transition that decides
  the failure is also the thing that records it — no action, no second source of
  truth — and `current_failure/1` gates the read on the phase, so a stale one
  can never reach the wire.
  """
  @type failure :: %{
          message: String.t(),
          source: String.t(),
          timer: reference() | nil
        }

  @type t :: %__MODULE__{
          kind: kind(),
          phase: phase(),
          work: Nest.Agents.Agent.Machine.Work.t(),
          entry: term(),
          loop_count: non_neg_integer(),
          pending_user_message: term(),
          mid_turn_entry: term(),
          owed_replies: %{String.t() => non_neg_integer()},
          children: Nest.Agents.Agent.Machine.Children.t(),
          stop_timer: reference() | nil,
          failure: failure() | nil
        }

  @doc "The declared phase vocabulary."
  @spec phases() :: [phase()]
  def phases, do: @phases

  @doc "The declared event-tag vocabulary."
  @spec events() :: [atom()]
  def events, do: @events

  @doc "The declared action vocabulary."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "The blocked (externally-unstuck) phases."
  @spec blocked_phases() :: [phase()]
  def blocked_phases, do: @blocked

  @doc "Build a fresh machine."
  @spec new(keyword()) :: t()
  def new(opts \\ []), do: struct(__MODULE__, opts)

  @doc """
  The observable status, derived from `(kind, phase)`. This is the single
  authority for the Agent's observable status; nothing else may set it.
  """
  @spec status_for(t()) :: atom()
  def status_for(%__MODULE__{phase: p}) when p in @blocked, do: p
  def status_for(%__MODULE__{phase: :idle}), do: :idle
  def status_for(%__MODULE__{phase: :executing_tools}), do: :executing_tools
  def status_for(%__MODULE__{phase: :retrying}), do: :retrying
  def status_for(%__MODULE__{phase: :generating, kind: :chat}), do: :streaming
  def status_for(%__MODULE__{phase: :generating, kind: :compaction}), do: :compacting
  def status_for(%__MODULE__{phase: :committing}), do: :compacting
  def status_for(%__MODULE__{phase: :stopping, kind: :chat}), do: :streaming
  def status_for(%__MODULE__{phase: :stopping, kind: :compaction}), do: :compacting

  @doc "True while a user stop is in flight (terminal transition pending)."
  @spec stopping?(t()) :: boolean()
  def stopping?(%__MODULE__{phase: :stopping}), do: true
  def stopping?(%__MODULE__{}), do: false

  @doc """
  The provider failure the current phase is showing, or `nil`.

  Gated on the phase on purpose: a failure is only *current* while the agent is
  between attempts (`:retrying`) or jammed on it (`:llm_failed`). `Phase.enter/4`
  also clears the field on every other entry, so this is belt and braces — a
  transition that forgot to clear cannot leak a stale error onto the wire.
  """
  @spec current_failure(t()) :: failure() | nil
  def current_failure(%__MODULE__{phase: p} = m) when p in [:retrying, :llm_failed],
    do: m.failure

  def current_failure(%__MODULE__{}), do: nil

  @doc """
  The wire form of `current_failure/1`: the same failure without its timer ref.

  A reference is not JSON-encodable — `push/3` and the `init` payload would both
  raise on it — and no client needs it: the timer is bookkeeping for a Stop's
  cancel. The attempt count is added from `work` (where it lives), so the wire
  carries the whole story: what failed, where, and which attempt it was.
  """
  @spec current_failure_payload(t()) :: map() | nil
  def current_failure_payload(m) do
    case current_failure(m) do
      nil ->
        nil

      %{message: message, source: source} ->
        %{message: message, source: source, attempt: m.work.retry_attempt}
    end
  end

  @doc """
  Which attempt the current failure is (`1` for the first), or `nil` when
  nothing is failing. The wire shows it as `retryAttempt`.
  """
  @spec retry_attempt(t()) :: pos_integer() | nil
  def retry_attempt(m) do
    case current_failure(m) do
      nil -> nil
      _failure -> m.work.retry_attempt
    end
  end

  @doc "The configured retry budget: one retry per schedule entry."
  @spec retry_max() :: non_neg_integer()
  def retry_max, do: length(Config.configured_llm_retry_delays_ms())

  @doc """
  True when `ref` is the machine's live worker ref and no stop is in flight.

  A worker result is applied only when its ref still matches the worker the
  machine is waiting on, so a result whose worker was replaced — or whose stop
  has already begun — is stale.
  """
  @spec valid_ref?(t(), term()) :: boolean()
  def valid_ref?(%__MODULE__{} = m, ref) do
    not stopping?(m) and is_reference(m.work.worker_ref) and m.work.worker_ref == ref
  end

  # --- children readers ---

  @doc "The running children, as a `%{name => true}` map (test/status view)."
  @spec pending_children(t()) :: %{String.t() => true}
  def pending_children(%__MODULE__{children: %Children{children: children}}) do
    for {name, %{state: :running}} <- children, into: %{}, do: {name, true}
  end

  @doc "The names of currently-running children."
  @spec running_child_names(t()) :: [String.t()]
  def running_child_names(%__MODULE__{children: children}), do: Children.running_names(children)

  @doc "Drop all child bookkeeping (used by the stop/cascade paths)."
  @spec clear_children(t()) :: t()
  def clear_children(%__MODULE__{} = m), do: %{m | children: Children.new()}

  # --- owed replies (the reply obligation, issue #31 §1.2) ---

  # One reminder per debt, then the runtime gives up on it (issue #31
  # decision 3). The budget lives here rather than being counted from the
  # transcript: a transcript scan resets across a compaction (the commit
  # empties `chat_state.messages`) and would remind forever.
  @max_reminders 1

  @doc """
  The peers this agent still owes a reply, sorted by name.

  The obligation is a `%{sender => reminders_sent}` map (issue #31 decision
  10): a set of names, not a per-query record — no query id, no FIFO, no
  requester-side state (decision 1). It lives on the machine rather than in
  `chat_state` because compaction never rebuilds the machine: the debt
  outlives the conversation segment it was incurred in, and nothing the
  model is shown carries it.
  """
  @spec owed_senders(t()) :: [String.t()]
  def owed_senders(%__MODULE__{owed_replies: owed}), do: owed |> Map.keys() |> Enum.sort()

  @doc """
  The debtors whose own reminder budget is unspent, sorted by name.

  The gate reminds *these* senders and no others (decision 10's budget is per
  debt): a sender already reminded is not named again, so a query that arrives
  after a reminder cannot buy that debt a second one — the runtime gives up on
  it at the next rest instead.
  """
  @spec due_senders(t()) :: [String.t()]
  def due_senders(%__MODULE__{owed_replies: owed}) do
    owed
    |> Enum.filter(fn {_sender, sent} -> sent < @max_reminders end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  @doc """
  Record a reply obligation for each named sender.

  Idempotent: a second query from the same sender is the same debt (decision
  1), so it neither duplicates the key nor resets a reminder already sent. A
  missing or blank name contributes nothing — the obligation is keyed by
  name, so an unnamed sender has no key to owe.
  """
  @spec owe_replies(t(), [String.t() | nil]) :: t()
  def owe_replies(m, senders) do
    owed = Enum.reduce(senders, m.owed_replies, &put_new_sender/2)
    %{m | owed_replies: owed}
  end

  @doc """
  Discharge the obligation to one sender — the clear a successful outbound
  `agents-send` to that sender performs (issue #31 §1.4).
  """
  @spec discharge_reply(t(), String.t() | nil) :: t()
  def discharge_reply(m, sender) do
    if named?(sender), do: %{m | owed_replies: Map.delete(m.owed_replies, sender)}, else: m
  end

  @doc """
  Discharge every outstanding obligation — the give-up, when the runtime can
  no longer remind (its budget is spent, or the reminder will not fit).
  """
  @spec discharge_all(t()) :: t()
  def discharge_all(m), do: %{m | owed_replies: %{}}

  @doc """
  Count one delivered reminder for each of `senders` (the budget is per debt).

  The caller passes the senders it actually named — the ones `due_senders/1`
  reports — so a debt whose budget is spent is not counted a second time.
  """
  @spec count_reminders(t(), [String.t()]) :: t()
  def count_reminders(m, senders) do
    owed = Enum.reduce(senders, m.owed_replies, &Map.update(&2, &1, 1, fn n -> n + 1 end))
    %{m | owed_replies: owed}
  end

  defp put_new_sender(sender, owed) do
    if named?(sender), do: Map.put_new(owed, sender, 0), else: owed
  end

  defp named?(sender), do: is_binary(sender) and sender != ""

  @doc """
  Apply one event. Pure: returns the actions the executor must run and the
  next machine state. Never raises for a declared event.
  """
  @spec step(t(), term()) :: {:ok, [action()], t()} | {:ignore, atom(), t()} | :quarantine
  def step(%__MODULE__{} = state, event) do
    if event_tag(event) in @events do
      Transitions.do_step(state, event)
    else
      :quarantine
    end
  end

  @doc "The tag of an event (the first tuple element, or the atom itself)."
  @spec event_tag(term()) :: atom()
  def event_tag(tag) when is_atom(tag), do: tag
  def event_tag(tuple) when is_tuple(tuple), do: elem(tuple, 0)

  @doc false
  # Test-only inverse of `status_for/1` for fixtures that need a machine in
  # a given observable status. There is no production caller; production
  # only ever reaches a phase through `step/2`.
  @spec status_to_machine(t(), atom()) :: t()
  def status_to_machine(%__MODULE__{} = m, status) do
    {kind, phase, worker_kind} = status_mapping(status)

    validate!(%{
      m
      | kind: kind,
        phase: phase,
        work: %{m.work | worker_kind: worker_kind, worker_ref: nil}
    })
  end

  defp status_mapping(:idle), do: {:chat, :idle, nil}
  defp status_mapping(:streaming), do: {:chat, :generating, :http}
  defp status_mapping(:executing_tools), do: {:chat, :executing_tools, :tools}
  defp status_mapping(:compacting), do: {:compaction, :generating, :http}
  defp status_mapping(status), do: {:chat, status, nil}

  @doc """
  Assert the machine's cross-field invariants. Raises on violation.

  Invariants:
    * a `:generating`/`:executing_tools` phase has a `worker_kind`; idle,
      committing, stopping and blocked phases have `worker_kind == nil`;
    * an `:executing_tools` phase is only ever `:chat`;
    * a `:committing` phase is only ever `:compaction`;
    * `kind` is `:chat` or `:compaction`.
  """
  @spec validate!(t()) :: t()
  def validate!(%__MODULE__{kind: k} = s) when k in [:chat, :compaction] do
    validate_worker!(s)
    validate_kind!(s)
    s
  end

  defp validate_worker!(%{phase: p, work: %{worker_kind: wk}})
       when p in [:generating, :executing_tools] do
    if wk in [:http, :tools],
      do: :ok,
      else: raise("machine invariant: #{p} needs a worker_kind, got #{inspect(wk)}")
  end

  defp validate_worker!(%{phase: p, work: %{worker_kind: wk}})
       when p in [:idle, :retrying, :committing, :stopping] or p in @blocked do
    if is_nil(wk),
      do: :ok,
      else: raise("machine invariant: #{p} must not have a worker_kind, got #{inspect(wk)}")
  end

  defp validate_kind!(%{phase: :executing_tools, kind: :chat}), do: :ok

  defp validate_kind!(%{phase: :executing_tools, kind: k}),
    do: raise("machine invariant: :executing_tools is chat-only, got #{inspect(k)}")

  defp validate_kind!(%{phase: :committing, kind: :compaction}), do: :ok

  defp validate_kind!(%{phase: :committing, kind: k}),
    do: raise("machine invariant: :committing is compaction-only, got #{inspect(k)}")

  defp validate_kind!(_), do: :ok
end
