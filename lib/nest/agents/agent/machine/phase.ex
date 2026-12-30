defmodule Nest.Agents.Agent.Machine.Phase do
  @moduledoc """
  Shared pure phase/working-set helpers for the machine transition table.

  `enter/4` and `enter_blocked/2` are the only functions that write `phase:` on a
  machine; `clear_worker/1` clears the in-flight worker bookkeeping and leaves
  the phase alone. Grouping them here (along with the entry/context helpers)
  keeps `Machine.Transitions` and `Machine.Compaction` within the file-length
  budget and makes the phase writers obvious.

  ## The resting funnel

  A phase that is *resting* — `:idle`, or any blocked phase — ends the turn, so
  a reply the agent still owes is given up with it (`Machine.GiveUp`). That is
  not something a transition should be able to forget, so entering a resting
  phase has exactly two doors, `rest/4` and `block/4`, and both of them compute
  the give-up themselves. `enter_blocked/2` is private to this module for that
  reason: every other entry point would be a way to rest with the obligation
  still standing. `GuardTest` scans the sources and fails on any other writer.

  `enter/4` is also the turn boundary, so it is where the turn-scoped
  `work.focus` and `work.preserve` are dropped: entering a chat turn, or
  entering any `:idle` phase, ends the compaction turn they were staged for,
  so guidance cannot leak into a later *automatic* compaction. Entering a
  `:compaction` turn leaves them untouched, and `enter_blocked/2`
  deliberately preserves them so a `:compaction_failed` retry re-renders the
  same guidance and re-carries the same preserved content.
  """

  alias Nest.Agents.Agent.Config
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.GiveUp
  alias Nest.Agents.Agent.Turn.Dispatch
  alias Nest.Messages.User

  require Logger

  @doc "Enter a kind/phase with an optional in-flight worker kind."
  @spec enter(Machine.t(), Machine.kind(), Machine.phase(), :http | :tools | nil) :: Machine.t()
  def enter(m, kind, phase, worker_kind \\ nil) do
    Machine.validate!(%{
      m
      | kind: kind,
        phase: phase,
        entry: turn_entry(kind, phase, m.entry),
        failure: turn_failure(phase, m.failure),
        work: %{
          m.work
          | worker_kind: worker_kind,
            worker_ref: nil,
            active_worker: nil,
            active_worker_kind: worker_kind,
            focus: turn_guidance(kind, phase, m.work.focus),
            preserve: turn_guidance(kind, phase, m.work.preserve)
        }
    })
  end

  # A provider failure is turn-scoped, like `focus`: `enter/4` is the one writer
  # of `phase:`, so it is also the one place a failure stops being current — a
  # successful response enters `:idle` (or the next `:generating` iteration) and
  # the failure goes with it, with no separate clear action to forget.
  #
  # `:retrying` keeps it because that is the phase it *is*. Everything else drops
  # it — the wire is phase-gated (`Machine.current_failure/1`), so a banner
  # cannot outlive the retry window. The attempt *count* is
  # `work.retry_attempt`, which `enter/4` does not touch, so it survives the
  # retry dispatch; that is what makes the budget per turn rather than per
  # attempt, and why `Machine.Retry.resend/1` needs no re-stamp.
  # `enter_blocked/2` deliberately leaves the failure alone, so a jam keeps the
  # message it is showing.
  defp turn_failure(:retrying, failure), do: failure
  defp turn_failure(_phase, _failure), do: nil

  # `entry` is turn-scoped for a compaction, for the same reason `focus` is: a
  # `{:compaction, carried, notice}` entry exists only for the compaction turn it
  # was staged for. Leaving one behind is not cosmetic — `Response.dispatch/2`
  # sets `compactor? = match?({:compaction, _, _}, m.entry)` and
  # `Machine.Turn.classify_response/1` checks that **first and unconditionally**,
  # so the very next chat turn's reply would be classified `:compaction` and
  # `commit_compaction/2` would archive the whole active segment and persist that
  # reply as the summary.
  #
  # It is cleared here rather than at the sites, and the two routes out differ on
  # purpose:
  #
  #   * `Phase.rest/4` — `:loop_ack`, `{:unblocked}`, `:llm_error`, `:stopped`,
  #     the failure funnel — reaches `enter/4`, so the entry (and the notice it
  #     may carry) is dropped with the turn;
  #   * `Phase.block/4` goes through `enter_blocked/2` instead, which
  #     deliberately keeps the entry. That is what keeps a `:compaction_failed`
  #     retry's entry — and the notice staged for that compaction — alive for
  #     `Compaction.retry/1`. The exits *from* a blocked phase (`{:unblocked}`,
  #     `:loop_ack`, a retry that commits) are `rest/4`/`enter/4` routes, so the
  #     entry dies there.
  #
  # The two clauses mirror `turn_guidance/3`: `:idle` covers a stop during a
  # compaction (`m.kind` stays `:compaction`), and any non-`:compaction` kind
  # covers the rest. A non-compaction `entry` (the carried user message
  # `Compaction.resume_with_pending/1` rides into a chat turn) is left alone.
  defp turn_entry(_kind, :idle, {:compaction, _, _}), do: nil
  defp turn_entry(:compaction, _phase, entry), do: entry
  defp turn_entry(_kind, _phase, {:compaction, _, _}), do: nil
  defp turn_entry(_kind, _phase, entry), do: entry

  # `focus` and `preserve` are turn-scoped: they exist only for the compaction
  # turn they were staged for. Entering a chat turn — or any `:idle` phase —
  # ends that turn, so guidance must not survive into a later *automatic*
  # compaction (`Transitions.start_chat/3`, `Response.finalize_or_defer/4`,
  # `:workspace_notice`), which would silently apply stale guidance to a
  # summary nobody asked for.
  #
  # Both clauses are load-bearing:
  #   * `kind == :chat` covers `Compaction.resume/1` →
  #     `resume_machine/2`, which enters `:generating` directly from
  #     `:committing` and never passes through `:idle`;
  #   * `phase == :idle` covers a stop during a compaction (`{:stop, _}`
  #     → `:stopping` keeps kind `:compaction`, then `stop_timer` →
  #     `enter(m, m.kind, :idle)`) and any other route back to idle with
  #     stale guidance.
  #
  # Leaving a `:compaction` turn untouched is what keeps `retry_compaction`
  # (from `:compaction_failed`) re-rendering the SAME focus and re-carrying the
  # SAME preserve.
  defp turn_guidance(:chat, _phase, _guidance), do: nil
  defp turn_guidance(_kind, :idle, _guidance), do: nil
  defp turn_guidance(_kind, _phase, guidance), do: guidance

  @doc """
  Rest the machine in `:idle`.

  The give-up is computed *here*, not by the caller, so no site can rest while
  it still owes a peer a reply: any debt the machine holds becomes a
  `{:give_up_replies, reason}` action, **prepended** to the site's own actions.
  The ordering is load-bearing — the executor halts its action list at the first
  follow-up event, so a `{:drain_inbox}` that ran first would start a turn from
  the drained message and the give-up for the old debt would never run. The
  drained message's turn gets its own gate.

  A machine that owes nothing emits no give-up at all, so a debt-free rest is
  exactly the site's own action list.

  `reason` names the site for the log line a refused notice writes, so the
  server log says why the runtime gave up and not merely that it did.
  """
  @spec rest(Machine.t(), Machine.kind(), atom(), [Machine.action()]) ::
          {:ok, [Machine.action()], Machine.t()}
  def rest(m, kind, reason, actions) do
    machine = m |> enter(kind, :idle) |> clear_wait_marker()
    {:ok, GiveUp.actions(machine, reason) ++ actions, machine}
  end

  @doc """
  Block the machine in `phase` — the only door to a blocked phase, with the same
  give-up contract as `rest/4`: blocking ends the turn, so the reply it was
  carrying is given up with it.
  """
  @spec block(Machine.t(), Machine.phase(), atom(), [Machine.action()]) ::
          {:ok, [Machine.action()], Machine.t()}
  def block(m, phase, reason, actions) do
    machine = m |> enter_blocked(phase) |> clear_wait_marker()
    {:ok, GiveUp.actions(machine, reason) ++ actions, machine}
  end

  # The wait marker is turn-scoped like `focus`/`preserve`: a batch that
  # registered a watch sets it, and it dies with the turn that set it, so no
  # later turn can inherit "I am still waiting" from a turn that ended. The
  # resting funnel is the one door out of a turn, so clearing here is the whole
  # rule. It deliberately does not live in `enter/4`: that runs many times
  # *inside* a turn (the reply gate's reminded branch re-enters `:generating`),
  # and it would erase the marker the turn has to carry to its end.
  defp clear_wait_marker(m), do: %{m | work: %{m.work | awaiting_watch: false}}

  # Private on purpose: `block/4` is the door. A caller reaching for this
  # directly would rest the machine without the give-up (the `GuardTest` scan
  # fails on it).
  defp enter_blocked(m, phase) do
    Machine.validate!(%{m | phase: phase, work: %{m.work | worker_kind: nil}})
  end

  # The `{:finalize, …}` action that ends a chat turn. A turn that registered a
  # watch is *not* finished: its real result arrives later as a message, so its
  # end may not report completion to a tree parent. `{:finalize, :clean}` does
  # (the executor sends `{:child_completed, …}`); `{:finalize, :waiting}`
  # deliberately tells the parent nothing, and the child reports for real when
  # the watch fires and its own turn ends. One helper, so every site that ends a
  # chat turn reads the same rule.
  @spec finalize_tag(Machine.t()) :: {:finalize, :clean | :waiting}
  def finalize_tag(%Machine{work: %{awaiting_watch: true}}), do: {:finalize, :waiting}
  def finalize_tag(%Machine{}), do: {:finalize, :clean}

  @doc "Clear the in-flight worker bookkeeping."
  @spec clear_worker(Machine.t()) :: Machine.t()
  def clear_worker(m) do
    %{
      m
      | work: %{
          m.work
          | worker_kind: nil,
            worker_ref: nil,
            active_worker: nil,
            active_worker_kind: nil
        }
    }
  end

  @doc "The active message list from the turn context."
  @spec messages(Machine.t()) :: [term()]
  def messages(m), do: m.work.ctx.messages

  @doc "Merge fields into the turn context."
  @spec put_ctx(Machine.t(), keyword()) :: Machine.t()
  def put_ctx(m, changes) do
    %{m | work: %{m.work | ctx: Map.merge(m.work.ctx, Map.new(changes))}}
  end

  @doc "Normalize a held/start user entry to its `{:user, User.t()}` shape."
  @spec unwrap_user(term()) :: {:user, User.t()}
  def unwrap_user({:user, _} = user), do: user
  def unwrap_user(%User{} = user), do: {:user, user}
  def unwrap_user({:user_message, %User{} = user}), do: {:user, user}
  def unwrap_user({:user_message, {:user, _} = user}), do: user

  # Legacy held-message shape `{content, mode}` (pre-machine fixtures).
  def unwrap_user({content, mode}) when is_binary(content) and is_binary(mode) do
    Dispatch.build_user_message(content, mode)
  end

  @doc """
  The `%User{}` parked on `pending_user_message`, or nil.
  """
  @spec held_user(Machine.t()) :: User.t() | nil
  def held_user(%{pending_user_message: nil}), do: nil

  def held_user(%{pending_user_message: entry}) do
    # Normalized through `unwrap_user/1` — the single held-shape table (the
    # drain path parks `{:user_message, {:user, user}}`, a chat request parks
    # `{:user_message, user}`, and the legacy `{content, mode}` fixture shape
    # is accepted too). A value it cannot unwrap is logged and treated as
    # nothing held: a declared event never raises, and a drop is never silent.
    #
    # Lives here rather than in `Machine.Transitions` because two transition
    # modules need it: the `:loop_ack` loop breaker and `Compaction.do_stage/2`'s
    # `:reserve_exhausted` give-up path.
    case unwrap_user(entry) do
      {:user, %User{} = user} -> user
      _ -> nil
    end
  rescue
    FunctionClauseError ->
      Logger.warning("[turn] unrecognized pending_user_message: #{inspect(entry)}")
      nil
  end

  @doc "Seed a turn's iteration/max-iteration bookkeeping from the entry."
  @spec init_turn(Machine.t(), Machine.entry() | nil) :: Machine.t()
  def init_turn(machine, entry) do
    work = machine.work

    # The iteration-budget reminder is computed per request and consumed on
    # that request's response, so a turn that ended without a response dispatch
    # (a stop, a jam, an HTTP error) can leave one behind. A new turn must not
    # inherit it: a turn's first dispatch never warns (`budget_notice/2`), and a
    # stale notice would announce a budget from a turn that is over.

    %{
      machine
      | work: %{
          work
          | iteration: entry_iteration(entry),
            max_iterations: entry_max_iterations(entry, work.ctx),
            force_finalize: false,
            # A turn's provider-retry budget is per turn (issue #237).
            retry_attempt: 0,
            pending_notice: nil
        }
    }
  end

  @doc false
  @spec entry_iteration(term()) :: non_neg_integer()
  def entry_iteration({_tag, _msg, n, _max}) when is_integer(n), do: n

  # `{:compact_resume, iteration, max_iterations}` carries no message, so its
  # bookkeeping sits one slot earlier than the message-carrying entries.
  def entry_iteration({:compact_resume, n, _max}) when is_integer(n), do: n
  def entry_iteration(_), do: 0

  @doc false
  @spec entry_max_iterations(term(), map() | nil) :: pos_integer()
  def entry_max_iterations({_tag, _msg, _n, m}, _ctx) when is_integer(m), do: m
  def entry_max_iterations({:compact_resume, _n, m}, _ctx) when is_integer(m), do: m

  def entry_max_iterations(_entry, ctx) when is_map(ctx) do
    Map.get(ctx, :max_tool_calls) || Config.configured_max_tool_iterations()
  end

  def entry_max_iterations(_entry, _ctx), do: Config.configured_max_tool_iterations()
end
