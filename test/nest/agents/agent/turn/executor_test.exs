defmodule Nest.Agents.Agent.Turn.ExecutorTest do
  @moduledoc false
  # One test per family of executor actions that share a fixture and do not
  # contradict each other (plus fact round-trips). The guard suite pins that
  # every declared action has a clause. Tests that own a capture window stay
  # separate: `capture_log` is whole-VM, so a shared window would let one
  # action's line satisfy another action's assertion.

  use Nest.DataCase, async: true

  import ExUnit.CaptureLog
  import Nest.TestSupport.ExecutorTestHelpers

  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.TreePosition
  alias Nest.Agents.Agent.Turn
  alias Nest.Agents.Agent.Turn.Dispatch
  alias Nest.Agents.Agent.Turn.Executor
  alias Nest.Messages.Assistant
  alias Nest.Messages.Part
  alias Nest.Messages.Streaming
  alias Nest.Messages.User
  alias Nest.Persistence
  alias Nest.Tokens.ConversationSize

  defp user_msg do
    {:user,
     %User{
       index: nil,
       timestamp: DateTime.utc_now(),
       parts: [%Part.Text{text: "hi"}],
       api_logs: []
     }}
  end

  defp assistant_msg do
    {:assistant,
     %Assistant{
       index: nil,
       timestamp: DateTime.utc_now(),
       parts: [%Part.Text{text: "ok"}],
       api_logs: []
     }}
  end

  defp run(action, state \\ state()), do: Executor.run_all(List.wrap(action), state)

  # The same state with a child registered against `target`.
  defp with_target(state, target) do
    {:ok, [], machine} =
      Machine.step(state.live.machine, {:child_spawned, "kid", false, target})

    %{state | live: %{state.live | machine: machine}}
  end

  defp inbox_state(entries, mode, base \\ nil) do
    base = base || state()
    %{base | live: %{base.live | inbox: entries, mode: mode}}
  end

  defp entry(kind, from, content, mode \\ nil, source \\ false) do
    # The whole documented entry shape (`Inbox.@type entry`): the removal
    # delta names an entry by its `id` (issue #27), so a fixture without one
    # is not an entry the queue could hold.
    %{
      id: Inbox.new_id(),
      from: from,
      content: content,
      timestamp: DateTime.utc_now(),
      kind: kind,
      mode: mode,
      source: source,
      fulfilled_ids: []
    }
  end

  defp system_msg do
    {:system, %Nest.Messages.System{index: 0, parts: [%Part.Text{text: "sys"}], api_logs: []}}
  end

  describe "bookkeeping actions" do
    test "merge_metrics and the set_* actions fold into live state" do
      {state, nil} = run({:merge_metrics, %{output_tokens: 7, total_tokens: 9}})
      assert state.llm_metrics.usage_totals.output_tokens == 7

      {state, nil} = run({:set_crossed_thresholds, MapSet.new([:p25])}, state)
      assert state.live.crossed_thresholds == MapSet.new([:p25])

      {state, nil} = run({:set_context_projection, 42}, state)
      assert state.live.context_projection == 42

      {state, nil} = run({:set_context_projection, "nope"}, state)
      assert state.live.context_projection == 42

      {state, nil} = run({:set_api_log_sequences, %{0 => 3}}, state)
      assert state.live.api_log_sequences == %{0 => 3}

      {state, nil} = run({:set_cancelled, true}, state)
      assert state.live.cancelled

      {state, nil} = run({:set_streaming, 5}, state)
      assert state.live.streaming_acc.index == 5
    end

    test "ack, iterate, arm_timer, cancel_timer and kill act on the caller's mailbox and process" do
      {_state, nil} = run({:ack, self(), :stopped})
      assert_received :stopped

      assert {_state, nil} = run(:iterate)
      assert_received :iterate

      assert {_state, nil} = run({:cancel_timer, make_ref()})

      {_state, follow} = run({:arm_timer, 2_000, :stop_timer})
      assert {:timer_armed, :stop_timer, timer_ref} = follow
      Process.cancel_timer(timer_ref)

      pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      monitor_ref = Process.monitor(pid)
      {_state, nil} = run({:kill, pid})
      assert_receive {:DOWN, ^monitor_ref, :process, ^pid, :killed}, 1_000
    end

    test "log emits at the given level" do
      assert capture_log(fn -> {_state, nil} = run({:log, :warning, "noop"}) end) =~ "noop"
    end
  end

  describe "sequence actions" do
    test "append, append_many and record_file_access on a fresh chat" do
      # `record_file_access` runs first: its claim is a chat with no messages at
      # all, which the appends below would violate.
      assert {_state, nil} = run({:record_file_access})

      # No capture: the fixture owns a real row, so these appends genuinely
      # persist and the append path logs nothing.
      {appended, nil} = run({:append, user_msg()})
      assert [{:user, %{index: 0}}] = appended.chat_state.messages

      {batch, nil} = run({:append_many, [user_msg()]}, appended)

      # The terminal boundary bridges the double user role.
      assert Enum.map(batch.chat_state.messages, &elem(&1, 0)) == [:user, :assistant, :user]
    end

    test "append result rides back on failure on the live path" do
      # No capture: this branch is the appender's `:invalid` refusal, which
      # happens in the repair table before any persist step, so nothing logs.
      live =
        put_in(
          state().live.machine,
          Machine.status_to_machine(state().live.machine, :streaming)
        )

      # Seed an assistant tail: the next assistant append is still a
      # genuinely broken live sequence. (Only user-after-user is
      # bridged on the live path; assistant-after-assistant fails
      # loudly.)
      {seeded, nil} = run({:append, assistant_msg()}, live)

      assert {_state, {:append_result, :invalid, reason}} =
               run({:append, assistant_msg()}, seeded)

      assert reason =~ "second consecutive assistant"
    end
  end

  describe "fact round-trips" do
    test "preflight, spawn_http and spawn_tools return their follow-up facts" do
      {_state, {:preflight_result, decision}} = run({:preflight, ctx(), [], :cont})
      assert decision == :fits

      {_state, follow} = run({:spawn_http, ctx()})
      assert {:worker_started, http_ref, http_pid, :http} = follow
      assert is_reference(http_ref) and is_pid(http_pid)
      Process.exit(http_pid, :kill)

      {_state, follow} = run({:spawn_tools, ctx(), []})
      assert {:worker_started, _ref, tools_pid, :tools} = follow
      Process.exit(tools_pid, :kill)
    end
  end

  describe "broadcasts and terminal actions" do
    test "broadcast overflow emits chat:error" do
      state = state()
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      # `Broadcasts.log_error` logs the frame it emits, so the capture asserts on
      # that line rather than merely silencing it.
      log =
        capture_log(fn ->
          {_state, nil} =
            run({:broadcast, {:overflow, :reserve_exhausted, "compact"}, nil}, state)
        end)

      assert log =~ "chat:error"
      assert_receive {:chat_error, _}
    end

    test "finalize waiting ends the turn without reporting a completion" do
      # The wait rest (issue #54) is not a completion: the agent is idle waiting
      # for the message that will wake it, not finished. Its parent must not be
      # told it answered — a parent that spawned it `archive: true` would
      # archive a child that is still working (`Machine.Children`'s terminal
      # clause archives on `:completed` only, and this would look like one).
      #
      # `{:finalize, :clean}` is the contrast that keeps the assertion from
      # being vacuous: it *does* report to the parent.
      state = state()
      parent_name = "parent-#{System.unique_integer([:positive])}"
      parent = register_parent(state.space_id, parent_name)

      child = %{state | tree_position: %TreePosition{parent_name: parent_name}}
      child = %{child | live: %{child.live | streaming_acc: :stale}}

      {settled, nil} = run({:finalize, :waiting}, child)

      # Read directly rather than waiting for a forward: the cast is a local
      # send, so it is in the parent's mailbox before `run/2` returns.
      assert parent_messages(parent) == []
      assert settled.live.streaming_acc == nil

      {_state, nil} = run({:finalize, :clean}, child)

      assert [{:"$gen_cast", {:child_completed, name, _, _}}] = parent_messages(parent)
      assert name == child.name
    end

    test "finalize :clean completes a turn and the stopped recovery appends nothing" do
      assert {_state, nil} = run({:finalize, :clean})

      # The user-stop recovery has no partial to append, so it ends the turn
      # without inventing an assistant message.
      assert {_state, nil} = run({:finalize, %{"stopped_by_user" => true}})
    end

    test "fail_turn broadcasts chat:error" do
      state = state()
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      # `{:fail_turn, …}` logs `chat_crashed` and then broadcasts, which logs
      # `chat:error`; the capture asserts on the first, so it is not merely
      # silencing.
      log =
        capture_log(fn ->
          {_state, nil} = run({:fail_turn, %RuntimeError{message: "boom"}, []}, state)
        end)

      assert log =~ "chat_crashed"
      assert_receive {:chat_error, %{content: content}}
      assert content =~ "boom"
    end

    test "a failed attempt abandons its stream and broadcasts a turn error" do
      # Issue #237: a provider failure appends nothing. The attempt's partial is
      # dropped rather than persisted — an attempt is not a response, and the
      # request is re-sent as it was — and the failure goes out on the
      # `turnError` frame, which the client routes to the turn's own banner
      # instead of the connection-error one.
      base = state()
      state = %{base | live: %{base.live | streaming_acc: Streaming.new(1)}}
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      {abandoned, nil} = run({:abandon_stream}, state)
      assert abandoned.live.streaming_acc == nil
      assert abandoned.chat_state.messages == []

      log =
        capture_log(fn ->
          {_state, nil} =
            run({:broadcast, {:turn_error, "gone", "Machine.Retry.error/3"}, nil}, abandoned)
        end)

      assert log =~ "chat:error"
      assert_receive {:chat_error, %{index: nil, turnError: true, content: content}}
      assert content == "gone\n[Source: Machine.Retry.error/3]"
    end

    test "the retry backoff is armed with a ref the machine can keep" do
      # The ref is what lets a Stop cancel the timer, so a later `:retrying`
      # window cannot inherit an armed one and dispatch a request nobody asked
      # for (`Stopping.timer_actions/1`).
      {_state, follow} = run({:arm_timer, 0, :retry_timer}, state())
      assert {:timer_armed, :retry_timer, ref} = follow
      assert is_reference(ref)
    end

    test "child_message delivers to the child's reporting target, or to the inbox" do
      # No target (a plain spawn): the parent's own inbox.
      {state, nil} = run({:child_message, "kid", {:ok, "resp"}})
      assert [%{from: "kid", content: "resp", kind: :agent}] = state.live.inbox

      # A live target (a batch coordinator): the outcome is sent, not enqueued.
      {live, nil} = run({:child_message, "kid", {:ok, "resp"}}, with_target(state(), self()))
      assert_received {:child_message, "kid", {:ok, "resp"}}
      assert live.live.inbox == []

      # A dead target: the fallback, so a crashed coordinator degrades to
      # per-child messages instead of silence.
      dead = spawn(fn -> :ok end)
      dead_ref = Process.monitor(dead)
      assert_receive {:DOWN, ^dead_ref, :process, ^dead, _reason}

      {fallback, nil} = run({:child_message, "kid", {:ok, "resp"}}, with_target(state(), dead))
      assert [%{from: "kid", content: "resp", kind: :agent}] = fallback.live.inbox
    end

    test "drain_inbox peeks: the queue is untouched and no inbox frame is sent" do
      # intentional: peek-then-consume (#26). The drain computes the batch's
      # content and applies its mode, but leaves `state.live.inbox` alone and
      # broadcasts nothing: the machine decides what to do with the content and
      # `{:consume_inbox, _}` is what clears the queue. A delivery that cannot
      # proceed (a compaction, a block) therefore leaves the message queued and
      # visible instead of in no payload at all.
      peer = entry(:agent, "peer", "peer note")
      state = inbox_state([peer], "act")
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      {state, {:inbox_drain, [^peer], content, _parts}} = run({:drain_inbox}, state)

      assert content == "[From agent peer | mode: act]\npeer note"
      assert state.live.inbox == [peer]
      refute_received {:chat_inbox, _}
    end

    test "consume_inbox clears exactly the peeked batch and sends one frame per consume" do
      # intentional: the consume half is emitted by the branch that actually
      # appended the message, and it clears only the batch the peek delivered —
      # anything the peek did not take stays queued and stays on the wire. One
      # consume is one `chat:inbox` frame, a removal delta naming the ids that
      # went (issue #27) — never the queue that is left.
      peer = entry(:agent, "peer", "peer note")
      alice = entry(:user, "alice", "human note", "plan")
      state = inbox_state([peer, alice], "act")
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      {state, nil} = run({:consume_inbox, [peer]}, state)

      assert state.live.inbox == [alice]

      assert_receive {:chat_inbox, %{op: "remove", count: 1, ids: [id]}}
      assert id == peer.id
      refute_received {:chat_inbox, _}

      # The batch was the whole queue: the frame reports an empty inbox.
      {state, nil} = run({:consume_inbox, [alice]}, state)

      assert state.live.inbox == []
      assert_receive {:chat_inbox, %{op: "remove", count: 0, ids: [id]}}
      assert id == alice.id
      refute_received {:chat_inbox, _}
    end

    test "drain_inbox :append appends the batch and consumes it without a preflight" do
      # intentional: the loop breaker's give-up shape (#26). The executor builds
      # the message from the peeked batch and appends it directly — no
      # `start_chat/3`, so the ack cannot re-enter the compaction decision it
      # just gave up on — then consumes exactly the batch it appended.
      peer = entry(:agent, "peer", "peer note")
      state = inbox_state([peer], "act")
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      # The append goes through `MessageAppender`, so its row lands in the DB —
      # the real observable, and the one this test always meant. It used to
      # assert the fixture's "Failed to persist message" warning instead, which
      # was evidence only that the fixture owned no row, and racy: a concurrent
      # test's `capture_log` captures whole-VM output, so it could swallow the
      # very line being asserted on.
      {state, nil} = run({:drain_inbox, :append}, state)

      assert length(Persistence.load_full_messages(state.space_id, state.name)) == 1

      assert state.live.inbox == []

      assert [
               {:user,
                %User{
                  parts: [
                    %Part.Text{
                      text: "[From agent peer | mode: act]\npeer note"
                    }
                  ]
                }}
             ] = state.chat_state.messages

      assert_receive {:chat_inbox, %{op: "remove", count: 0, ids: [id]}}
      assert id == peer.id
      refute_received {:chat_inbox, _}
    end

    test "drain_inbox is a no-op on an empty inbox" do
      assert {_state, nil} = run({:drain_inbox})
      assert {_state, nil} = run({:drain_inbox, :append})
      assert {_state, nil} = run({:consume_inbox, []})
    end

    test "drain_inbox applies the batch's human mode and otherwise leaves the mode alone" do
      # intentional: one mode per delivered batch, chosen by
      # `Inbox.Mode.drain_mode/1` and applied at the peek (never at enqueue time,
      # where it would re-resolve the ongoing turn's caps). The batch is the
      # queue's head — an agent run, or a lone human message — so a human entry
      # behind an agent run is not part of this delivery at all.
      peer = entry(:agent, "peer", "peer note")
      human = entry(:user, "alice", "human note", "plan", true)

      # An agent-run head is delivered under the agent's current mode; the peek
      # consumes nothing, so the queue is untouched (including the human entry
      # behind the batch).
      {state, {:inbox_drain, [^peer], content, _parts}} =
        run({:drain_inbox}, inbox_state([peer, human], "act"))

      assert state.live.inbox == [peer, human]
      assert state.live.mode == "act"
      assert content == "[From agent peer | mode: act]\npeer note"

      # A lone human message runs in its own mode, and it carries its own
      # header: a queued human message must read like one typed while the agent
      # was idle (issue #31 decision 8).
      {state, {:inbox_drain, [^human], content, _parts}} =
        run({:drain_inbox}, inbox_state([human], "act"))

      assert state.live.inbox == [human]
      assert state.live.mode == "plan"
      assert content == "[From user @alice | mode: plan]\nhuman note"

      # A mode this build does not know resolves to `Nest.Modes.default/0`,
      # exactly as an idle chat's request would, so `currentMode` never holds a
      # mode nothing can honour.
      bogus = %{human | mode: "bogus"}

      {state, {:inbox_drain, [^bogus], _content, _parts}} =
        run({:drain_inbox}, inbox_state([bogus], "act"))

      assert state.live.mode == "act"
    end

    test "Turn.drain_inbox/1 reports :queued when the delivery parks for a compaction" do
      # intentional: under peek-then-consume the executor leaves the queue
      # alone, so "the inbox is empty" no longer means "delivered". A drain
      # whose delivery parked — here a compaction it needed before it could
      # fit — still holds the message, so the reply to `handle_delivery/3` is
      # `:queued`, not the `:delivered` the consume-first design reported.
      messages = [system_msg(), user_msg(), assistant_msg(), user_msg()]
      base = state()

      content = "[Message from agent \"peer\"]\npeer note"
      projected = messages ++ [Dispatch.build_user_message(content, "act")]
      limit = ConversationSize.size(projected) + 8_191

      state = %{
        base
        | chat_state: %{base.chat_state | messages: messages},
          llm_metrics: %{base.llm_metrics | context_limit: limit}
      }

      assert Dispatch.preflight_decision(projected, limit) == :needs_compaction,
             "the fixture must force the :needs_compaction branch"

      peer = entry(:agent, "peer", "peer note")
      state = inbox_state([peer], "act", state)

      {state, :queued} = Turn.drain_inbox(state)

      assert state.live.inbox == [peer]
      assert state.live.machine.kind == :compaction
      assert state.live.machine.pending_user_message == nil
    end

    test "descendant bookkeeping: usage, stop_all_children and the per-child actions" do
      {state, nil} = run({:merge_usage, "kid", %{output_tokens: 4}})
      assert state.llm_metrics.descendant_usage.output_tokens == 4

      {state, nil} = run({:stop_all_children}, state)
      assert state.live.machine.children.children == %{}

      # No capture: `stop_one/3`'s `{:error, :not_found}` arm logs nothing, so
      # there is no line to assert on and a capture could only hide one.
      assert {_state, nil} = run({:stop_child, "missing"}, state)
      assert {_state, nil} = run({:archive_child, "missing"}, state)
    end

    test "commit_compaction with an empty summary returns commit_error" do
      # The four keys the executor reads, `preserve` included: this fixture must
      # not pass only because validation fails before that read.
      data = %{
        summary_text: "",
        summary_assistant: {:assistant, %Nest.Messages.Assistant{parts: [], api_logs: []}},
        carried_entry: nil,
        preserve: nil
      }

      assert {_state, {:commit_error, _reason}} = run({:commit_compaction, data})
    end

    test "status, notification, error and compaction broadcasts" do
      state = state()
      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      {_state, nil} = run({:broadcast, :status, nil}, state)
      assert_receive {:chat_status, _}

      {_state, nil} = run({:broadcast, {:notification, %{type: "x"}}, nil}, state)
      assert_receive {:chat_notification, %{type: "x"}}

      # All three of these go through `Broadcasts.log_error`, so the capture
      # asserts on the lines it would otherwise only hide.
      log =
        capture_log(fn ->
          {_state, nil} = run({:broadcast, {:error, 0, "oops"}, nil}, state)
          {_state, nil} = run({:broadcast, {:compaction_error, "nope"}, nil}, state)
          {_state, nil} = run({:broadcast, {:compaction_loop, "loop", 3, 3}, nil}, state)
        end)

      assert log =~ "chat:error"
      assert log =~ "oops"
      assert_receive {:chat_error, %{content: "oops"}}
      assert_receive {:chat_error, %{compactionError: true}}
    end

    test "stage_compaction spawns the compactor worker" do
      {_state, follow} = run({:stage_compaction, ctx()})
      assert {:worker_started, _ref, pid, :http} = follow
      Process.exit(pid, :kill)
    end

    test "fail_turn formats a stacktrace snippet" do
      # The formatted stacktrace goes into the `chat_crashed` log line, which is
      # what this test is about — so assert on it rather than silencing it.
      log =
        capture_log(fn ->
          {_state, nil} =
            run(
              {:fail_turn, %RuntimeError{message: "boom"}, [{__MODULE__, :test, 1, []}]},
              state()
            )
        end)

      assert log =~ "chat_crashed"
      assert log =~ "boom"
    end
  end

  describe "give-up paths through the settle loop" do
    test "a refused append on the loop ack's drain leaves the batch queued and fails loudly" do
      # intentional: `{:drain_inbox, :append}` must never consume a batch it
      # did not append — that would be the "in neither the queue nor the
      # transcript" state #26 exists to eliminate. Driven through the real
      # settle loop with a context limit that refuses every append, so the
      # appender's `:invalid` refusal is the branch the path actually hits.
      base = state()
      peer = entry(:agent, "peer", "peer note")

      state = inbox_state([peer], "act", base)
      state = %{state | llm_metrics: %{base.llm_metrics | context_limit: 1}}

      machine = %{state.live.machine | phase: :compaction_loop_detected, loop_count: 3}
      state = %{state | live: %{state.live | machine: machine}}

      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{state.space_id}:#{state.name}")

      {result, log} = with_log(fn -> Turn.settle(state, :loop_ack) end)

      assert {:ok, settled} = result

      # Nothing consumed the batch: it is still queued, and no `chat:inbox`
      # frame was emitted at all (a consume is the only thing that sends one),
      # while the status payload keeps the queue visible to a client.
      assert settled.live.inbox == [peer]
      refute_received {:chat_inbox, _}
      assert_receive {:chat_status, %{status: "context_overflow", pendingMessageCount: 1}}

      # And the refusal is visible: the turn fails with `chat:error` rather
      # than dropping the message, and the agent ends in a defined status.
      assert_receive {:chat_error, %{content: content}}
      assert content =~ "refusing to send/store"

      assert log =~ "chat_crashed"
      assert log =~ "refusing to send/store"
      assert Machine.status_for(settled.live.machine) == :context_overflow
    end

    test ":reserve_exhausted appends the parked chat request instead of stranding it" do
      # intentional: #29's whole claim is that the message ends up on a payload.
      # This drives the real settle loop (machine decision, executor append,
      # derived status) rather than only asserting an action list. The
      # compaction plan cannot be staged at all when there is no system message
      # and no vocation (`{:error, :reserve_exhausted}`), which is the arm's
      # precondition.
      #
      # Driven from `:idle` through a *fresh* plan, because a retry no longer
      # re-plans — it re-sends the committed request — so `:retry_compaction`
      # can no longer reach this arm at all.
      base = %{state() | vocation: nil}

      machine = %{
        base.live.machine
        | phase: :idle,
          pending_user_message:
            {:user_message, Dispatch.build_user_message("held message", "act", sender: :user)}
      }

      state = %{base | live: %{base.live | machine: machine}}

      # The append goes through `MessageAppender`, so its row lands in the DB.
      # This used to assert the fixture's "Failed to persist message" warning,
      # which only showed the fixture owned no row — and a concurrent test's
      # `capture_log` can swallow the line it asserted on.
      #
      # The `chat:error` line is the arm's own precondition — a compaction that
      # cannot be planned — so it is captured *and asserted* rather than
      # silenced: a capture whose result is unused can only hide output.
      log =
        capture_log(fn ->
          {:ok, settled} = Turn.settle(state, {:compact_request, nil})
          send(self(), {:settled, settled})
        end)

      assert log =~ "Cannot compact"
      assert_receive {:settled, settled}

      # Three rows: the runtime's notice, the bridge ack the append path inserts
      # between two user rows, and the parked message.
      assert length(Persistence.load_full_messages(state.space_id, state.name)) == 3

      # A defined status, the slot cleared (so a later resume cannot append the
      # message twice) and the message in the transcript — behind the notice
      # that answers for the `context-compact` call's own claim.
      assert Machine.status_for(settled.live.machine) == :idle
      assert settled.live.machine.pending_user_message == nil

      assert [
               {:user, %User{parts: [%Part.Text{text: notice}]}},
               {:assistant, _ack},
               {:user, %User{parts: [%Part.Text{text: text}]}}
             ] = settled.chat_state.messages

      assert notice =~ "Compaction did not start"
      assert text == "[From user | mode: act]\nheld message"
    end
  end

  describe "Turn.settle quarantine" do
    test "an undeclared event fails the turn to idle instead of wedging it busy" do
      base = state()

      # A busy (non-idle) machine, so the quarantine path must fail the
      # turn rather than leave it stuck. `space_id: nil` keeps the
      # recovery append out of the DB.
      machine = %{
        base.live.machine
        | phase: :generating,
          kind: :chat,
          work: %{base.live.machine.work | worker_kind: :http}
      }

      machine = Machine.owe_replies(machine, ["peer"])
      busy = %{base | space_id: nil, live: %{base.live | machine: machine}}

      Phoenix.PubSub.subscribe(Nest.PubSub, "agent:#{busy.space_id}:#{busy.name}")

      {result, log} =
        with_log(fn ->
          settled = Turn.settle(busy, {:totally_unknown_event})

          # The quarantine is a terminal site, so a reply the turn was holding is
          # given up with it. The requester is unreachable here (`space_id: nil`),
          # so the give-up is refused — and the notification that proves the
          # warning was written arrives after it, inside this capture.
          assert_receive {:chat_notification, %{type: "reply_give_up_failed"}}, 1_000
          settled
        end)

      assert {:ok, settled} = result
      assert Machine.status_for(settled.live.machine) == :idle
      assert settled.live.machine.owed_replies == %{}
      assert log =~ "quarantined"
      assert log =~ "reply give-up (quarantine) could not reach peer"
      assert_received {:chat_error, %{content: content}}
      assert content =~ "quarantined"
    end
  end
end
