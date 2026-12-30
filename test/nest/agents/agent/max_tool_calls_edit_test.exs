defmodule Nest.Agents.Agent.MaxToolCallsEditTest do
  @moduledoc """
  Per-agent `max_tool_calls` (#252): the edit path (`Agent.edit_agent/3` with
  `max_tool_calls:`), the precedence chain (agent override -> space default ->
  configured `max-tool-iterations`), the state-update notice pair appended on a
  live edit, and the prefix-cache rule (the system message is not rebuilt).

  The system prompt states the effective cap once, at start. An edit therefore
  does not rebuild it; the new cap is announced in a runtime user/assistant pair
  instead, the same shape a model change uses (`Nest.Agents.Agent.ModelHandler`).
  """

  use Nest.DataCase, async: true

  import Mimic
  import Nest.Agents.AgentTestHelpers
  import Nest.TestSupport.MachineTestHelpers

  alias Nest.Agents.Agent
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Phase
  alias Nest.Agents.Agent.Turn
  alias Nest.LLM.MockClient
  alias Nest.Messages.Message
  alias Nest.Messages.Part
  alias Nest.Persistence

  setup :verify_on_exit!

  setup do
    Process.put(:nest_test_agent_pid, self())
    MockClient.start_link()
    MockClient.clear()

    on_exit(fn -> Process.delete(:nest_test_agent_pid) end)

    :ok
  end

  defp model do
    %{name: "qwen3.5-plus", provider: "model-studio"}
  end

  defp row_text({_role, %{parts: parts}}) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %Part.Text{text: text} -> text
      _ -> ""
    end)
  end

  defp row_text(_), do: ""

  describe "start-time resolution" do
    test "an agent with no override and a space with no default uses the configured cap" do
      # test/data/config.toml sets max-tool-iterations = 5.
      {pid, _name} = start_agent(%{model: model()})

      info = Agent.get_public_info(pid)
      assert info.max_tool_calls == nil
      assert info.max_tool_calls_effective == 5

      # The prompt states the same number the turn will enforce.
      assert get_system_prompt(pid) =~ "maximum of 5 consecutive tool call rounds"
    end

    test "the space default applies when the agent names no override" do
      {pid, _name} = start_agent(%{model: model(), default_max_tool_calls: 12})

      info = Agent.get_public_info(pid)
      assert info.max_tool_calls == nil
      assert info.max_tool_calls_effective == 12
      assert get_system_prompt(pid) =~ "maximum of 12 consecutive tool call rounds"
    end

    test "the agent override wins over the space default" do
      {pid, _name} =
        start_agent(%{model: model(), default_max_tool_calls: 12, max_tool_calls: 3})

      info = Agent.get_public_info(pid)
      assert info.max_tool_calls == 3
      assert info.max_tool_calls_effective == 3
      assert get_system_prompt(pid) =~ "maximum of 3 consecutive tool call rounds"
    end
  end

  describe "Agent.edit_agent/3 with max_tool_calls" do
    test "sets the override, persists it, and appends one notice pair without rebuilding the prompt" do
      {pid, name} = start_agent(%{model: model()})
      prompt_before = get_system_prompt(pid)
      before = Agent.get_messages(pid)

      :ok = Agent.edit_agent(pid, model(), max_tool_calls: 7)

      # The row and the live state both moved.
      {:ok, row} = Persistence.fetch_agent(current_space_id(), name)
      assert row.max_tool_calls == 7

      info = Agent.get_public_info(pid)
      assert info.max_tool_calls == 7
      assert info.max_tool_calls_effective == 7

      # Prefix cache: the system message is byte-for-byte the one it started
      # with — the cap is announced, not re-rendered.
      assert get_system_prompt(pid) == prompt_before

      # Exactly one user/assistant pair was appended, stating the new budget.
      messages = Agent.get_messages(pid)
      assert length(messages) == length(before) + 2

      [notice_row, ack_row] = Enum.take(messages, -2)
      notice = row_text(notice_row)

      assert String.starts_with?(notice, "[From nest runtime | mode: ")
      assert notice =~ "tool-call budget changed"
      assert notice =~ "maximum of 7 consecutive tool call rounds per turn"
      # A cap-only edit says nothing about the model.
      refute notice =~ "Your model changed."

      assert {:assistant,
              %{parts: [%Part.Text{text: "Tool call budget updated."}], metadata: ack_meta}} =
               ack_row

      # The ack is the runtime's words, not a model response: it carries the
      # synthetic marker so the UI does not report a missing API response log.
      assert Message.synthetic?(ack_meta)
    end

    test "clearing the override falls back to the space default" do
      {pid, name} =
        start_agent(%{model: model(), default_max_tool_calls: 12, max_tool_calls: 3})

      :ok = Agent.edit_agent(pid, model(), max_tool_calls: nil)

      {:ok, row} = Persistence.fetch_agent(current_space_id(), name)
      assert row.max_tool_calls == nil

      info = Agent.get_public_info(pid)
      assert info.max_tool_calls == nil
      assert info.max_tool_calls_effective == 12
    end

    test "a model edit and a cap edit in one call append ONE combined pair" do
      {pid, _name} = start_agent(%{model: model()})

      :ok =
        Agent.edit_agent(
          pid,
          %{name: "MiniMax-M2.5", provider: "model-studio"},
          max_tool_calls: 9
        )

      messages = Agent.get_messages(pid)
      [notice_row, ack_row] = Enum.take(messages, -2)
      notice = row_text(notice_row)

      assert notice =~ "Your model changed."
      assert notice =~ "tool-call budget changed"
      assert notice =~ "maximum of 9 consecutive tool call rounds per turn"

      assert {:assistant, %{parts: [%Part.Text{text: "Settings updated."}]}} = ack_row
    end

    test "a cap edit that does not change the effective value appends nothing" do
      # The agent inherits the configured 5 and sets the same 5 explicitly: the
      # row changes (an override is now stored), but the effective cap does not,
      # so the agent already has the right budget and owes no notice.
      {pid, _name} = start_agent(%{model: model()})
      before = Agent.get_messages(pid)

      :ok = Agent.edit_agent(pid, model(), max_tool_calls: 5)

      assert Agent.get_public_info(pid).max_tool_calls == 5
      assert length(Agent.get_messages(pid)) == length(before)
    end

    test "a non-positive max_tool_calls is refused and changes nothing" do
      {pid, name} = start_agent(%{model: model()})

      assert {:error, {:invalid_max_tool_calls, 0}} =
               Agent.edit_agent(pid, model(), max_tool_calls: 0)

      {:ok, row} = Persistence.fetch_agent(current_space_id(), name)
      assert row.max_tool_calls == nil
      assert Agent.get_public_info(pid).max_tool_calls_effective == 5
    end

    test "an edit without the max_tool_calls option leaves the override alone" do
      {pid, name} = start_agent(%{model: model(), max_tool_calls: 7})

      :ok = Agent.edit_agent(pid, %{name: "MiniMax-M2.5", provider: "model-studio"})

      {:ok, row} = Persistence.fetch_agent(current_space_id(), name)
      assert row.max_tool_calls == 7
      assert Agent.get_public_info(pid).max_tool_calls_effective == 7
    end
  end

  describe "the budget reminder with a small cap" do
    test "a cap of 1 does not inject a 'Last tool call round' pair before the first request" do
      # Regression: the reminder was computed on the turn's first dispatch too,
      # so a cap of 1 announced "Last tool call round" before the model had
      # called anything — and a model reading the `Tool limit?` attention row
      # could echo it instead of answering. With the gate the turn runs its one
      # tool round and the forced-final request, with no reminder pair at all.
      {pid, _name} = start_agent(%{model: model(), max_tool_calls: 1})

      MockClient.set_tool_response(%{
        text: "checking",
        tool_calls: [%{id: "call_1", name: "context-check", arguments: %{}}]
      })

      MockClient.set_response("All done")

      :ok = Agent.chat(pid, "Do the thing")
      assert_receive {:chat_status, %{status: "idle"}}, 500

      messages = Agent.get_messages(pid)

      # The prompt states the cap, so the check is on runtime notice rows only:
      # no `[From nest runtime …]` user row about the budget may have landed.
      refute Enum.any?(messages, fn
               {:user, %{parts: parts}} when is_list(parts) ->
                 Enum.any?(parts, fn
                   %Part.Text{text: text} ->
                     text =~ "[From nest runtime" and text =~ "tool call round"

                   _ ->
                     false
                 end)

               _ ->
                 false
             end)

      # The final answer still landed.
      assert Enum.any?(messages, fn
               {:assistant, %{parts: parts}} when is_list(parts) ->
                 Enum.any?(parts, fn
                   %Part.Text{text: text} -> text == "All done"
                   _ -> false
                 end)

               _ ->
                 false
             end)
    end
  end

  describe "turn entry cap" do
    test "a compaction resume on a held message re-seeds the turn cap from the ctx" do
      # `resume_with_pending/1`'s held-message arm enters a fresh chat turn; the
      # compactor's own turn ran on the configured cap (`enter_compaction/4`), so
      # without `init_turn/2` there the resumed turn would inherit that number
      # instead of the agent's effective cap (#252).
      ctx = %{ctx() | max_tool_calls: 7}
      held = {:user_message, user()}

      m = %{
        state_at(:committing, ctx: ctx, entry: {:compaction, nil, nil})
        | pending_user_message: held
      }

      {:ok, _actions, next} = Machine.Compaction.resume(m)

      assert next.kind == :chat and next.phase == :generating
      assert next.work.max_iterations == 7
      assert next.pending_user_message == nil
    end

    test "the turn entry resolves the agent's effective cap, not the configured value" do
      # `Phase.entry_max_iterations/2` is what seeds a turn's `work.max_iterations`
      # from the ctx; a per-agent cap must reach it.
      ctx = %{max_tool_calls: 7}
      assert Phase.entry_max_iterations(nil, ctx) == 7

      assert Phase.entry_max_iterations(nil, %{max_tool_calls: nil}) ==
               5

      # A carried continuation's recorded max still wins (it is the turn that
      # was already running under that cap).
      assert Phase.entry_max_iterations({:tool_call, nil, 2, 9}, ctx) ==
               9
    end

    test "the turn context carries the agent's effective cap" do
      {pid, _name} = start_agent(%{model: model(), max_tool_calls: 7})

      # `Turn.build_ctx/1` reads the live state; `prepare/1` seeds the machine's
      # `work.max_iterations` from it on the next settle. The turn's first entry
      # resolves the cap through `Phase.entry_max_iterations/2`.
      # allowlist: `Turn.build_ctx/1` is a pure function over the Agent struct and
      # there is no client accessor returning that struct; the state read is the
      # only way to hand it a live agent's state.
      state = :sys.get_state(pid)
      ctx = Turn.build_ctx(state)
      assert ctx.max_tool_calls == 7

      # `Turn.prepare/1` is private; drive a settle and inspect the machine's
      # work, which is what the next request's iteration cap uses. MockClient's
      # queued text answer ends the turn without any HTTP.
      MockClient.set_response("Done")
      :ok = Agent.chat(pid, "hello")
      assert_receive {:chat_status, %{status: "idle"}}, 500
      assert %Machine.Work{max_iterations: 7} = Agent.get_work(pid)
    end
  end
end
