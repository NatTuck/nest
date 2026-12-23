defmodule NestWeb.LobbyChannelEditSpaceTest do
  @moduledoc """
  The lobby's `edit_space` action: one push for a space's whole environment —
  its workspace, its network access and its sandbox backend — plus the one
  setting the same dialog carries that is not the environment, its context
  warnings.

  Split from `NestWeb.LobbyChannelTest` the way the other lobby subjects are
  (`change_model`, `archive`, `scoping`): one file per action, each with the
  setup it needs. What is pinned here is the channel half — the reply (the whole
  environment, because the dialog updates its cache from it), the `space:updated`
  frame another session of the same user applies, and the refusals: a payload the
  client got wrong, a space the user does not own, and a workspace the sandbox
  will not run (refused here, at the moment the user can still pick another one,
  rather than at the next agent start).
  """

  use NestWeb.ChannelCase, async: true

  import NestWeb.LobbyChannelTestHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Nest.Accounts
  alias Nest.Accounts.Invite, as: InviteSchema
  alias Nest.Accounts.User, as: UserSchema
  alias Nest.Agents.AgentTestHelpers
  alias Nest.Repo
  alias Nest.Spaces

  setup do
    Repo.delete_all(InviteSchema)
    Repo.delete_all(UserSchema)

    {:ok, _space_id} = AgentTestHelpers.create_test_space()
    # The channel's `default_vocation_slug/0` falls back to the first available
    # vocation; upserting is idempotent, so this cannot race another test's read.
    _ = AgentTestHelpers.vocation_id_for_test()

    {:ok, user, _role} =
      Accounts.create_user(
        %{username: "lobby-edit-space", password: "password123"},
        "first-user"
      )

    token = Accounts.AuthToken.sign(user.id)
    {socket, _init_payload} = join_lobby(token)

    {:ok, socket: socket, user: user}
  end

  describe "handle_in(edit_space)" do
    test "flips the space's network access and announces it", %{socket: socket} do
      ref =
        push(
          socket,
          "create_space",
          create_space_payload(%{
            "name" => "net-toggle-#{System.unique_integer([:positive])}",
            "model" => %{"name" => "qwen3.5-plus", "provider" => "model-studio"}
          })
        )

      assert_reply ref, :ok, %{"space_id" => space_id, "name" => name}, 500
      AgentTestHelpers.ensure_cleanup(name)

      toggle =
        push(socket, "edit_space", %{"space_id" => space_id, "network_access" => false})

      # The reply carries the whole environment, not just the field that moved:
      # the dialog updates its cache from it. One field the edit did not name is
      # enough to prove that shape; the row's own write is
      # `test/nest/spaces/network_access_test.exs`'s.
      assert_reply toggle, :ok, reply, 500
      assert reply["network_access"] == false
      assert reply["workspace_path"] == Spaces.get_space(space_id).workspace_path

      # The frame carries the whole space, so another session of the same user
      # shows the same value rather than its stale one.
      assert_push "space:updated",
                  %{"space" => %Spaces.Space{id: ^space_id, network_access: false}},
                  500

      # The live root agent is cast the same environment: allow it the checkout
      # its notice append writes through, then barrier on the cast finishing.
      {:ok, agent_pid} = Nest.Agents.Registry.lookup(space_id, name)
      Sandbox.allow(Nest.Repo, self(), agent_pid)
      # allowlist: barrier — the cast's writes must finish before the checkout goes
      _ = :sys.get_state(agent_pid)
    end

    test "writes the context-warnings setting on its own, leaving the environment alone", %{
      socket: socket,
      user: user
    } do
      # The setting is not part of the environment (it never reaches a sandbox),
      # so a push that names only it must write only it: no latch, no quiesce, no
      # environment notice, and the three environment values exactly as they were.
      {:ok, space} =
        Spaces.create_space(user.id, %{
          name: "edit-warnings-#{System.unique_integer([:positive])}",
          workspace_path: AgentTestHelpers.default_test_workspace()
        })

      assert space.context_warnings == false

      assert_reply push(socket, "edit_space", %{
                     "space_id" => space.id,
                     "context_warnings" => true
                   }),
                   :ok,
                   reply,
                   500

      assert reply["context_warnings"] == true
      assert reply["workspace_path"] == space.workspace_path
      assert reply["sandbox_backend"] == space.sandbox_backend

      assert_push "space:updated",
                  %{"space" => %Spaces.Space{id: _, context_warnings: true}},
                  500

      row = Spaces.get_space(space.id)
      assert row.context_warnings == true
      assert row.workspace_path == space.workspace_path
      assert row.sandbox_backend == space.sandbox_backend
    end

    test "writes the agent limit on its own, leaving the environment alone", %{
      socket: socket,
      user: user
    } do
      # Like the context warnings, the cap reaches no sandbox, so a push that
      # names only it writes only it: no latch, no quiesce, no environment notice.
      {:ok, space} =
        Spaces.create_space(user.id, %{
          name: "edit-cap-#{System.unique_integer([:positive])}",
          workspace_path: AgentTestHelpers.default_test_workspace()
        })

      assert space.max_agents == 5

      assert_reply push(socket, "edit_space", %{
                     "space_id" => space.id,
                     "max_agents" => 9
                   }),
                   :ok,
                   reply,
                   500

      assert reply["max_agents"] == 9
      assert reply["workspace_path"] == space.workspace_path
      assert reply["sandbox_backend"] == space.sandbox_backend

      assert_push "space:updated",
                  %{"space" => %Spaces.Space{id: _, max_agents: 9}},
                  500

      row = Spaces.get_space(space.id)
      assert row.max_agents == 9
      assert row.workspace_path == space.workspace_path
    end

    test "sets and clears the space's default max tool calls", %{socket: socket} do
      {:ok, space} =
        Spaces.create_space(socket.assigns.user_id, %{
          name: "tool-calls-#{System.unique_integer([:positive])}",
          workspace_path: AgentTestHelpers.default_test_workspace()
        })

      assert space.default_max_tool_calls == nil

      assert_reply push(socket, "edit_space", %{
                     "space_id" => space.id,
                     "default_max_tool_calls" => 12
                   }),
                   :ok,
                   reply,
                   500

      assert reply["default_max_tool_calls"] == 12
      assert Spaces.get_space(space.id).default_max_tool_calls == 12

      assert_push "space:updated",
                  %{"space" => %Spaces.Space{id: _, default_max_tool_calls: 12}},
                  500

      # nil clears the default (falls back to the configured cap).
      assert_reply push(socket, "edit_space", %{
                     "space_id" => space.id,
                     "default_max_tool_calls" => nil
                   }),
                   :ok,
                   cleared,
                   500

      assert cleared["default_max_tool_calls"] == nil
      assert Spaces.get_space(space.id).default_max_tool_calls == nil
    end

    test "create_space stores the root agent override and the space default", %{socket: socket} do
      ref =
        push(
          socket,
          "create_space",
          create_space_payload(%{
            "name" => "tool-caps-#{System.unique_integer([:positive])}",
            "model" => %{"name" => "qwen3.5-plus", "provider" => "model-studio"},
            "max_tool_calls" => 4,
            "default_max_tool_calls" => 11
          })
        )

      assert_reply ref, :ok, %{"space_id" => space_id, "name" => name}, 500
      AgentTestHelpers.ensure_cleanup(name)

      space = Spaces.get_space(space_id)
      assert space.default_max_tool_calls == 11

      {:ok, row} = Nest.Persistence.fetch_agent(space_id, name)
      assert row.max_tool_calls == 4
    end

    test "create_space refuses a non-positive tool-call cap", %{socket: socket} do
      for key <- ["max_tool_calls", "default_max_tool_calls"], value <- [0, "four"] do
        ref =
          push(
            socket,
            "create_space",
            create_space_payload(%{
              "name" => "bad-caps-#{System.unique_integer([:positive])}",
              "model" => %{"name" => "qwen3.5-plus", "provider" => "model-studio"},
              key => value
            })
          )

        assert_reply ref, :error, %{"reason" => "invalid_payload"}, 500
      end
    end

    test "refuses a payload that is not a boolean, or names no space", %{socket: socket} do
      # Four arms: a `network_access` or a `context_warnings` that is not a
      # boolean, no editable field at all, and a payload the validator would
      # accept but that names no space (`handle_in/3`'s own head).
      for payload <- [
            %{"space_id" => 1, "network_access" => "yes"},
            %{"space_id" => 1, "context_warnings" => "yes"},
            %{"space_id" => 1, "max_agents" => "yes"},
            %{"space_id" => 1, "max_agents" => 0},
            %{"space_id" => 1, "default_max_tool_calls" => 0},
            %{"space_id" => 1, "default_max_tool_calls" => "many"},
            %{"space_id" => 1},
            %{"network_access" => true}
          ] do
        assert_reply push(socket, "edit_space", payload),
                     :error,
                     %{"reason" => "invalid_payload"},
                     500
      end
    end

    test "refuses a space the user does not own", %{socket: socket} do
      assert_reply push(socket, "edit_space", %{
                     "space_id" => -1,
                     "network_access" => false
                   }),
                   :error,
                   %{"reason" => _reason},
                   500
    end

    test "refuses a workspace the sandbox will not run, and leaves the row alone", %{
      socket: socket,
      user: user
    } do
      # Refused at the edit, not at the next agent start: this is the moment the
      # user can still pick another directory. The reply is the same code the
      # create path produces for the same path — including the blank one, which
      # the changeset rejects before the workspace gate ever runs. One case per
      # arm: the changeset's `validate_required` and the sandbox gate. The
      # gate's other code (`/tmp/…`) is `test/nest/sandbox_test.exs`'s, and the
      # edit path's use of it is `test/nest/spaces/environment_confirm_test.exs`'s.
      {:ok, space} =
        Spaces.create_space(user.id, %{
          name: "edit-space-#{System.unique_integer([:positive])}",
          workspace_path: AgentTestHelpers.default_test_workspace()
        })

      for {path, code} <- [
            {"", "workspace_required"},
            {"/nonexistent/nest-workspace", "workspace_missing"}
          ] do
        assert_reply push(socket, "edit_space", %{
                       "space_id" => space.id,
                       "workspace_path" => path
                     }),
                     :error,
                     %{"reason" => ^code},
                     500
      end

      # Both were refused before the write, so the row still names what it had.
      assert Spaces.get_space(space.id).workspace_path == space.workspace_path
    end
  end
end
