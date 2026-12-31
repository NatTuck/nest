defmodule Nest.Agents.Agent.ChangeModelTest do
  @moduledoc """
  Tests for `Agent.set_model/2` and the recovery flow that
  transitions an agent from `:model_missing` back to `:idle`
  via `Agents.change_model/2`.

  The atomicity of `Persistence.update_agent_model/4` is
  covered separately in `test/nest/persistence_test.exs`.
  """

  use Nest.DataCase, async: true
  alias Nest.Agents.Agent.Machine

  import Mimic

  alias Ecto.Adapters.SQL.Sandbox
  alias Nest.Agents
  alias Nest.Agents.Agent
  alias Nest.Agents.AgentTestHelpers
  alias Nest.Agents.Supervisor
  alias Nest.LLM.AnthropicClient
  alias Nest.LLM.OpenAIClient
  alias Nest.Messages.Part
  alias Nest.Persistence
  alias Nest.Repo

  setup :verify_on_exit!

  setup do
    vid = AgentTestHelpers.vocation_id_for_test()
    Process.put(:test_vocation_id, vid)

    {:ok, _space_id} = AgentTestHelpers.create_test_space()

    # The DataCase's automatic sandbox rollback covers
    # the agent rows. A `for id <- ...; delete_agent(id)`
    # here would deadlock on `DBConnection.OwnershipError`
    # because `on_exit` runs in `ExUnit.OnExitHandler`'s
    # runner process — no sandbox ownership. See
    # `agent_file_policy_test.exs` for the canonical
    # version of this comment.
    :ok
  end

  defp vid, do: Process.get(:test_vocation_id)

  # The text of a delivered user row. The notice pair is one text part, which is
  # what the header and the body are joined into.
  defp user_text({:user, %{parts: [%Part.Text{text: text}]}}), do: text

  # Spawn an agent via the supervisor path. We can't use
  # `AgentTestHelpers.start_agent/1` here because it swaps
  # the agent's HTTP client to `MockClient` (line 66 in
  # `agent_test_helpers.ex`), and several tests in this file
  # assert on `client_config.client` directly — `AnthropicClient`
  # for the post-`change_model` paths. Test-side setup would have
  # to either restore the swapped client per-test or skip
  # `start_agent/1` entirely; the latter is cleaner.
  #
  # `AgentTestHelpers.ensure_cleanup/1` provides the missing
  # `on_exit` cleanup that direct `Supervisor.fetch_or_start_agent/1`
  # callers lacked before this round.
  defp persist_and_start!(attrs) do
    name = Map.fetch!(attrs, :name)
    space_id = AgentTestHelpers.current_space_id()
    attrs_with_vid = attrs |> Map.put(:vocation_id, vid()) |> Map.put(:space_id, space_id)

    {:ok, _row} = Persistence.insert_agent(attrs_with_vid)
    {:ok, ^name} = Supervisor.fetch_or_start_agent(space_id, attrs_with_vid)
    {:ok, pid} = Supervisor.get_agent(space_id, name)

    # Runtime DB writes from the agent pid (`set_model/2`
    # calls `Persistence.update_agent_model/4`) need
    # explicit sandbox access — the supervisor-spawned
    # child doesn't inherit the test pid's `$callers`.
    Sandbox.allow(Repo, self(), pid)
    AgentTestHelpers.ensure_cleanup(name)

    {pid, name}
  end

  describe "Agent.set_model/2 happy path" do
    test "swaps the client and broadcasts chat:status with the new model" do
      {pid, name} =
        persist_and_start!(%{
          name: "switch-agent",
          model: %{name: "qwen3.5-plus", provider: "model-studio"},
          vocation_id: vid()
        })

      assert Agent.get_client_config(pid, 1_000).client == OpenAIClient

      Phoenix.PubSub.subscribe(
        Nest.PubSub,
        "agent:#{AgentTestHelpers.current_space_id()}:#{name}"
      )

      :ok =
        Agent.set_model(pid, %{
          name: "claude-3-opus-20240229",
          provider: "anthropic-provider"
        })

      assert Agent.get_client_config(pid, 1_000).client == AnthropicClient

      assert_receive {:chat_status, payload}, 1_000
      assert payload.status == "idle"

      assert payload.model == %{
               "name" => "claude-3-opus-20240229",
               "provider" => "anthropic-provider"
             }
    end

    test "preserves the MapSet invariant on crossed_thresholds" do
      # Regression for the `FunctionClauseError` reported on
      # `MapSet.member?(%{}, :p50)`: applying a new model
      # clears `chat_state.crossed_thresholds` so reminders
      # re-fire under the new model's context window, but the
      # reset must be a `MapSet.new()` — not a plain map — so
      # `ContextReminder.highest_unannounced/3` can call
      # `MapSet.member?/2` on the next chat turn.
      {pid, _name} =
        persist_and_start!(%{
          name: "threshold-invariant-agent",
          model: %{name: "qwen3.5-plus", provider: "model-studio"},
          vocation_id: vid()
        })

      # Seed the set with `:p25` so the path through
      # `apply_new_model/3` actually rewrites a non-empty
      # value — the bug was a plain `%{}` landing where a
      # `MapSet` was expected.
      :sys.replace_state(
        pid,
        fn state ->
          %{
            state
            | live: %{
                state.live
                | crossed_thresholds: MapSet.put(MapSet.new(), :p25)
              }
          }
        end,
        1_000
      )

      :ok =
        Agent.set_model(pid, %{
          name: "claude-3-opus-20240229",
          provider: "anthropic-provider"
        })

      crossed = Agent.get_crossed_thresholds(pid, 1_000)

      assert is_struct(crossed, MapSet),
             "crossed_thresholds must be a MapSet (got #{inspect(crossed)})"

      # Empty after the model change, so reminders re-fire
      # under the new context window.
      assert MapSet.size(crossed) == 0
    end
  end

  describe "Agent.set_model/2 while busy (issue #254)" do
    test "accepts the edit while the agent is :streaming and queues the notice" do
      {pid, _name} =
        persist_and_start!(%{
          name: "busy-agent",
          model: %{name: "qwen3.5-plus", provider: "model-studio"},
          vocation_id: vid()
        })

      # Force the agent into :streaming without an actual LLM call.
      :sys.replace_state(
        pid,
        fn state ->
          %{
            state
            | live: %{
                state.live
                | machine: Machine.status_to_machine(state.live.machine, :streaming)
              }
          }
        end,
        1_000
      )

      result =
        Agent.set_model(pid, %{
          name: "claude-3-opus-20240229",
          provider: "anthropic-provider"
        })

      # The edit lands at once (issue #254): the state mutation applies even
      # while a turn is streaming, and the notice queues for the next boundary.
      assert result == :ok

      # allowlist: snapshot — client config + model + status + inbox
      state_after = :sys.get_state(pid, 1_000)
      assert state_after.client_config.model == "claude-3-opus-20240229"

      assert state_after.model == %{
               name: "claude-3-opus-20240229",
               provider: "anthropic-provider"
             }

      assert Machine.status_for(state_after.live.machine) == :streaming

      # The notice is one queued `:runtime` entry carrying the new facts — not
      # lost, and not delivered into a turn that is mid-stream.
      assert [%{kind: :runtime, from: nil, content: content}] = state_after.live.inbox
      assert content =~ ~s(Your model changed. It is now "claude-3-opus-20240229".)
      refute content =~ "[From nest runtime"

      # The `:streaming` status was fabricated for this check (there is no
      # real turn). Restore idle so the teardown's zero-in-flight-agents
      # assertion holds; the fabricated queue is dropped with it.
      :sys.replace_state(
        pid,
        fn state ->
          %{
            state
            | live: %{
                state.live
                | inbox: [],
                  machine: Machine.status_to_machine(state.live.machine, :idle)
              }
          }
        end,
        1_000
      )
    end
  end

  describe "recovery from :model_missing" do
    test "transitioning to :idle updates status and persists the model" do
      # Force a :model_missing start by stubbing the client-config
      # resolution for one name. Other names go through the real
      # `Config.create_client_config/1` since the helper is a
      # passthrough except for the stubbed name.
      #
      # The model-probe failure fires a `Logger.error` from
      # `Agent.init/1` — capture it and assert it's the
      # expected error path, not noise. Use a unique agent name
      # so the asserted substring is specific to this test's
      # agent (concurrent async tests' `:model_missing` agents
      # also log the same phrase, which would make a generic
      # substring match hit-or-miss under parallel load).
      agent_name = "ghost-agent-#{System.unique_integer([:positive])}"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Nest.Agents.Agent.Config
          |> stub(:create_client_config, fn model ->
            # `build_attrs_for_start/1` round-trips the JSONB
            # `model` column as string keys (Ecto's :map
            # deserialization). The stub sees the agent's
            # in-memory shape, which the supervisor reads back
            # from DB. Handle both shapes here so this test
            # doesn't depend on a specific keying.
            name = model[:name] || model["name"]

            if name == "ghost-model" do
              {:error, %Nest.ChatModel.ModelNotFoundError{message: "ghost"}}
            else
              real_fn = Function.capture(Nest.Agents.Agent.Config, :create_client_config, 1)
              real_fn.(model)
            end
          end)

          {pid, ^agent_name} =
            persist_and_start!(%{
              name: agent_name,
              model: %{name: "ghost-model"},
              vocation_id: vid()
            })

          # allowlist: snapshot — status
          state = :sys.get_state(pid, 1_000)
          assert Machine.status_for(state.live.machine) == :model_missing

          # Repair through Agents.change_model/2.
          :ok =
            Agents.change_model(AgentTestHelpers.current_space_id(), agent_name, %{
              name: "claude-3-opus-20240229",
              provider: "anthropic-provider"
            })

          # allowlist: snapshot — client config + status
          state = :sys.get_state(pid, 1_000)
          assert Machine.status_for(state.live.machine) == :idle
          assert state.client_config.client == AnthropicClient

          # The persisted row reflects the new model. Ecto's
          # `:map` column normalizes to string keys on read.
          {:ok, row} = Persistence.fetch_agent(AgentTestHelpers.current_space_id(), agent_name)

          assert row.model == %{
                   "name" => "claude-3-opus-20240229",
                   "provider" => "anthropic-provider"
                 }

          # The recovery is announced too: the agent was blocked at start, so the
          # prompt it holds describes the model that did not resolve, and the
          # notice is the only place that can correct it. It lands *after* the
          # `{:unblocked}` settle — which is what leaves the machine `:idle` with
          # room to take it — so it is the last pair in the transcript.
          [notice_row, _ack] = Agent.get_messages(pid) |> Enum.take(-2)
          notice = user_text(notice_row)

          assert notice =~ ~s(Your model changed. It is now "claude-3-opus-20240229".)
        end)

      assert log =~ "Agent #{agent_name} could not resolve model"
    end
  end

  describe "Agents.list_broken_agents/0 (persistence-enabled)" do
    test "includes an unresolvable agent that exists in the DB but not the Registry" do
      # Simulate the original "vanishing" bug: persist a row
      # with an unresolvable model directly (without starting
      # the agent, which avoids populating the Registry).
      # The DB row is sitting on disk, the lobby should
      # surface it, and the user can repair via change_model.
      attrs = %{
        space_id: AgentTestHelpers.current_space_id(),
        name: "ghost-row-only",
        model: %{name: "ghost-model-from-disk"},
        vocation_id: vid()
      }

      {:ok, _} = Persistence.insert_agent(attrs)

      broken = Agents.list_broken_agents(AgentTestHelpers.current_space_id())

      assert Enum.any?(broken, fn entry ->
               entry.name == attrs.name and entry.status == :model_missing
             end)
    end

    test "drops an unresolvable agent that is alive in the Registry" do
      # When the agent is alive in the Registry (status may
      # be :model_missing or may have been recovered), the
      # lobby's broken list does NOT surface it — the user
      # already has the in-process handle, so a duplicate row
      # in `init.broken_agents` would be confusing.
      #
      # The model-probe failure fires a `Logger.error` from
      # `Agent.init/1` — capture it and assert it's the
      # expected error path, not noise. Use a unique agent name
      # so the asserted substring is specific to this test's
      # agent (concurrent async tests' `:model_missing` agents
      # also log the same phrase, which would make a generic
      # substring match hit-or-miss under parallel load).
      agent_name = "ghost-agent-#{System.unique_integer([:positive])}"

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Nest.Agents.Agent.Config
          |> stub(:create_client_config, fn model ->
            # `build_attrs_for_start/1` round-trips the JSONB
            # `model` column as string keys (Ecto's :map
            # deserialization). The stub sees the agent's
            # in-memory shape, which the supervisor reads back
            # from DB. Handle both shapes here so this test
            # doesn't depend on a specific keying.
            name = model[:name] || model["name"]

            if name == "ghost-model" do
              {:error, %Nest.ChatModel.ModelNotFoundError{message: "ghost"}}
            else
              real_fn = Function.capture(Nest.Agents.Agent.Config, :create_client_config, 1)
              real_fn.(model)
            end
          end)

          {_pid, ^agent_name} =
            persist_and_start!(%{
              name: agent_name,
              model: %{name: "ghost-model"},
              vocation_id: vid()
            })

          # Even though the agent's status is :model_missing,
          # it's alive in the Registry — `list_broken_agents/0`
          # skips it.
          broken = Agents.list_broken_agents(AgentTestHelpers.current_space_id())
          refute Enum.any?(broken, fn entry -> entry.name == agent_name end)
        end)

      assert log =~ "Agent #{agent_name} could not resolve model"
    end
  end
end
