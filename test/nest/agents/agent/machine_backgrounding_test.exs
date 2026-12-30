defmodule Nest.Agents.Agent.MachineBackgroundingTest do
  @moduledoc """
  The mid-batch backgrounding transition (issue #36, step 3).

  A message that arrives while a tool batch is executing is delivered *now*: the
  batch moves out of `worker_ref`/`active_worker` into `work.backgrounded`, its
  calls are answered by the synthetic result, and the turn continues with the
  delivered message. `MachineBackgroundedTest` covers step 2's routing of an
  entry that already exists; this file covers how the entry is created, what the
  delivery appends, and that the result still finds its entry while a *new*
  batch is in flight.
  """

  use ExUnit.Case, async: true

  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Repair
  alias Nest.Agents.Agent.Turn.Dispatch
  alias Nest.LLM.Preflight
  alias Nest.LLM.RunResponse
  alias Nest.Messages.Assistant
  alias Nest.Messages.MessageList
  alias Nest.Messages.Part
  alias Nest.Messages.Tool
  alias Nest.Messages.ToolCall
  alias Nest.Messages.User

  describe "a delivery while a batch executes" do
    test "backgrounds the batch and continues the turn with the delivered message" do
      m = executing_state()
      entries = [entry("peer note")]

      {:ok, actions, next} = Machine.step(m, {:inbox_drain, entries, "peer note", nil})

      ref = m.work.worker_ref
      calls = MessageList.unpaired_tail_tool_uses(m.work.ctx.messages)

      assert [{:append_many, [synthetic, ack, user]}, {:consume_inbox, ^entries}, :iterate] =
               actions

      # The synthetic result answers *every* pending call: a partial answer
      # appends fine and then fails the turn at the next `:iterate`, and a
      # missing answer would be dropped as `:stale` and strand the turn.
      assert {:tool, %Tool{parts: parts}} = synthetic
      assert Enum.map(parts, & &1.tool_call_id) == Enum.map(calls, & &1.id)

      assert Enum.all?(
               parts,
               &(&1.is_error == false and &1.content =~ "moved to the background")
             )

      # The ack is the machine's own, not the live-bridge alternation ack: it
      # has to say what happened to the call.
      assert {:assistant, %{parts: [%Part.Text{text: ack_text}]}} = ack
      assert ack_text =~ "running in the background"

      assert {:user, %User{parts: [%Part.Text{text: text}]}} = user
      # The delivered row is the batch's own rendering, each body headered
      # (`Inbox.Render`), so the event carries that text — as the executor's
      # peek hands it over.
      assert text == "[From agent peer | mode: chat]\npeer note"

      # The batch moved out of the worker fields — which `Phase.enter/4` nulls —
      # into the entry its late result is routed on, ids and all: the ids are
      # what a worker's death names the promises it closes by (a result names
      # its own), and what the stop's cancellation record counts.
      assert next.work.backgrounded == %{ref => %{pid: m.work.active_worker, ids: ["c1"]}}
      assert next.work.worker_ref == nil
      assert next.work.active_worker == nil

      # The turn continues in `:generating`. Staying in `:executing_tools` would
      # strand it: `:iterate` is ignored there.
      assert next.phase == :generating and next.kind == :chat
      Machine.validate!(next)

      # What the model is shown next — the batch's assistant, the synthetic
      # result, the ack and the delivered message — is a wire-valid request.
      assert Preflight.validate_request(m.work.ctx.messages ++ [synthetic, ack, user]) == :ok
    end

    test "a :runtime entry delivered by the backgrounding path keeps its fulfilled ids" do
      # The delivery a restart would otherwise misread: batch A was backgrounded,
      # A's result arrived while batch B was executing (so the notice queued),
      # and the next message arrives while B still executes — `Inbox.batch/1`
      # peeks the notice alone and *this* path delivers it. The message is built
      # by `Inbox.build_drained_message/3`, the only writer of the fulfilled
      # marker, so A's promise is marked kept. Built with
      # `Dispatch.build_user_message/2` instead, A's synthetic
      # `state: "backgrounded"` part stays unfulfilled and a later load appends
      # "lost when this agent restarted" for a result already in the transcript.
      base = put_messages(executing_state(), promised_tail())
      m = %{base | work: %{base.work | worker_ref: make_ref()}}

      entries = [notice_entry(["call_1"])]

      {:ok, [{:append_many, [synthetic, ack, delivered]}, {:consume_inbox, ^entries}, :iterate],
       _next} = Machine.step(m, {:inbox_drain, entries, "the backgrounded call finished", nil})

      assert {:user, %User{metadata: metadata}} = delivered
      assert metadata["backgrounded_fulfilled_ids"] == ["call_1"]

      # The load path agrees. The batch *this* delivery moved to the background
      # (call_2) is still running, so its promise is the only one left open: the
      # notice's call_1 is not reported, and the loss recorded is call_2's alone.
      loaded = m.work.ctx.messages ++ [synthetic, ack, delivered]

      assert {:lost_promises, record} = Repair.classify_load(loaded, "act")

      assert Enum.any?(
               record,
               &match?({:assistant, %{metadata: %{"backgrounded_lost_ids" => ["call_2"]}}}, &1)
             )
    end

    test "a :query mid-batch incurs the reply debt and fires the context notice" do
      # The two effects `start_chat/3`'s `:fits` branch owns that the
      # backgrounding path has to reach through the *same* assembly
      # (`Machine.Delivery`):
      #
      #   * the reply obligation a delivered `:query` incurs (issue #31 §1.3).
      #     Without it a later failure, block or restart gives up nothing for
      #     the requester, whose `agents-wait` then just times out.
      #   * the context-threshold notice, which has to land *between* the
      #     synthetic batch and the delivered message: a notice pair is
      #     assistant-shaped, so after the user message the request would end on
      #     an assistant and `Preflight.validate_request/1` would fail it.
      #
      # The limit is small enough that the padded transcript crosses 25% of the
      # working budget (reserve 8_192, budget 1_808, so 25% is ~452 tokens) and
      # large enough that the delivery still fits it.
      base = put_messages(executing_state(), padded_tail())

      m = %{
        base
        | work: %{
            base.work
            | ctx: %{base.work.ctx | context_limit: 10_000, crossed_thresholds: MapSet.new()}
          }
      }

      entries = [entry("the question", :query, "alice")]

      {:ok, actions, next} = Machine.step(m, {:inbox_drain, entries, "the question", nil})

      # The debt is the boundary's own shape: one key per named query sender,
      # its reminder count starting at 0.
      assert next.owed_replies == %{"alice" => 0}

      assert [
               {:append_many, [synthetic, ack]},
               {:append_many, [notice, notice_ack]},
               {:set_crossed_thresholds, _},
               {:set_context_projection, _used},
               {:append, delivered},
               {:consume_inbox, ^entries},
               :iterate
             ] = actions

      assert {:user, %User{parts: [%Part.Text{text: notice_text}]}} = notice
      assert notice_text =~ "Context at 25%"

      assert {:assistant, %Assistant{parts: [%Part.Text{text: ack_text}]}} = notice_ack
      assert ack_text == "Okay, context noted."

      assert {:user, %User{parts: [%Part.Text{text: text}]}} = delivered
      assert text == "[From agent alice, agents-send reply required | mode: chat]\nthe question"

      # The threshold is recorded on the machine, so it does not fire again for
      # this segment.
      assert next.work.ctx.crossed_thresholds == MapSet.new([:p25])

      # The delivered batch still leaves a wire-valid transcript.
      transcript = m.work.ctx.messages ++ [synthetic, ack, notice, notice_ack, delivered]

      assert Preflight.validate_request(transcript) == :ok
    end
  end

  describe "the guard (decision D3)" do
    test "a delivery that would not fit is declined, not dispatched" do
      # Backgrounding *dispatches* the delivered message, so a delivery the turn
      # boundary would have compacted for or blocked on is declined here
      # instead: the entries stay queued and the boundary runs the real
      # decision. The fixture's own decision is asserted, so the test cannot
      # pass by a limit that happens to fit.
      cases = [
        {"needs compaction", 8_300, :needs_compaction},
        {"cannot compact", 100, :cannot_compact}
      ]

      for {label, limit, expected} <- cases do
        base = put_messages(executing_state(), over_budget_tail())
        m = %{base | work: %{base.work | ctx: %{base.work.ctx | context_limit: limit}}}
        user = Dispatch.build_user_message("peer note", "chat")

        assert ^expected = Dispatch.preflight_decision(m.work.ctx.messages ++ [user], limit),
               "#{label}: the fixture must decide #{inspect(expected)}"

        assert {:ignore, :delivery_would_not_fit, ^m} =
                 Machine.step(m, {:inbox_drain, [entry("peer note")], "peer note", nil}),
               "#{label}: the delivery must stay queued"
      end
    end

    test "a delivery with nothing to background is a no-op that leaves the entries queued" do
      base = executing_state()

      cases = [
        {"no live worker", %{base | work: %{base.work | active_worker: nil}}},
        {"no worker ref", %{base | work: %{base.work | worker_ref: nil}}},
        {"nothing left to answer",
         %{base | work: %{base.work | ctx: %{base.work.ctx | messages: answered_tail()}}}},
        {"no context at all", %{base | work: %{base.work | ctx: nil}}}
      ]

      for {label, m} <- cases do
        entries = [entry("peer note")]

        # The machine comes back untouched, so the entries are still queued and
        # the turn boundary drains them exactly as it did before.
        assert {:ignore, :no_batch_to_background, ^m} =
                 Machine.step(m, {:inbox_drain, entries, "peer note", nil}),
               "#{label} must not background anything"
      end
    end
  end

  describe "the recorded call count (issue #36 step 4)" do
    test "a multi-call batch records how many calls it answered" do
      m =
        put_messages(executing_state(), [
          system_message(),
          user_message(),
          assistant_tool_call(2, ["c1", "c2", "c3"])
        ])

      {:ok, _actions, next} =
        Machine.step(m, {:inbox_drain, [entry("peer note")], "peer note", nil})

      # One entry per *batch*, so the entry count says nothing about how many
      # promises the batch holds: the stop's cancellation record counts calls,
      # and it counts them off this field.
      assert next.work.backgrounded ==
               %{m.work.worker_ref => %{pid: m.work.active_worker, ids: ["c1", "c2", "c3"]}}
    end
  end

  describe "the two-batch interleaving" do
    test "batch A's real result finds its entry while batch B is in flight" do
      m = executing_state()
      ref_a = m.work.worker_ref
      pid_a = m.work.active_worker

      # A message arrives mid-batch, so batch A moves to the background.
      {:ok, _actions, m} =
        Machine.step(m, {:inbox_drain, [entry("first note")], "first note", nil})

      assert %{^ref_a => %{pid: ^pid_a}} = m.work.backgrounded

      # The delivered message's turn runs, the model asks for a second batch,
      # and batch B's worker starts.
      ref_b = make_ref()
      m = start_batch(m, ref_b)

      assert m.phase == :executing_tools
      assert m.work.worker_ref == ref_b

      # A's real result arrives while B is in flight. The routing keys on the
      # entry, not on `worker_ref` — which now belongs to B — so a
      # `valid_ref?/2`-style check would drop A's result as stale.
      results = [result("A finished")]
      {:ok, [delivery], m} = Machine.step(m, {:tool_results, ref_a, results})

      # The delivery carries the ids its notice answers: the fulfilled marker
      # a later load reads to tell this kept promise from a lost one.
      assert {:deliver_backgrounded, ref_a, {:results, ^results}, ["c1"]} = delivery
      assert m.work.backgrounded == %{}

      # B is untouched, and A's ref can never answer twice.
      assert m.work.worker_ref == ref_b
      assert {:ignore, :stale_result, _m} = Machine.step(m, {:tool_results, ref_a, results})
    end
  end

  describe "the deferral armed at the batch's start (issue #103)" do
    test "a batch that starts with messages queued drains them" do
      # The reported window: a message arrives while the model is still
      # streaming the response that asks for this batch, so the streaming arm
      # queues it — there is no batch to background yet — and nothing asked
      # again once the batch existed. The message then waited for the *next*
      # arrival to land while the batch executed, so its delivery was one
      # message late. The worker registering is the moment the batch becomes
      # interruptible, so the same question belongs here.
      base = queued_state()
      ref = make_ref()

      assert {:ok, [{:drain_inbox}], next} =
               Machine.step(base, {:worker_started, ref, self(), :tools})

      # The registration lands before the drain runs — the actions are executed
      # against `next` — which is exactly what lets the drain background *this*
      # batch instead of finding nothing to move.
      assert next.work.worker_ref == ref
      assert next.work.active_worker == self()
      assert next.phase == :executing_tools
    end

    test "nothing is drained when there is nothing to defer" do
      # A batch that starts with an empty queue: no message is waiting, so the
      # worker registration stays action-free, exactly as it was before.
      assert {:ok, [], _} =
               Machine.step(executing_state(), {:worker_started, make_ref(), self(), :tools})

      # A worker that is not an interruptible batch — the HTTP request in flight,
      # which #15's rule never interrupts — arms nothing even with a queue full.
      # The gate is the *phase* the machine is in, not the kind of worker that
      # just started, so a compactor's worker (also `:http`) is covered by the
      # same clause.
      base = queued_state()
      generating = %{base | phase: :generating, work: %{base.work | worker_kind: :http}}

      assert {:ok, [], _} =
               Machine.step(generating, {:worker_started, make_ref(), self(), :http})
    end
  end

  # Issue #161. A backgrounded batch's result is queued as a `:runtime` entry.
  # The two decisions that can deliver it are the turn boundary and the deferral
  # at a batch's birth, and today neither can tell a notice from a human message:
  # the context carries `inbox_count` and nothing else. So the boundary refuses —
  # the tail a backgrounding delivery leaves is a `user` row, the one shape
  # `deliverable_tail?/1` does not accept — and the deferral fires kind-blind,
  # which delivers the notice by backgrounding the *next* batch at birth. That
  # is the permanent one-behind and the one synthetic pair per tool call the
  # issue reports.
  #
  # The contract these pin: a queued notice is delivered at the next decision
  # point, and it never arms a preemption.
  describe "a queued backgrounded result (#161)" do
    test "is delivered by the turn boundary, on the tail a backgrounding delivery leaves" do
      m = notice_queued_state()

      # The delivery appends the synthetic result, the ack and the delivered
      # message, so the tail is a `user` row.
      assert {:user, _} = List.last(m.work.ctx.messages)
      assert Machine.Boundary.drain?(m)
    end

    test "does not arm the deferral at the next batch's birth" do
      assert Machine.Backgrounding.deferred_actions(executing_notice_queued_state()) == []
    end

    test "but a queued human message still does" do
      # The rule is narrow: only a notice waits for the boundary. An entry the
      # context cannot name is treated as one that preempts, so every hand-built
      # fixture that sets only `inbox_count` keeps its old meaning.
      assert Machine.Backgrounding.deferred_actions(queued_state()) == [{:drain_inbox}]
    end

    # Issue #251: the head-kind check suppressed preemption for the *whole*
    # queue, so a real note queued behind a `:runtime` notice waited the full
    # batch. The signal is now whole-queue (`inbox_preempts`).
    test "a note queued behind a :runtime head still arms the deferral" do
      m =
        put_ctx(executing_state(),
          inbox_count: 2,
          inbox_head_kind: :runtime,
          inbox_preempts: true
        )

      assert Machine.Backgrounding.deferred_actions(m) == [{:drain_inbox}]
    end

    test "a note behind a :runtime head arms the deferral at the batch's birth" do
      # `{:worker_started, …, :tools}` is the moment the #103 deferral fires:
      # the batch becomes interruptible with the queue already waiting on it.
      m =
        put_ctx(executing_state(),
          inbox_count: 2,
          inbox_head_kind: :runtime,
          inbox_preempts: true
        )

      ref = make_ref()

      assert {:ok, [{:drain_inbox}], next} =
               Machine.step(m, {:worker_started, ref, self(), :tools})

      assert next.phase == :executing_tools and next.work.worker_ref == ref
    end
  end

  describe "a wait tool's batch backgrounded (issue #251)" do
    test "a late waiting result sets awaiting_watch, so the turn cannot finalize :clean" do
      # `WaitRest.step/2` is the only other place the marker is set, and a
      # backgrounded batch's late result takes this route instead — so without
      # the marker here the turn could finalize `:clean` and tell a tree parent
      # it finished while the watch is outstanding.
      m = executing_state()
      ref = m.work.worker_ref

      m = %{
        m
        | work: %{m.work | backgrounded: %{ref => %{pid: m.work.active_worker, ids: ["c1"]}}}
      }

      wait = %Nest.Messages.ToolResult{
        tool_call_id: "c1",
        name: "agents-wait",
        content: "Watching bob.",
        is_error: false,
        state: "waiting"
      }

      {:ok, actions, next} = Machine.step(m, {:tool_results, ref, [wait]})

      assert [{:deliver_backgrounded, ^ref, {:results, [^wait]}, ["c1"]}] = actions
      assert next.work.awaiting_watch
      assert Machine.Phase.finalize_tag(next) == {:finalize, :waiting}

      # An ordinary result leaves the marker off: the turn really is done.
      ordinary = %{wait | name: "shell-cmd", state: nil}
      {:ok, _actions, done} = Machine.step(m, {:tool_results, ref, [ordinary]})
      refute done.work.awaiting_watch
      assert Machine.Phase.finalize_tag(done) == {:finalize, :clean}
    end
  end

  # --- helpers ---

  # Drive the machine through one model turn that asks for a tool batch and
  # whose worker starts: the state every `:executing_tools` fixture here needs.
  defp start_batch(m, ref) do
    http_ref = make_ref()
    {:ok, [], m} = Machine.step(m, {:worker_started, http_ref, self(), :http})
    {:ok, _actions, m} = Machine.step(m, {:http_ok, http_ref, response()})
    {:ok, _actions, m} = Machine.step(m, {:preflight_result, :fits})
    {:ok, [], m} = Machine.step(m, {:worker_started, ref, self(), :tools})
    m
  end

  defp executing_state do
    ref = make_ref()

    machine =
      Machine.new(
        phase: :executing_tools,
        kind: :chat,
        work: %Machine.Work{
          worker_kind: :tools,
          worker_ref: ref,
          active_worker: self(),
          ctx: ctx(),
          max_iterations: 10,
          active_message_index: 2
        }
      )

    # The turn that asked for the batch: the assistant carrying the calls, whose
    # ids the synthetic result has to answer.
    put_messages(machine, [system_message(), user_message(), assistant_tool_call()])
  end

  # The same interruptible batch, with messages already queued: the shape a
  # batch starts in when the message that arrived while the model was still
  # streaming has been waiting for it (issue #103).
  defp queued_state do
    base = executing_state()
    %{base | work: %{base.work | ctx: Map.put(base.work.ctx, :inbox_count, 1)}}
  end

  # A queued backgrounded notice (`Inbox.enqueue_runtime/3`'s entry) on the tail
  # a backgrounding delivery leaves, in a context that can name what is queued.
  # Nothing is in flight: the delivery that left this tail moved the batch to
  # `work.backgrounded` and cleared the worker, which is the state the notice is
  # drained in.
  defp notice_queued_state do
    base = put_messages(executing_state(), delivered_tail())

    put_ctx(%{base | work: %{base.work | active_worker: nil}},
      inbox_count: 1,
      inbox_head_kind: :runtime,
      inbox_preempts: false
    )
  end

  # The same notice queued while a batch is interruptible: the moment the
  # deferral used to fire and steal the batch.
  defp executing_notice_queued_state do
    put_ctx(executing_state(),
      inbox_count: 1,
      inbox_head_kind: :runtime,
      inbox_preempts: false
    )
  end

  defp put_ctx(m, kv), do: %{m | work: %{m.work | ctx: Enum.into(kv, m.work.ctx)}}

  # The shape a backgrounding delivery leaves: the synthetic result, its ack, and
  # the delivered message as the tail.
  defp delivered_tail do
    [
      system_message(),
      user_message(1, "hi"),
      assistant_tool_call(2, ["call_1"]),
      backgrounded_result(3, ["call_1"]),
      assistant_text(4, "ok"),
      user_message(5, "more")
    ]
  end

  # The same transcript, with the batch's call already answered (so there is
  # nothing left to background).
  defp answered_tail do
    [system_message(), user_message(), assistant_tool_call(), tool_result()]
  end

  # A transcript whose projected total is over a tight limit while its system
  # prompt alone stays under it. Both halves matter: the head between the system
  # prompt and the last user message has to be non-empty (or compaction is a
  # no-op and the decision is `:cannot_compact` at any limit), and the padded
  # body keeps the margin from depending on the estimator's per-message
  # overhead.
  defp over_budget_tail do
    [
      system_message(),
      user_message(1, String.duplicate("x", 2_000)),
      assistant_text(2, "ok"),
      user_message(3, "more"),
      assistant_tool_call(4, ["c1"])
    ]
  end

  defp put_messages(m, messages) do
    %{m | work: %{m.work | ctx: %{m.work.ctx | messages: messages}}}
  end

  # A transcript carrying an unfulfilled backgrounded promise (batch A) and a
  # live batch's unanswered call (batch B): the shape a notice delivery happens
  # in. The wire sequence is valid — assistant tool_use, its synthetic result,
  # an ack, a user message, the live batch's tool_use.
  defp promised_tail do
    [
      system_message(),
      user_message(1, "hi"),
      assistant_tool_call(2, ["call_1"]),
      backgrounded_result(3, ["call_1"]),
      assistant_text(4, "ok"),
      user_message(5, "more"),
      assistant_tool_call(6, ["call_2"])
    ]
  end

  defp backgrounded_result(index, ids) do
    parts =
      for id <- ids do
        %Part.ToolResult{
          tool_call_id: id,
          name: "shell-cmd",
          arguments: %{},
          content: "The shell-cmd call was moved to the background.",
          is_error: false,
          state: "backgrounded"
        }
      end

    {:tool, %Tool{index: index, parts: parts, api_logs: []}}
  end

  # A `:runtime` entry for a backgrounded batch's result, as the delivery queued
  # it (`Inbox.enqueue_runtime/3`): the ids it answers ride the entry.
  defp notice_entry(fulfilled_ids) do
    %{
      from: nil,
      content: "Your backgrounded command (shell-cmd) finished.",
      timestamp: DateTime.utc_now(),
      kind: :runtime,
      mode: nil,
      fulfilled_ids: fulfilled_ids
    }
  end

  defp entry(content, kind \\ :agent, from \\ "peer") do
    %{from: from, content: content, timestamp: DateTime.utc_now(), kind: kind, mode: nil}
  end

  # The batch fixture's transcript with a body big enough to cross 25% of a
  # 10_000-token limit's working budget (reserve 8_192, budget 1_808, so 25%
  # fires at ~452 tokens) while staying well under it, and with the assistant
  # carrying the batch's unanswered call still as the tail.
  defp padded_tail do
    [
      system_message(),
      user_message(1, String.duplicate("x", 3_000)),
      assistant_tool_call(2, ["c1"])
    ]
  end

  defp result(content) do
    %Part.ToolResult{
      tool_call_id: "c1",
      name: "shell-cmd",
      arguments: %{},
      content: content,
      is_error: false
    }
  end

  defp assistant_tool_call(index \\ 2, ids \\ ["c1"]) do
    {:assistant,
     %Nest.Messages.Assistant{
       index: index,
       parts: Enum.map(ids, &%Part.ToolUse{id: &1, name: "shell-cmd", arguments: %{}}),
       api_logs: []
     }}
  end

  defp assistant_text(index, text) do
    {:assistant,
     %Nest.Messages.Assistant{index: index, parts: [%Part.Text{text: text}], api_logs: []}}
  end

  defp tool_result do
    {:tool, %Tool{index: 3, parts: [result("ok")], api_logs: []}}
  end

  defp user_message(index \\ 1, text \\ "hi") do
    {:user, %User{index: index, parts: [%Part.Text{text: text}], api_logs: []}}
  end

  defp system_message do
    {:system, %Nest.Messages.System{index: 0, parts: [%Part.Text{text: "sys"}], api_logs: []}}
  end

  defp response do
    %RunResponse{
      text: "second",
      thinking: nil,
      tool_calls: [
        %ToolCall{id: "c2", name: "shell-cmd", arguments: %{}}
      ],
      refusal: nil,
      stop_reason: :tool_calls,
      model: "m",
      usage: %{}
    }
  end

  defp ctx do
    %{
      agent_pid: self(),
      agent_name: "a",
      space_id: 1,
      client_config: %Nest.LLM.ClientConfig{client: Nest.LLM.MockClient, model: "m"},
      tools: [],
      tool_choice: :auto,
      caps: %{},
      context_limit: 100_000,
      context_limit_source: :default,
      messages: [],
      tmp_path: nil,
      workspace_path: nil,
      mode: "chat",
      next_message_index: 4,
      crossed_thresholds: %MapSet{},
      context_projection: nil,
      api_log_sequences: %{},
      vocation: nil,
      depth: 0,
      # A space that opted in: the notices are off by default (issue #176), and
      # one test here is about the notice the delivery path appends.
      context_warnings: true
    }
  end
end
