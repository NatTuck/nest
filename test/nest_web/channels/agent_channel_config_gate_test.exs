defmodule NestWeb.AgentChannelConfigGateTest do
  @moduledoc """
  The agent channel's reply when the supervisor refuses to start the agent,
  split from `NestWeb.AgentChannelTest` to keep that file under the credo cap.

  `Supervisor.get_agent/2` answers `{:error, {:config_file_not_regular, path, type}}`
  for a workspace `Nest.ConfigFile.error/1` refuses, so every `handle_in/3` that
  reaches for the agent can be handed a reason carrying a detail term.
  `NestWeb.ErrorPayload` is what makes that a reply instead of a
  `Protocol.UndefinedError` inside the channel — which killed the socket and left
  the client with nothing at all.

  The refusals are **stubbed** rather than produced by a real bad workspace: to
  get one for real the agent has to be stopped first, so the supervisor re-reads
  its row from the DB, and the supervisor is an application process — it can only
  see this test's uncommitted rows in shared sandbox mode, which serialises the
  whole suite. What is under test here is the channel's reply path, and the real
  end-to-end refusal is pinned in `Nest.Tools.ShellCmdTest`,
  `Nest.Agents.Agent.InitPrepareTest` and the lobby channel's `edit_agent` and
  `change_model` tests.
  """
  use NestWeb.ChannelCase, async: true
  use NestWeb.AgentChannelTestHelpers

  import ExUnit.CaptureLog
  import Mimic

  alias Nest.Agents

  setup :verify_on_exit!

  describe "a config file Nest cannot protect" do
    # One push per **reply shape**, not per event: `chat:command` stands for
    # every event that answers through `Replies.reply_control/2` —
    # `chat:retry-compaction`, `chat:stop` and `chat:loop-detected-ok` are the
    # other three, and the shared clause they reach is the one under test.
    test "every reply shape answers, rather than killing the socket", %{
      socket: socket
    } do
      path = "/home/nat/proj/AGENTS.md"
      refused = {:error, {:config_file_not_regular, path, :symlink}}

      stub(Agents, :get_info, fn _space, _name -> refused end)
      stub(Agents, :get_agent_sync, fn _space, _name -> refused end)
      stub(Agents, :get_api_logs, fn _space, _name, _index -> refused end)
      stub(Agents, :change_model, fn _space, _name, _model -> refused end)
      stub(Agents, :reload_agent, fn _space, _name -> refused end)
      stub(Agents, :compact, fn _space, _name, _focus -> refused end)

      # The channel is a process of its own: a stub set here is invisible to it
      # until it is allowed.
      Mimic.allow(Agents, self(), socket.channel_pid)

      # `change_model` logs the refusal before answering it.
      log =
        capture_log(fn ->
          for {event, payload} <- [
                {"chat:status", %{}},
                {"chat:inbox", %{}},
                {"chat:sync", %{"lastIndex" => -1}},
                {"chat:api-logs", %{"index" => 0}},
                {"chat:message", %{"content" => "hi"}},
                {"chat:command", %{"text" => "/compact"}},
                {"reload_agent", %{}},
                {"change_model",
                 %{"model" => %{"name" => "qwen3.5-plus", "provider" => "model-studio"}}}
              ] do
            ref = push(socket, event, payload)

            # The reply itself, not the payload's shape: `path` and `type` are
            # pinned in `NestWeb.ErrorPayloadTest`, and once through a channel by
            # the join test below. What each handler owes here is an answer
            # instead of a raise.
            #
            # 500 ms rather than the 100 ms default, and the reason is measured.
            # Seven of these eight handlers are stub → map → reply and answer in
            # 15–255 µs even in a full suite at load 9. The eighth,
            # `change_model`, measured 3454 µs, because it calls
            # `Logger.warning/1` **before** it replies
            # (`NestWeb.AgentChannel.handle_in/3`). Logging under `capture_log`
            # is not cheap: `ExUnit.CaptureServer` installs a handler whose
            # `log/2` runs in the caller and fans the event out to every active
            # capture in the VM — a full `:ets.tab2list/1`, a format, and a
            # `StringIO` round-trip each — and it removes the buffered console
            # handler while it does, so the reply waits on that fan-out. A bare
            # `Logger.warning/1` measured 3.3 ms on its own here. That is what
            # turned 100 ms into a timeout in a loaded suite, and it cannot be
            # stubbed away: the log is one of the things this test asserts. 500
            # rather than 250 because 500 is `SMELLS.md`'s ceiling and roughly
            # 140× the measured worst case — a justified bound, not a fast path:
            # the handlers answer in microseconds, but the one that logs answers
            # at the logger's speed.
            assert_reply ref, :error, %{"reason" => "config_file_not_regular"}, 500
          end
        end)

      assert log =~ "change_model failed on agent"
    end

    test "chat:message spells :not_found as agent_not_found", %{socket: socket} do
      # The one rename with no test of its own: `chat_message_reason/1` answers
      # `:not_found` as `agent_not_found` on this channel, and the catch-all arm
      # it falls through to for every other reason is covered above. The other
      # rename, `:archived`, is pinned in `NestWeb.AgentChannelArchivedTest`.
      Mimic.allow(Agents, self(), socket.channel_pid)

      stub(Agents, :get_info, fn _space, _name -> {:error, :not_found} end)
      ref = push(socket, "chat:message", %{"content" => "hi"})
      assert_reply ref, :error, %{"reason" => "agent_not_found"}
    end

    test "the join names the file, rather than answering agent_unavailable" do
      # Opening a chat for an agent that is not running in a bad workspace is the
      # most common way a user meets this refusal. Without the clause in
      # `join_refusal/2` it lands in the catch-all as `agent_unavailable`, which
      # names no file — and the existing catch-all test still passes, because it
      # stubs a different error.
      path = "/home/nat/proj/.nest"

      stub(Agents, :get_agent, fn _space_id, _name ->
        {:error, {:config_file_not_regular, path, :symlink}}
      end)

      {:ok, connected} = connect(NestWeb.UserSocket, %{"token" => Process.get(:agent_test_token)})

      assert {:error,
              %{
                "reason" => "config_file_not_regular",
                "path" => ^path,
                "type" => "symlink"
              }} = subscribe_and_join(connected, NestWeb.AgentChannel, "agent:1:any-missing")
    end
  end
end
