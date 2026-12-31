defmodule Nest.Agents.Agent.BusyEditNoticeTest do
  @moduledoc """
  The model-change notice when the edit lands while the agent is not idle
  (issue #254).

  An edit is accepted in every status, the state mutation applies at once, and
  the notice is delivered by the ordinary inbox drain at the next boundary:
  the turn boundary after a tool batch, a compaction resume, or an unblock of a
  blocked phase. The queued notice is one `:runtime` entry holding the body
  (the drain adds `[From nest runtime | mode: M]`), a second edit replaces a
  still-queued notice rather than adding one. An edit unblocks `:model_missing`
  (the recovery it exists for) and `:context_overflow` when the new context
  limit is larger; every other blocked phase keeps its own exit.

  Split from `ModelNoticeTest`, which pins the idle pair path and the
  `:model_missing` repair.
  """
  use Nest.DataCase, async: true

  import ExUnit.CaptureLog
  import Mimic
  import Nest.Agents.AgentTestHelpers
  import Nest.Agents.AgentTurnTestHelpers

  alias Nest.Agents.Agent
  alias Nest.Agents.Agent.Config
  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.AgentStateHelpers
  alias Nest.LLM.ClientConfig
  alias Nest.LLM.MockClient
  alias Nest.LLM.Preflight

  setup :verify_on_exit!

  setup do
    Process.put(:nest_test_agent_pid, self())
    MockClient.start_link()
    MockClient.clear()

    on_exit(fn -> Process.delete(:nest_test_agent_pid) end)

    :ok
  end

  # `start_agent/1` swaps the agent's client to `MockClient`, but a model edit
  # rebuilds the whole `client_config` from `Config.create_client_config/1` —
  # which would put the real HTTP client back. Stub it to the mock so the turns
  # the notice starts cost no HTTP, and allow it where the agent runs the edit.
  defp stub_mock_client_config(pid) do
    stub(Config, :create_client_config, fn model ->
      {:ok, %ClientConfig{client: MockClient, model: Nest.ChatModel.model_name(model)}}
    end)

    Mimic.allow(Config, self(), pid)
  end

  describe "the queue entry" do
    test "a busy edit queues one :runtime entry with the body and no header" do
      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus", provider: "model-studio"}})
      AgentStateHelpers.set_status(pid, :streaming)

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      # allowlist: snapshot — inbox
      state = :sys.get_state(pid, 1_000)

      assert [%{kind: :runtime, from: nil, notice: :model, parts: nil, content: content}] =
               state.live.inbox

      # The body only: the header is applied at render time, exactly as for any
      # other queued entry, so the drained row does not carry it twice.
      assert content =~ ~s(Your model changed. It is now "MiniMax-M2.5".)
      refute content =~ "[From nest runtime"
      refute content =~ "Model change confirmed."

      # The wire shape is unchanged: `serialize/1` does not emit the internal
      # notice marker, so a client sees the same six keys as every other entry.
      assert [serialized] = Inbox.serialize(state.live.inbox)
      refute Map.has_key?(serialized, "notice")
      assert serialized["kind"] == "runtime"
      assert serialized["from"] == nil

      reset_to_idle(pid)
    end

    test "a second edit while the notice is still queued replaces it" do
      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus", provider: "model-studio"}})
      AgentStateHelpers.set_status(pid, :streaming)

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})
      assert_receive {:chat_inbox, %{op: "append", count: 1, messages: [first_entry]}}, 1_000

      assert :ok = Agent.set_model(pid, %{name: "qwen3.5-plus", provider: "model-studio"})

      # The replacement is the delta protocol's ordinary pair: a remove frame
      # for the superseded id, then an append frame for the new entry.
      assert_receive {:chat_inbox, %{op: "remove", count: 0, ids: [first_id]}}, 1_000
      assert first_id == first_entry["id"]

      assert_receive {:chat_inbox, %{op: "append", count: 1, messages: [second_entry]}}, 1_000
      assert second_entry["id"] != first_id

      # allowlist: snapshot — inbox
      state = :sys.get_state(pid, 1_000)

      # One notice, not two, and it carries the latest facts.
      assert [%{kind: :runtime, notice: :model, content: content, id: id}] = state.live.inbox
      assert id == second_entry["id"]
      assert content =~ ~s(Your model changed. It is now "qwen3.5-plus".)
      refute content =~ "MiniMax-M2.5"
      assert content != first_entry["content"]

      reset_to_idle(pid)
    end

    test "a thinking-only edit queues nothing" do
      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus", provider: "model-studio"}})
      AgentStateHelpers.set_status(pid, :streaming)

      assert :ok =
               Agent.edit_agent(pid, %{
                 name: "qwen3.5-plus",
                 provider: "model-studio",
                 thinking_level: "high"
               })

      # allowlist: snapshot — inbox
      state = :sys.get_state(pid, 1_000)
      assert state.live.inbox == []

      reset_to_idle(pid)
    end
  end

  describe "delivery at the turn boundary after a tool batch" do
    test "the notice lands at the boundary, the response answers it, and the wire stays valid" do
      MockClient.set_tool_response(%{
        text: "Running",
        tool_calls: [
          %{id: "call_1", name: "shell-cmd", arguments: %{"command" => "echo hi"}}
        ]
      })

      MockClient.set_response("After the batch")
      MockClient.set_response("Noted.")

      {pid, _name} =
        start_agent(%{
          model: %{name: "qwen3.5-plus"},
          vocation_id: programmer_vocation_id_for_test()
        })

      stub_mock_client_config(pid)

      # Park every request so the test decides when each step runs: the tool
      # batch, the request after it (where the edit lands), and the request the
      # delivered notice rides in on.
      park_llm_requests(pid)

      :ok = Agent.chat(pid, "run a command")

      # Request 1: the tool-call response. Release it so the batch runs.
      {_messages1, worker1} = next_request()
      release_llm(worker1)

      # Request 2 is now parked: the tool batch has returned and the agent is
      # streaming its response to the tool result. The edit lands here, so the
      # notice queues for the next boundary rather than mid-request.
      {_messages2, worker2} = next_request()

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      # allowlist: snapshot — status + inbox
      mid = :sys.get_state(pid, 1_000)
      assert Machine.status_for(mid.live.machine) == :streaming
      assert [%{kind: :runtime, notice: :model}] = mid.live.inbox

      # Request 2's response ends the turn; the boundary drain delivers the
      # notice and the model answers it on request 3.
      release_llm(worker2)

      {messages3, worker3} = next_request()
      release_llm(worker3)
      AgentStateHelpers.wait_idle(pid)

      rows = Agent.get_messages(pid)
      assert :ok = Preflight.validate(rows)

      # The turn ended on an assistant tail, so the notice lands directly after
      # the answer — one user row with the runtime header, no bridge ack — and
      # the model's answer to it follows.
      notice_index =
        Enum.find_index(rows, fn row ->
          text_of(row) =~ "[From nest runtime | mode: " and
            text_of(row) =~ "Your model changed." and
            text_of(row) =~ ~s("MiniMax-M2.5")
        end)

      assert notice_index, "the queued model notice was never delivered"
      assert text_of(Enum.at(rows, notice_index - 1)) =~ "After the batch"
      assert text_of(Enum.at(rows, notice_index + 1)) =~ "Noted."

      # Request 3 carried the notice, so the model saw it before answering.
      assert Enum.any?(messages3, &(text_of(&1) =~ "Your model changed."))
    end
  end

  describe "delivery while a tool batch is executing" do
    test "a runtime notice does not preempt the batch; it lands at the boundary" do
      {pid, name} =
        start_agent(%{
          model: %{name: "qwen3.5-plus"},
          vocation_id: programmer_vocation_id_for_test()
        })

      # The agent sends *itself* a note: a real target, and the tool worker
      # parks inside `agents-send`.
      MockClient.set_tool_response(%{
        text: "Sending",
        tool_calls: [
          %{
            id: "send_1",
            name: "agents-send",
            arguments: %{"name" => name, "message" => "hi"}
          }
        ]
      })

      MockClient.set_response("After the batch")
      MockClient.set_response("Noted.")

      stub_mock_client_config(pid)
      park_llm_requests(pid)
      park_agent_sends(pid)

      :ok = Agent.chat(pid, "send a note")

      {_messages1, worker1} = next_request()
      release_llm(worker1)

      # The tool worker is parked inside `agents-send`: the batch is executing.
      assert_receive {:send_blocked, tool}, 1_000

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      # allowlist: snapshot — status + backgrounded + inbox
      mid = :sys.get_state(pid, 1_000)

      # The notice is a `:runtime` entry, so it must NOT background the batch
      # (issue #161: a notice waits for the boundary) — the batch is still the
      # active worker and the notice is queued.
      assert Machine.status_for(mid.live.machine) == :executing_tools
      assert mid.live.machine.work.backgrounded == %{}
      assert [%{kind: :runtime, notice: :model}] = mid.live.inbox

      # Let the batch finish; the boundary delivers the notice and the model
      # answers it.
      send(tool, :release_send)

      {_messages2, worker2} = next_request()
      release_llm(worker2)

      {messages3, worker3} = next_request()
      release_llm(worker3)
      AgentStateHelpers.wait_idle(pid)

      rows = Agent.get_messages(pid)
      assert :ok = Preflight.validate(rows)
      assert Enum.any?(rows, &(text_of(&1) =~ "Your model changed."))
      assert Enum.any?(messages3, &(text_of(&1) =~ "Your model changed."))

      # The batch ran to completion, not cut short: its note was delivered at the
      # same boundary, alongside the notice.
      assert Enum.any?(rows, &(text_of(&1) =~ "[From agent "))
    end
  end

  describe "an edit while compacting" do
    test "the notice queues and is delivered at the compaction resume" do
      MockClient.set_response("Summary of the conversation.")

      {pid, _name} =
        start_agent(%{
          model: %{name: "qwen3.5-plus"},
          vocation_id: programmer_vocation_id_for_test()
        })

      stub_mock_client_config(pid)

      # Park the compactor's request so the edit lands while the agent is
      # `:compacting`.
      park_next_llm_request(pid)

      :ok = Agent.compact(pid, nil)
      assert_receive {:llm_request, _messages, worker}, 1_000

      # allowlist: snapshot — status
      assert Machine.status_for(:sys.get_state(pid, 1_000).live.machine) == :compacting

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      # allowlist: snapshot — inbox
      state = :sys.get_state(pid, 1_000)
      assert [%{kind: :runtime, notice: :model, content: content}] = state.live.inbox
      assert content =~ ~s("MiniMax-M2.5")

      # Let the compaction commit; the resume drains the queued notice, and the
      # turn it starts is answered.
      MockClient.set_response("Noted.")
      release_llm(worker)
      AgentStateHelpers.wait_idle(pid)

      rows = Agent.get_messages(pid)
      assert :ok = Preflight.validate(rows)
      assert Enum.any?(rows, &(text_of(&1) =~ "Your model changed."))
    end
  end

  describe "a blocked phase" do
    test "an edit while :llm_failed queues the notice and does not unblock the agent" do
      MockClient.set_error("bad request")
      MockClient.set_response("Recovered")

      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus"}})
      stub_mock_client_config(pid)

      log =
        capture_log(fn ->
          :ok = Agent.chat(pid, "Hello")
          assert_receive {:chat_status, %{status: "llm_failed"}}, 1_000
        end)

      # The provider failure is logged (the jam is the phase that follows it).
      assert log =~ "bad request"
      assert log =~ "Machine.Retry.error/3"

      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      # The edit did NOT unblock the agent: it is still jammed, and the notice
      # is queued behind the block.
      assert Agent.get_public_info(pid, 1_000).status == :llm_failed

      # allowlist: snapshot — status + inbox
      state = :sys.get_state(pid, 1_000)
      assert Machine.status_for(state.live.machine) == :llm_failed
      assert [%{kind: :runtime, notice: :model, content: content}] = state.live.inbox
      assert content =~ ~s("MiniMax-M2.5")

      # Unblocking with Dismiss drains the notice, and the model answers it.
      # (The successful Dismiss path logs nothing, so no capture.)
      :ok = Agent.dismiss_llm_error(pid)
      AgentStateHelpers.wait_idle(pid)

      rows = Agent.get_messages(pid)
      assert :ok = Preflight.validate(rows)
      assert Enum.any?(rows, &(text_of(&1) =~ "Your model changed."))
    end

    test "an edit while :context_overflow to a larger window unblocks the agent" do
      # The banner's only remedy is "switch to a model with a larger context
      # window", so that edit must re-attempt the queued work under the new
      # window. `pegasus-per-model-test` has a 32k limit, `qwen3.5-plus` 512k.
      {pid, _name} =
        start_agent(%{model: %{name: "pegasus-per-model-test", provider: "pegasus"}})

      stub_mock_client_config(pid)
      AgentStateHelpers.set_status(pid, :context_overflow)

      # A message queued while the agent was blocked: the edit's `{:unblocked}`
      # settle must drain it (under the new window) rather than leaving it
      # stranded behind the block.
      AgentStateHelpers.replace_state(pid, fn state ->
        put_in(state.live.inbox, [queued_agent_entry("queued while blocked")])
      end)

      MockClient.set_response("Recovered")
      MockClient.set_response("Noted.")

      assert :ok = Agent.set_model(pid, %{name: "qwen3.5-plus", provider: "model-studio"})

      # Unblocked: the `{:unblocked}` settle's drain delivered the queued entry
      # and the notice pair landed; the turn that message started is answered
      # and the agent settles idle.
      AgentStateHelpers.wait_idle(pid)

      # allowlist: snapshot — status + inbox
      state = :sys.get_state(pid, 1_000)
      assert state.live.inbox == []

      rows = Agent.get_messages(pid)
      assert :ok = Preflight.validate(rows)
      assert Enum.any?(rows, &(text_of(&1) =~ "queued while blocked"))
      assert Enum.any?(rows, &(text_of(&1) =~ "Your model changed."))
      assert Enum.any?(rows, &(text_of(&1) =~ ~s("qwen3.5-plus")))
    end

    test "an edit while :context_overflow to a same-or-smaller window stays blocked" do
      # `qwen3.5-plus` is 512k, `pegasus-per-model-test` 32k: smaller, so the
      # edit cannot help and the agent stays blocked, the notice queued.
      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus", provider: "model-studio"}})
      AgentStateHelpers.set_status(pid, :context_overflow)

      assert :ok = Agent.set_model(pid, %{name: "pegasus-per-model-test", provider: "pegasus"})

      assert Agent.get_public_info(pid, 1_000).status == :context_overflow

      # allowlist: snapshot — status + inbox
      state = :sys.get_state(pid, 1_000)
      assert [%{kind: :runtime, notice: :model, content: content}] = state.live.inbox
      assert content =~ ~s("pegasus-per-model-test")

      reset_to_idle(pid)
    end

    test "an edit while :compaction_failed does not unblock the agent" do
      {pid, _name} = start_agent(%{model: %{name: "qwen3.5-plus", provider: "model-studio"}})
      AgentStateHelpers.set_status(pid, :compaction_failed)

      # A larger-window edit is not this phase's exit either: `:compaction_failed`
      # needs `retry_compaction`.
      assert :ok = Agent.set_model(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      assert Agent.get_public_info(pid, 1_000).status == :compaction_failed

      # allowlist: snapshot — status + inbox
      state = :sys.get_state(pid, 1_000)
      assert [%{kind: :runtime, notice: :model}] = state.live.inbox

      reset_to_idle(pid)
    end
  end

  # --- helpers ---

  # Undo a fabricated status and the queue a test filled, so the agent is idle
  # (and empty) for the teardown.
  defp reset_to_idle(pid) do
    AgentStateHelpers.replace_state(pid, fn state ->
      state = put_in(state.live.inbox, [])
      put_in(state.live.machine, Machine.status_to_machine(state.live.machine, :idle))
    end)
  end

  # One queued peer entry, in the shape `Inbox.serialize/1` reads (the drain
  # builds its delivered message from it).
  defp queued_agent_entry(content) do
    %{
      id: Inbox.new_id(),
      from: "peer",
      content: content,
      timestamp: DateTime.utc_now(),
      kind: :agent,
      mode: nil,
      source: false,
      fulfilled_ids: [],
      parts: nil
    }
  end
end
