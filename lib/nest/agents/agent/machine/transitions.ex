defmodule Nest.Agents.Agent.Machine.Transitions do
  @moduledoc """
  The pure transition table for `Nest.Agents.Agent.Machine`.

  `do_step/2` is dispatched by `Machine.step/2`. Every clause here is a
  pure function of `(machine, event)`: it returns the actions the
  executor must run and the next machine. No clause performs an effect,
  and only this namespace writes `phase:` on a machine.

  The chat-response branch lives in `Machine.Response` (also pure); this
  module owns the phase-level transitions, worker/timer bookkeeping,
  child-event delegation, and the compaction staging/resume decisions.

  `:iterate` actions are emitted (never run inline) so the executor
  defers them through the mailbox, preserving the old driver's async
  boundary between appending and spawning a worker.
  """

  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Backgrounding
  alias Nest.Agents.Agent.Machine.Boundary
  alias Nest.Agents.Agent.Machine.ChildEvents
  alias Nest.Agents.Agent.Machine.Compaction
  alias Nest.Agents.Agent.Machine.Delivery
  alias Nest.Agents.Agent.Machine.Failure
  alias Nest.Agents.Agent.Machine.Notices
  alias Nest.Agents.Agent.Machine.Phase
  alias Nest.Agents.Agent.Machine.Response
  alias Nest.Agents.Agent.Machine.Retry
  alias Nest.Agents.Agent.Machine.Stopping
  alias Nest.Agents.Agent.Machine.WaitRest
  alias Nest.Agents.Agent.Turn.BudgetReminder
  alias Nest.Agents.Agent.Turn.Dispatch
  alias Nest.Agents.Agent.Turn.Messages, as: TurnMessages
  alias Nest.LLM.Preflight
  alias Nest.Messages.MessageList
  alias Nest.Tokens.Budget

  require Logger

  # Compile-time copies of the blocked phases so guards stay valid.
  @blocked [
    :needs_repair,
    :model_missing,
    :context_overflow,
    :compaction_failed,
    :compaction_loop_detected,
    :llm_failed
  ]

  defdelegate enter(m, kind, phase), to: Phase
  defdelegate enter(m, kind, phase, worker_kind), to: Phase
  defdelegate clear_worker(m), to: Phase
  defdelegate unwrap_user(entry), to: Phase
  defdelegate held_user(m), to: Phase
  defdelegate init_turn(machine, entry), to: Phase

  # --- child events (any phase) ---

  def do_step(%Machine{} = m, {:child_spawned, _, _, _} = event),
    do: ChildEvents.transition(m, event)

  def do_step(%Machine{} = m, {:child_completed, _, _, _} = event),
    do: ChildEvents.transition(m, event)

  def do_step(%Machine{} = m, {:child_failed, _, _} = event),
    do: ChildEvents.transition(m, event)

  def do_step(%Machine{} = m, {:child_terminated, _, _} = event),
    do: ChildEvents.transition(m, event)

  def do_step(%Machine{} = m, {:abandon_child, _} = event),
    do: ChildEvents.transition(m, event)

  # --- stop guards ---

  # A stopped turn drops late results: the stop path kills the batch's worker
  # and records the cancellation itself (`Machine.Stopping`, issue #36 step 4),
  # so delivering a backgrounded result here as well would report the same call
  # twice. These are the first clauses in the file, so nothing below can preempt
  # a stop.
  def do_step(%{phase: :stopping} = m, {:http_ok, _ref, _response}),
    do: {:ignore, :late_result_after_stop, m}

  def do_step(%{phase: :stopping} = m, {:tool_results, _ref, _results}),
    do: {:ignore, :late_result_after_stop, m}

  def do_step(%{phase: :stopping} = m, {:worker_down, _pid, _reason}),
    do: {:ignore, :late_worker_down, m}

  # --- backgrounded batches (issue #36) ---

  # A late result for a batch that was moved to the background when a message
  # arrived. It is keyed on `work.backgrounded`, not the phase: it must land
  # whatever the phase or kind (a compaction keeps `work`), and even while a
  # *new* batch is in flight. Below the stop guards and above every stale/late,
  # blocked and phase clause; the entry is cleared here, so the ref answers once.
  # `delivery_actions/2` adds the drain an already-idle machine needs.
  def do_step(%{work: %{backgrounded: backgrounded}} = m, {:tool_results, ref, results})
      when is_map_key(backgrounded, ref) do
    # A wait tool's result that arrives *late* — the batch was backgrounded
    # while the call was registering its watch — takes this route and never
    # reaches `WaitRest.step/2`, which is the only other place the
    # `work.awaiting_watch` marker is set. Without it the turn could finalize
    # `:clean` and report completion to a tree parent while the watch is still
    # outstanding. Setting it here is the smaller and more correct fix than
    # refusing to background a wait batch at all: backgrounding one is what
    # the batch-start deferral (issue #103) relies on to deliver a message
    # queued before the wait batch existed (`WaitTurnTest`).
    machine =
      if WaitRest.waiting?(results),
        do: %{m | work: %{m.work | awaiting_watch: true}},
        else: m

    {:ok,
     Backgrounding.delivery_actions(m, [
       {:deliver_backgrounded, ref, {:results, results}, Backgrounding.fulfilled_ids(results)}
     ]), Backgrounding.clear(machine, [ref])}
  end

  # A backgrounded worker that dies is not the `active_worker` (it was moved out
  # when the batch was backgrounded), so it must be resolved here before either
  # arm below can swallow it: the `:compaction` arm would answer
  # `:unknown_worker_down`, leaking the entry with no notice. Every ref the dead
  # pid owns is resolved (two entries can share a pid).
  def do_step(%Machine{} = m, {:worker_down, pid, reason}) do
    case Backgrounding.refs_for(m, pid) do
      [] ->
        unowned_worker_down(m, pid, reason)

      refs ->
        # A death delivers no result, so the calls it closes come from the
        # entry (`Backgrounding.ids_for/2`): the notice carries them, and the
        # message it becomes is marked fulfilled — without that a later load
        # would append a second record for a promise the death notice already
        # closed honestly.
        actions =
          Enum.map(refs, fn ref ->
            {:deliver_backgrounded, ref, {:worker_down, reason}, Backgrounding.ids_for(m, ref)}
          end)

        {:ok, Backgrounding.delivery_actions(m, actions), Backgrounding.clear(m, refs)}
    end
  end

  # --- blocked exits ---

  # A retry **re-sends** the existing sequence; it does not re-plan. The
  # request message is committed, so calling `Compaction.stage/2` here would
  # append a second request with a different remaining-token count and
  # double-count the request's own size. `Compaction.retry/1` owns both the
  # re-send and the loop breaker that bounds the retries.
  def do_step(%{phase: :compaction_failed} = m, :retry_compaction), do: Compaction.retry(m)

  # The operator's Retry on a jammed provider call (issue #237): the same
  # re-send the backoff timer performs, with a fresh budget. The user is allowed
  # to insist — only the automatic path is bounded — so the failed-attempt
  # counter goes back to zero and the next failure is attempt one again.
  def do_step(%{phase: :llm_failed} = m, :retry_llm),
    do: Retry.resend(%{m | work: %{m.work | retry_attempt: 0}})

  def do_step(%{phase: :compaction_loop_detected} = m, :loop_ack) do
    # The loop breaker must not swallow a message the machine was holding, and
    # must not re-enter the compaction decision it just gave up on. Both
    # dispositions append the message to the transcript *before* anything else
    # runs; a refused append surfaces as `{:append_result, :invalid, _}` — a
    # visible turn failure instead of a silent drop.
    #
    #  * A parked chat request (`pending_user_message`) is appended directly:
    #    the machine holds the built `%User{}`, exactly as before.
    #  * Queued inbox entries are appended by the executor's
    #    `{:drain_inbox, :append}` shape, which builds the combined message and
    #    consumes it **without** `start_chat/3`. Under peek-then-consume (#26)
    #    a drain that needed a compaction left its entries queued, so a bare
    #    `{:drain_inbox}` would re-preflight them and re-`stage/2` the failing
    #    compaction — the loop the ack exists to break. It stays the shape for
    #    "nothing held and nothing queued", i.e. the empty-inbox no-op.
    actions =
      case {held_user(m), Boundary.inbox_count(m.work.ctx)} do
        {nil, 0} -> [{:drain_inbox}]
        {nil, _queued} -> [{:drain_inbox, :append}]
        {user, 0} -> [{:append, {:user, user}}, {:drain_inbox}]
        {user, _queued} -> [{:append, {:user, user}}, {:drain_inbox, :append}]
      end

    Phase.rest(
      %{m | loop_count: 0, pending_user_message: nil, mid_turn_entry: nil},
      :chat,
      :loop_breaker,
      actions
    )
  end

  # --- retrying (issue #237) ---

  # The backoff elapsed: re-send. Phase-gated, so a timer that fires after the
  # turn moved on — a Stop, or the jam the retries led to — is ignored by the
  # catch-all rather than resurrecting a request nobody is waiting for. The same
  # argument `Stopping.stop_timer/1` makes for itself.
  def do_step(%{phase: :retrying} = m, :retry_timer), do: Retry.resend(m)

  # --- blocked-enter / unblocked (before the generic blocked catch-all) ---

  def do_step(%Machine{} = m, {:blocked, phase, _reason}) when phase in @blocked do
    Phase.block(m, phase, :blocked, [])
  end

  # Dismiss (issue #237): the operator's other answer to a jam. It gets its own
  # clause above the generic one because a jammed turn has an *open* tail —
  # nothing was appended while the call was failing — so the exit must also
  # close it. `Retry.dismiss/1` runs the same terminal heal a stop does.
  def do_step(%{phase: :llm_failed} = m, {:unblocked}), do: Retry.dismiss(m)

  def do_step(%{phase: p} = m, {:unblocked}) when p in @blocked do
    Phase.rest(m, :chat, :unblocked, [{:drain_inbox}])
  end

  # Blocked phases reject ordinary work until an exit event unsticks them.
  def do_step(%{phase: p} = m, _event) when p in @blocked, do: {:ignore, :blocked, m}

  # A successful outbound `agents-send` discharges the debt to the agent it
  # reached (issue #31 §1.4). The tool worker sends this from its own process
  # *before* its `{:tool_results, …}`, so mailbox order puts the clear ahead of
  # the response that settles the turn: the idle gate can never remind for a
  # reply already in flight. Accepted in every non-blocked phase; a blocked
  # agent's turn is over, so the block owns that debt's disposition.
  def do_step(%Machine{} = m, {:reply_sent, sender}),
    do: {:ok, [], Machine.discharge_reply(m, sender)}

  # --- stop ---

  # The stop itself, its two no-op guards, and the single terminal transition
  # its timer owns all live in `Machine.Stopping` (issue #36, step 4): a stop now
  # kills every backgrounded batch and records the cancellation, which does not
  # fit beside the transition table's line cap.
  def do_step(%Machine{} = m, {:stop, channel}), do: Stopping.stop(m, channel)
  def do_step(%{phase: :stopping} = m, :stop_timer), do: Stopping.stop_timer(m)

  # A record the appender refused before the timer was armed. It is handled only
  # in that window: once the timer is armed a refusal is the ordinary
  # catch-all's business, and `Machine.Stopping` re-arms the timer for the case
  # where the refused append was what stood between the stop and its timer.
  def do_step(%{phase: :stopping, stop_timer: nil} = m, {:append_result, outcome, reason}),
    do: Stopping.record_refused(m, outcome, reason)

  # --- timer bookkeeping ---

  def do_step(%Machine{} = m, {:timer_armed, :stop_timer, ref}) do
    {:ok, [], %{m | stop_timer: ref}}
  end

  # The backoff timer's ref, kept so a Stop can cancel it. Without the cancel a
  # timer armed for one `:retrying` window could fire inside a later one and
  # dispatch a second request — so the ref is correctness, not hygiene. Nothing
  # gates a read on it: the phase is the gate (`:retrying` + `:retry_timer`).
  def do_step(%{phase: :retrying, failure: %{} = failure} = m, {:timer_armed, :retry_timer, ref}) do
    {:ok, [], %{m | failure: %{failure | timer: ref}}}
  end

  def do_step(%Machine{} = m, {:timer_armed, _token, _ref}), do: {:ignore, :unknown_timer, m}

  # --- worker bookkeeping ---

  def do_step(%{phase: :stopping} = m, {:worker_started, _ref, pid, _kind}) do
    {:ok, [{:kill, pid}], m}
  end

  # The batch's worker is registered, so the batch is now interruptible: any
  # message that queued *before* it existed — one that arrived while the model
  # was still streaming the response that asks for this batch — is delivered
  # now, backgrounding the batch, rather than waiting for the next arrival
  # (issue #103). `Backgrounding.deferred_actions/1` owns that decision, and it
  # is empty for every worker that is not an interruptible batch (the HTTP
  # worker of an in-flight request and the compactor's), so this never
  # interrupts a request in flight.
  def do_step(%{phase: p} = m, {:worker_started, ref, pid, kind})
      when p in [:generating, :executing_tools] do
    if m.work.worker_kind == kind do
      machine = %{
        m
        | work: %{m.work | worker_ref: ref, active_worker: pid, active_worker_kind: kind}
      }

      {:ok, Backgrounding.deferred_actions(machine), machine}
    else
      {:ok, [{:kill, pid}], m}
    end
  end

  def do_step(%Machine{} = m, {:worker_started, _ref, pid, _kind}) do
    {:ok, [{:kill, pid}], m}
  end

  # --- idle ---

  def do_step(%{phase: :idle} = m, {:chat_request, entry}), do: start_chat(m, entry, nil)

  # A manual `/compact [focus]`. The user asked for it, so reset the
  # consecutive-compaction counter before staging: three back-to-back manual
  # requests are deliberate, not the automatic loop the breaker guards against.
  # The optional `focus` rides on `work` into `Dispatch.compaction_plan/1`.
  def do_step(%{phase: :idle} = m, {:compact_request, focus}) do
    Compaction.stage(%{m | loop_count: 0, work: %{m.work | focus: focus}}, nil)
  end

  def do_step(%{phase: :idle} = m, {:inbox_drain, entries, content, parts}),
    do: deliver_inbox(m, entries, content, parts)

  def do_step(%{phase: :idle} = m, {:http_ok, _ref, _response}), do: {:ignore, :stale_result, m}

  def do_step(%{phase: :idle} = m, {:tool_results, _ref, _results}),
    do: {:ignore, :stale_result, m}

  def do_step(%{phase: :idle} = m, :iterate), do: {:ignore, :not_applicable, m}
  def do_step(%{phase: :idle} = m, :stop_timer), do: {:ignore, :not_applicable, m}

  def do_step(%{phase: :idle} = m, {:append_result, :invalid, reason}) do
    Failure.fail_turn(m, %ArgumentError{message: reason}, [])
  end

  def do_step(%{phase: :idle} = m, {:append_result, :stale, _}), do: {:ignore, :stale_append, m}

  # --- notices (a space-environment change, or a model change) ---

  # One line each, so the dispatch table's order stays readable in one place; the
  # bodies (and the overflow banner they share) live in `Machine.Notices`.
  def do_step(%{phase: :idle} = m, {:workspace_notice, values}) when is_map(values),
    do: Notices.step(m, :workspace_notice, values)

  def do_step(%{phase: :idle} = m, {:model_notice, facts}) when is_map(facts),
    do: Notices.step(m, :model_notice, facts)

  # --- generating (chat) ---

  def do_step(%{phase: :generating, kind: :chat} = m, {:http_ok, ref, response})
      when is_map(response) do
    if Machine.valid_ref?(m, ref),
      do: Response.dispatch(m, response),
      else: {:ignore, :stale_result, m}
  end

  # A provider failure: retry it or jam. Nothing is appended — an attempt's text
  # is not a response, and the list must stay byte-identical for the re-send to
  # be the *same* request. `Machine.Retry` owns the decision.
  def do_step(%{phase: :generating, kind: :chat} = m, {:llm_error, ref, msg, retryable?}) do
    if Machine.valid_ref?(m, ref),
      do: Retry.error(clear_worker(m), msg, retryable?),
      else: {:ignore, :stale_result, m}
  end

  def do_step(%{phase: :generating, kind: :chat} = m, {:http_error, ref, reason}) do
    if Machine.valid_ref?(m, ref),
      do: Failure.fail_turn(m, reason, []),
      else: {:ignore, :stale_result, m}
  end

  def do_step(%{phase: :generating, kind: :chat} = m, {:worker_crashed, ref, exception, st}) do
    if Machine.valid_ref?(m, ref),
      do: Failure.fail_turn(m, exception, st),
      else: {:ignore, :stale_result, m}
  end

  # A refused spawn is not a stale result: no worker ever existed, so there is no
  # ref to match and `valid_ref?/2` gates the `{:worker_crashed, …}` clause above
  # out entirely (issue #108). Failing the turn is that clause's funnel, and the
  # failure's terminal repair answers any unpaired `tool_use`, so the transcript
  # stays wire-valid.
  def do_step(%{phase: :generating, kind: :chat} = m, {:worker_start_failed, :http, reason}),
    do: Failure.fail_turn(m, reason, [])

  def do_step(
        %{phase: :generating, kind: :chat, work: %{preflight: nil}} = m,
        {:preflight_result, _}
      ),
      do: {:ignore, :no_preflight, m}

  def do_step(%{phase: :generating, kind: :chat} = m, {:preflight_result, :fits}) do
    %{calls: calls} = m.work.preflight
    machine = enter(m, :chat, :executing_tools, :tools)
    {:ok, [{:spawn_tools, machine.work.ctx, calls}], machine}
  end

  # A refused batch is the near-the-limit case compaction exists for, and
  # `Response.regular/5` has already appended the assistant carrying that
  # batch's `tool_use` parts. `Repair.classify_live/2` refuses a `{:user, _}`
  # append while any are pending, so the request could not be committed — and
  # that refusal is a `{:follow, …}` that halts the action list, which the
  # default clause swallows, wedging the agent in `:compacting` with no worker,
  # no timer and no exit but stop/archive/restart.
  #
  # Answer the tail first. The result is a `{:tool, _}` — wire role `user` — so
  # the request append that follows gets a `pairing_bridge/2`, not a refusal.
  def do_step(%{phase: :generating, kind: :chat} = m, {:preflight_result, {:refuse, _reason}}) do
    heal =
      m.work.ctx.messages
      |> MessageList.unpaired_tail_tool_uses()
      |> MessageList.interrupted_tool_result()

    {:ok, actions, machine} = Compaction.stage(m, m.work.preflight.continuation)
    {:ok, heal_tail(heal) ++ actions, machine}
  end

  def do_step(%{phase: :generating, kind: :chat} = m, :iterate), do: iterate(m)

  # The boundary delivery (issue #15): a drained inbox message lands here as a
  # user turn and the turn continues in place — the same body as the `:idle`
  # clause, but the phase stays `:generating`, so no transient idle is ever
  # broadcast (an idle-based `agents-wait` would resolve early, and a
  # `{:finalize, :clean}` would report a partial result to a parent).
  def do_step(%{phase: :generating, kind: :chat} = m, {:inbox_drain, entries, content, parts}),
    do: deliver_inbox(m, entries, content, parts)

  def do_step(%{phase: :generating, kind: :chat} = m, {:append_result, :invalid, reason}) do
    Failure.fail_turn(m, %ArgumentError{message: reason}, [])
  end

  def do_step(%{phase: :generating, kind: :chat} = m, {:append_result, :stale, _}),
    do: {:ignore, :stale_append, m}

  def do_step(%{phase: :generating, kind: :chat} = m, {:tool_results, _ref, _results}),
    do: {:ignore, :stale_result, m}

  # --- executing tools ---

  # A message that arrived while the batch was executing (issue #36):
  # `Machine.Backgrounding` moves the batch to the background, answers its calls
  # with a synthetic result, and continues the turn with the delivered message.
  # Not backgroundable — no live worker, nothing left to answer, or a delivery
  # that would not fit the context — is a no-op that leaves the entries queued
  # for the turn boundary, so the boundary's own compaction/block decision is
  # the one that runs for them.
  def do_step(%{phase: :executing_tools} = m, {:inbox_drain, entries, content, parts}),
    do: Backgrounding.step(m, entries, content, parts)

  def do_step(%{phase: :executing_tools} = m, {:tool_results, ref, results}) do
    if Machine.valid_ref?(m, ref), do: tool_results(m, results), else: {:ignore, :stale_result, m}
  end

  def do_step(%{phase: :executing_tools} = m, {:append_result, :invalid, reason}) do
    Failure.fail_turn(m, %ArgumentError{message: reason}, [])
  end

  def do_step(%{phase: :executing_tools} = m, {:append_result, :stale, _}),
    do: {:ignore, :stale_append, m}

  def do_step(%{phase: :executing_tools} = m, {:http_ok, _ref, _response}),
    do: {:ignore, :stale_result, m}

  # The batch's own spawn was refused (issue #108): nothing was started, so
  # nothing will ever report. Ignoring it left the machine in `:executing_tools`
  # with no worker — not backgroundable, no drain, no turn boundary — so every
  # arrival queued behind a batch that does not exist. The failure's terminal
  # repair answers the batch's `tool_use` parts, so the wire sequence stays valid
  # and the model is told the batch failed.
  def do_step(%{phase: :executing_tools} = m, {:worker_start_failed, :tools, reason}),
    do: Failure.fail_turn(m, reason, [])

  # --- compaction (generating) ---

  # The whole `(kind: :compaction, phase: :generating)` slice of the table —
  # the compactor's result/error/death handling and the request dispatch —
  # lives in `Machine.Compaction` with the rest of the compaction decisions.
  def do_step(%{phase: :generating, kind: :compaction} = m, event),
    do: Compaction.transition(m, event)

  # --- committing ---

  def do_step(%{phase: :committing, entry: {:compaction, _, _}} = m, {:commit_done}),
    do: Compaction.resume(m)

  def do_step(%{phase: :committing} = m, {:commit_done}), do: {:ignore, :no_compaction, m}

  def do_step(%{phase: :committing} = m, {:commit_error, reason}),
    do: Compaction.compaction_failed(m, reason, Compaction.carried(m))

  def do_step(%{phase: :committing} = m, {:append_result, :invalid, reason}),
    do: Compaction.compaction_failed(m, reason, Compaction.carried(m))

  def do_step(%{phase: :committing} = m, {:append_result, :stale, _}),
    do: Compaction.compaction_failed(m, :stale_compaction_append, Compaction.carried(m))

  # --- defaults ---

  def do_step(%Machine{} = m, _event), do: {:ignore, :not_applicable, m}

  # --- chat start / preflight ---

  # Answer an unanswered trailing `tool_use` before the compaction request is
  # appended, so that append cannot be refused (see the
  # `{:preflight_result, {:refuse, _}}` clause, which is the only caller).
  # `nil` from `interrupted_tool_result/1` means there was nothing to answer.
  defp heal_tail(nil), do: []
  defp heal_tail(heal), do: [{:append_many, [heal]}]

  # Both `{:inbox_drain, …}` boundaries — `:idle` and the `:generating`/`:chat`
  # turn boundary from issue #15 — start the delivered message's turn the same
  # way: build the user message in the current mode and hand it to
  # `start_chat/3`, which owns the fits / compaction / block decision. The
  # message carries the batch's fulfilled ids (`Inbox.build_drained_message/4`):
  # the notice answers the backgrounded calls it names, which is what lets a
  # later load tell a kept promise from a lost one.
  defp deliver_inbox(m, entries, content, parts) do
    user = Inbox.build_drained_message(entries, content, parts, m.work.ctx.mode)
    start_chat(m, {:user_message, user}, entries)
  end

  # `inbox_entries` is the batch the drain *peeked* (issue #26): the executor
  # leaves `state.live.inbox` untouched, so the entries stay queued (and on the
  # wire) until this branch consumes them. `nil` is the human
  # `{:chat_request, …}` path, which has no queue behind it.
  defp start_chat(m, entry, inbox_entries) do
    user = unwrap_user(entry)
    limit = m.work.ctx.context_limit

    case Dispatch.preflight_decision(Delivery.projected(m, [], user), limit) do
      :fits ->
        # The action assembly (the notice, the reply debt, the consume, the
        # `:iterate`) is shared with the backgrounding path — `Machine.Delivery`.
        # No `pre` batch here: the delivered message is the only append.
        {actions, m} = Delivery.fits(m, [], inbox_entries, user)
        {:ok, actions, init_turn(enter(m, :chat, :generating, :http), entry)}

      :needs_compaction ->
        # Only the chat-request path parks. The drain path keeps its entries
        # queued (peek-then-consume), so the compaction's `resume/1` re-drains
        # them in place once the context has shrunk.
        parked = if inbox_entries in [nil, []], do: %{m | pending_user_message: entry}, else: m
        Compaction.stage(parked, nil)

      :cannot_compact ->
        # The drained entries stay queued (nothing consumed them) and the agent
        # blocks; `{:unblocked}`'s `{:drain_inbox}` re-attempts them once the
        # operator has acted.
        actions = [{:broadcast, {:overflow, :reserve_exhausted, "start a conversation"}, nil}]
        Phase.block(m, :context_overflow, :cannot_compact, actions)
    end
  end

  # --- iterate / dispatch ---

  defp iterate(m) do
    case MessageList.unpaired_tail_tool_uses(messages(m)) do
      # Deliver queued inbox entries instead of dispatching when nothing is in
      # flight (issue #15). The rule, and why this position inside the `[]`
      # branch is load-bearing, live in `Machine.Boundary`. Returning the
      # machine unchanged keeps the phase `:generating`, so the executor's
      # follow event starts the delivered message's turn in place.
      [] ->
        if Boundary.drain?(m), do: {:ok, [{:drain_inbox}], m}, else: dispatch_http(m)

      uses ->
        preflight_pending_tools(m, uses)
    end
  end

  defp dispatch_http(m) do
    case Preflight.validate_request(messages(m)) do
      :ok ->
        dispatch_gate(m)

      {:error, violations} ->
        Failure.fail_turn(m, %ArgumentError{message: Preflight.format_violations(violations)}, [])
    end
  end

  # The send gate. Every request this agent makes is sized here first, so a
  # conversation that is over its content budget cannot reach the provider —
  # the provider's own 400 is not a recovery path, it is a bug report. This is
  # a tripwire and should never fire: `start_chat/3`, the batch preflight and
  # `ResultPolicy` all keep the list inside `L - C` before a request is built.
  # When it does fire, the conversation is compacted (which is the only thing
  # that can help) instead of being sent.
  defp dispatch_gate(m) do
    limit = m.work.ctx.context_limit
    messages = m.work.ctx.messages

    if is_integer(limit) and limit > 0 and not Budget.fits?(messages, limit) do
      Logger.error(
        "[preflight] send gate: agent's context is #{Budget.size(messages)} tokens " <>
          "against a #{limit} limit; compacting instead of sending. This should be unreachable."
      )

      Compaction.stage(m, nil)
    else
      do_dispatch_http(m)
    end
  end

  defp do_dispatch_http(m) do
    pre_iteration = m.work.iteration
    # Only warn once the turn has actually spent a round. On a turn's first
    # request (`pre_iteration == 0`) a small cap (1 or 2) would otherwise
    # announce "Last tool call round" before the model has called anything,
    # and a model reading the `Tool limit?` attention pair can echo it instead
    # of answering the user.
    notice = budget_notice(m.work.max_iterations, pre_iteration)
    pending_notice = m.work.pending_notice || notice

    iteration = pre_iteration + 1

    ctx = m.work.ctx
    idx = ctx.next_message_index

    base = %{m | work: %{m.work | iteration: iteration, pending_notice: pending_notice}}
    spawn_ctx = Dispatch.spawn_ctx(base, ctx.messages)

    machine = %{
      enter(base, :chat, :generating, :http)
      | work: %{base.work | iteration: iteration, active_message_index: idx}
    }

    actions =
      if iteration > m.work.max_iterations do
        [
          {:broadcast,
           {:notification, %{type: "max_iterations", message: "Max tool iterations reached"}},
           nil},
          {:set_streaming, idx},
          {:spawn_http, spawn_ctx}
        ]
      else
        [{:set_streaming, idx}, {:spawn_http, spawn_ctx}]
      end

    {:ok, actions, machine}
  end

  defp budget_notice(max_iterations, pre_iteration) when pre_iteration > 0,
    do: BudgetReminder.notice_text(max_iterations - pre_iteration)

  defp budget_notice(_max_iterations, _pre_iteration), do: nil

  defp preflight_pending_tools(m, _uses) do
    {:assistant, assistant} = List.last(messages(m))
    calls = Response.tool_calls_from_parts(assistant.parts)
    continuation = {:tool_call, {:assistant, assistant}, m.work.iteration, m.work.max_iterations}
    machine = %{m | work: %{m.work | preflight: %{calls: calls, continuation: continuation}}}
    {:ok, [{:preflight, m.work.ctx, calls, continuation}], machine}
  end

  # --- tool results ---

  defp tool_results(m, results) do
    {:tool, _tool} = tool_msg = TurnMessages.tool(results)
    machine = enter(m, :chat, :generating, :http)
    machine = %{machine | work: %{machine.work | pending_notice: nil}}

    if WaitRest.waiting?(results) do
      WaitRest.step(machine, tool_msg)
    else
      {:ok, [{:append, tool_msg}, {:record_file_access}, :iterate], machine}
    end
  end

  # --- worker death / terminal ---

  # The compactor's own worker that dies without delivering a result is a
  # compaction failure, not a turn crash (the same retryable path as
  # `:http_error`/`:worker_crashed` for the compactor); any other pid falls to
  # the turn's own-worker identity test.
  defp worker_down(%{kind: :compaction} = m, pid, reason) do
    if is_pid(pid) and pid == m.work.active_worker do
      Compaction.compaction_failed(m, reason, Compaction.carried(m))
    else
      {:ignore, :unknown_worker_down, m}
    end
  end

  defp worker_down(m, pid, reason), do: Failure.worker_down(m, pid, reason)

  # A pid the backgrounded map does not own keeps the blocked catch-all's
  # precedence, which the clause above would otherwise preempt: a block clears
  # only `worker_kind` (`Phase.enter_blocked/2`), so a compaction that blocked on
  # `:compaction_failed` still holds its worker's pid, and its `:DOWN` would
  # re-run `compaction_failed/3` — a second `{:compaction_error}` broadcast for a
  # failure the block has already reported. The catch-all answers
  # `{:ignore, :blocked, _}` for every other event, and it has always answered
  # that for this one.
  defp unowned_worker_down(%{phase: p} = m, _pid, _reason) when p in @blocked,
    do: {:ignore, :blocked, m}

  defp unowned_worker_down(m, pid, reason), do: worker_down(m, pid, reason)

  defp messages(m), do: m.work.ctx.messages
end
