defmodule NestWeb.LobbyChannel.ArchiveAgentTest do
  @moduledoc """
  The lobby's `archive_agent` action: stop an agent and take it out of the
  space's active tree.

  What is pinned here is the channel half — the reply, the `agent:stopped` and
  `agent:archived` frames another session applies, the directory the stop takes
  with it, and the refusals: a shared caller, a caller who owns neither the agent
  nor the space, an agent that is already gone, and a payload the client got
  wrong.

  `Supervisor.archive_agent/2`'s recursion over `ChildRegistry` is the
  supervisor's, exercised through its own tests and not restated here.
  """

  use NestWeb.ChannelCase, async: true

  import Mimic
  import NestWeb.LobbyChannelTestHelpers

  alias Nest.Accounts
  alias Nest.Accounts.Invite, as: InviteSchema
  alias Nest.Accounts.User, as: UserSchema
  alias Nest.Agents
  alias Nest.Agents.Agent.TmpSpace
  alias Nest.Agents.AgentTestHelpers
  alias Nest.Agents.Registry, as: AgentsRegistry
  alias Nest.Persistence
  alias Nest.Repo

  setup :verify_on_exit!

  @model %{name: "qwen3.5-plus", provider: "model-studio"}

  setup do
    Repo.delete_all(InviteSchema)
    Repo.delete_all(UserSchema)

    {:ok, user, _role} =
      Accounts.create_user(%{username: "lobby-archive", password: "password123"}, "first-user")

    # A second account, for the two refusals: an agent that is not this user's is
    # `forbidden` unless it is shared, and then it is `shared_read_only`.
    {:ok, other, _role} =
      Accounts.create_user(
        %{username: "lobby-archive-other", password: "password123"},
        "invite-token"
      )

    # A `"none"` space, because the directory an archive deletes is the one the
    # confirmation warns about: such an agent really does live at `/tmp/<name>`
    # (`TmpSpace.space_dir/2`), and no other backend puts it there.
    {:ok, space_id} = AgentTestHelpers.create_test_space(%{sandbox_backend: "none"}, user.id)

    {:ok, socket: join_as(user), user: user, other: other, space_id: space_id}
  end

  describe "handle_in(archive_agent)" do
    test "an owner's archive stops the agent, deletes its scratch and archives its row", %{
      socket: socket,
      user: user,
      space_id: space_id
    } do
      name = start_agent_in(space_id, user)
      scratch = TmpSpace.agent_dir(space_id, name, "none")
      assert File.dir?(scratch)

      assert_reply push(socket, "archive_agent", %{"space_id" => space_id, "name" => name}),
                   :ok,
                   %{},
                   500

      # The stop frame (#73) is emitted from inside `terminate/2`, so it exists
      # only if the process really stopped — the archive frame below is a row
      # update and would be emitted either way.
      assert_push "agent:stopped", %{"name" => ^name, "space_id" => ^space_id}, 500
      assert_push "agent:archived", %{"name" => ^name, "space_id" => ^space_id}, 500

      # The scratch directory goes with the process.
      refute File.exists?(scratch)
      assert {:ok, %{archived: true}} = Persistence.fetch_agent(space_id, name)
    end

    test "a shared caller is refused, and nothing is stopped", %{
      socket: socket,
      user: user,
      other: other,
      space_id: space_id
    } do
      name = start_agent_in(space_id, user, shared: true)

      assert_reply push(join_as(other), "archive_agent", %{"space_id" => space_id, "name" => name}),
                   :error,
                   %{"reason" => "shared_read_only"},
                   500

      # Reading a shared agent is not disposing of it. The refusal is the
      # authorisation's, so the row is untouched and the process is still up.
      assert {:ok, %{archived: false}} = Persistence.fetch_agent(space_id, name)
      assert {:ok, _pid} = AgentsRegistry.lookup(space_id, name)

      # The owner can still archive it: the refusal above is about the caller,
      # not about the agent.
      assert_reply push(socket, "archive_agent", %{"space_id" => space_id, "name" => name}),
                   :ok,
                   %{},
                   500
    end

    test "a caller who neither owns the agent nor sees it shared is refused", %{
      user: user,
      other: other,
      space_id: space_id
    } do
      name = start_agent_in(space_id, user)

      assert_reply push(join_as(other), "archive_agent", %{"space_id" => space_id, "name" => name}),
                   :error,
                   %{"reason" => "forbidden"},
                   500

      assert {:ok, %{archived: false}} = Persistence.fetch_agent(space_id, name)
    end

    test "an agent that does not exist is not_found", %{socket: socket, space_id: space_id} do
      assert_reply push(socket, "archive_agent", %{"space_id" => space_id, "name" => "no-such"}),
                   :error,
                   %{"reason" => "not_found"},
                   500
    end

    test "an agent that goes away between the check and the archive is not_found", %{
      socket: socket,
      user: user,
      space_id: space_id
    } do
      # The authorisation read the agent, so this is the window before the
      # archive reaches the supervisor — another session deleted it. The reply
      # has to carry the code the client already words, not a crash or a
      # success for an archive that did nothing.
      name = start_agent_in(space_id, user)

      Mimic.stub(Nest.Agents, :archive_agent, fn _space, _name -> {:error, :not_found} end)
      Mimic.allow(Nest.Agents, self(), socket.channel_pid)

      assert_reply push(socket, "archive_agent", %{"space_id" => space_id, "name" => name}),
                   :error,
                   %{"reason" => "not_found"},
                   500
    end

    test "a malformed payload is refused", %{socket: socket, space_id: space_id} do
      for payload <- [
            %{"space_id" => "not-an-integer", "name" => "root"},
            %{"space_id" => space_id, "name" => 42},
            %{"space_id" => space_id}
          ] do
        assert_reply push(socket, "archive_agent", payload),
                     :error,
                     %{"reason" => "invalid_payload"},
                     500
      end

      # Not a map at all: the channel's own catch-all answers, which is why the
      # event has one beside the handler that takes a map.
      assert_reply push(socket, "archive_agent", []),
                   :error,
                   %{"reason" => "invalid_payload"},
                   500
    end
  end

  # An agent in `space_id`, started through the real create path so its process
  # exists under the supervisor.
  defp start_agent_in(space_id, user, opts \\ []) do
    name = "archivable-#{System.unique_integer([:positive])}"

    {:ok, ^name} =
      Agents.create_agent(
        space_id,
        @model,
        Keyword.merge(
          [
            name: name,
            vocation_id: AgentTestHelpers.vocation_id_for_test(),
            created_by_user_id: user.id
          ],
          opts
        )
      )

    AgentTestHelpers.ensure_cleanup(name)
    name
  end

  defp join_as(user) do
    {socket, _init_payload} = join_lobby(user)
    socket
  end
end
