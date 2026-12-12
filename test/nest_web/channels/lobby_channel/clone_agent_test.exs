defmodule NestWeb.LobbyChannel.CloneAgentTest do
  @moduledoc """
  The lobby's `clone_agent` action (#238): copy an agent as it was at one of its
  messages.

  What is pinned here is the channel half — the reply carries the new name, the
  `agent:created` frame another session applies, the clone really starts from the
  message it was asked about, and the refusals: a shared caller, a caller who
  owns neither the agent nor the space, an index the sequence does not reach, an
  agent that is gone, a payload the client got wrong, and a refusal the server
  cannot word.

  The fork itself — the boundary, the marker count, the live rows, and that they
  are the same before and after the parent compacts — is
  `Nest.Agents.AgentCloneAtIndexTest`'s, and is not restated here.
  """

  use NestWeb.ChannelCase, async: true

  import ExUnit.CaptureLog
  import Mimic
  import NestWeb.LobbyChannelTestHelpers

  alias Nest.Accounts
  alias Nest.Accounts.Invite, as: InviteSchema
  alias Nest.Accounts.User, as: UserSchema
  alias Nest.Agents.AgentTestHelpers
  alias Nest.Agents.PersistedAgent
  alias Nest.Persistence
  alias Nest.Repo

  setup :verify_on_exit!

  setup do
    Repo.delete_all(InviteSchema)
    Repo.delete_all(UserSchema)

    {:ok, user, _role} =
      Accounts.create_user(%{username: "lobby-clone", password: "password123"}, "first-user")

    # A second account, for the two refusals: an agent that is not this user's is
    # `forbidden` unless it is shared, and then it is `shared_read_only`.
    {:ok, other, _role} =
      Accounts.create_user(
        %{username: "lobby-clone-other", password: "password123"},
        "invite-token"
      )

    # A running parent, because the clone is derived from its live sequence: the
    # fork point is checked against what the agent is holding, not against a row
    # count a caller could race.
    {_pid, name} = AgentTestHelpers.start_agent(%{created_by_user_id: user.id})

    {:ok,
     socket: join_as(user),
     user: user,
     other: other,
     space_id: AgentTestHelpers.current_space_id(),
     name: name}
  end

  describe "handle_in(clone_agent)" do
    test "an owner's clone replies with the new name and starts from the fork point", %{
      socket: socket,
      space_id: space_id,
      name: name
    } do
      # Index 0 is the parent's system row: the shortest legitimate fork, and the
      # one this agent has — it has been created but never prompted.
      assert_reply push(socket, "clone_agent", payload(space_id, name, 0)),
                   :ok,
                   %{"name" => clone},
                   500

      assert is_binary(clone)
      assert clone != name
      AgentTestHelpers.ensure_cleanup(clone)

      # The frame the sidebar tree is built from, on the space topic.
      assert_push "agent:created", %{"name" => ^clone, "space_id" => ^space_id}, 500

      # The clone shares the row it forked from and owns nothing of its own: no
      # system row, and no synthetic origin story.
      assert indices(space_id, clone) == [0]
      assert Persistence.load_messages(space_id, clone) == []

      # It is a child of the parent in the tree, so archiving the parent takes it
      # too, and its counters start where its own rows will.
      {:ok, row} = Persistence.fetch_agent(space_id, clone)
      assert row.parent_id == parent_row_id(space_id, name)
      assert row.depth == 1
      assert row.fork_message_index == 1
      assert row.next_message_index == 1
    end

    test "a shared caller is refused", %{
      user: user,
      other: other
    } do
      {_pid, shared} =
        AgentTestHelpers.start_agent(%{created_by_user_id: user.id, shared: true})

      space_id = AgentTestHelpers.current_space_id()

      assert_reply push(join_as(other), "clone_agent", payload(space_id, shared, 0)),
                   :error,
                   %{"reason" => "shared_read_only"},
                   500

      # Nothing was made: a shared agent is readable, and a clone would be a
      # private copy of it.
      assert [%{name: ^shared}] = Nest.Agents.list_agents_info_for_space(space_id)
    end

    test "a caller who neither owns the agent nor sees it shared is refused", %{
      other: other,
      space_id: space_id,
      name: name
    } do
      assert_reply push(join_as(other), "clone_agent", payload(space_id, name, 0)),
                   :error,
                   %{"reason" => "forbidden"},
                   500

      assert [%{name: ^name}] = Nest.Agents.list_agents_info_for_space(space_id)
    end

    test "an index the parent's sequence does not reach is index_not_found", %{
      socket: socket,
      space_id: space_id,
      name: name
    } do
      # The agent has one row (index 0), so 1 is the first index it does not
      # have. A stale page can ask for one; nothing is created for it.
      for index <- [1, 99] do
        assert_reply push(socket, "clone_agent", payload(space_id, name, index)),
                     :error,
                     %{"reason" => "index_not_found"},
                     500
      end

      assert [%{name: ^name}] = Nest.Agents.list_agents_info_for_space(space_id)
    end

    test "an agent that does not exist is not_found", %{socket: socket, space_id: space_id} do
      assert_reply push(socket, "clone_agent", payload(space_id, "no-such", 0)),
                   :error,
                   %{"reason" => "not_found"},
                   500
    end

    test "a refusal it can word says so, and one it cannot names its tag", %{
      socket: socket,
      space_id: space_id,
      name: name
    } do
      # Two of the reasons a clone can be refused are things a person can act on
      # or at least understand: the depth cap (the agent itself is fine — the
      # clone would be one level deeper) and a `"none"` space's name collision
      # (the name is generated, so retrying picks another). The rest are one code
      # on the wire with the tag in the sentence, and the whole reason in the log
      # line for either half of the report to use.
      cases = [
        {:max_depth_reached, ~r/deepest level this tree allows \(\d+\)/},
        {{:scratch_name_in_use, "other-space"},
         ~r/already used by a live agent in space "other-space"/},
        {{:scratch_path_taken, "/tmp/taken-by-something-else"},
         ~r{/tmp/taken-by-something-else}},
        {:stopping, ~r/\(stopping\)/}
      ]

      for {reason, expected} <- cases do
        Mimic.stub(Nest.Agents, :clone_agent, fn _space, _name, _index ->
          {:error, reason}
        end)

        Mimic.allow(Nest.Agents, self(), socket.channel_pid)

        log =
          capture_log(fn ->
            assert_reply push(socket, "clone_agent", payload(space_id, name, 0)),
                         :error,
                         %{"reason" => "clone_failed", "message" => message},
                         500

            assert message =~ expected
          end)

        assert log =~ "clone_agent refused: #{inspect(reason)}"
      end
    end

    test "a malformed payload is refused", %{socket: socket, space_id: space_id} do
      for payload <- [
            %{"space_id" => "not-an-integer", "name" => "root", "index" => 0},
            %{"space_id" => space_id, "name" => 42, "index" => 0},
            %{"space_id" => space_id, "name" => "root", "index" => "0"},
            %{"space_id" => space_id, "name" => "root"}
          ] do
        assert_reply push(socket, "clone_agent", payload),
                     :error,
                     %{"reason" => "invalid_payload"},
                     500
      end

      # Not a map at all: the channel's own catch-all answers, which is why the
      # event has one beside the handler that takes a map.
      assert_reply push(socket, "clone_agent", []),
                   :error,
                   %{"reason" => "invalid_payload"},
                   500
    end
  end

  defp payload(space_id, name, index) do
    %{"space_id" => space_id, "name" => name, "index" => index}
  end

  defp indices(space_id, name) do
    space_id
    |> Persistence.load_full_messages(name)
    |> Enum.map(fn {_role, %{index: index}} -> index end)
  end

  defp parent_row_id(space_id, name) do
    {:ok, %PersistedAgent{id: id}} = Persistence.fetch_agent(space_id, name)
    id
  end

  defp join_as(user) do
    {socket, _init_payload} = join_lobby(user)
    socket
  end
end
