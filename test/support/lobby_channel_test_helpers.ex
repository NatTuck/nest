defmodule NestWeb.LobbyChannelTestHelpers do
  @moduledoc """
  Shared helpers for the `LobbyChannel` test files.

  A `create_space` push is the one path that builds a space and its root agent
  from client-supplied attrs, so it is the one place a test has to supply the
  space's workspace. A space requires one now
  (`Nest.Spaces.Space.create_changeset/2`), so a payload without a
  `"workspace_path"` is refused with `workspace_required` before the space row
  exists. `create_space_payload/1` fills it in; a test that means to exercise a
  bad workspace passes its own and that value wins.

  `join_lobby/1` is the other one: every test that joins the lobby has to wait
  for the `:after_join` async fetch before it does anything else, and every join
  goes through it — with one deliberate exception, `LobbyChannelArchiveTest`,
  which pins the `init` push with a 0 ms fence (see its `join_lobby/0`).
  """

  import ExUnit.Assertions

  import Phoenix.ChannelTest, only: [assert_push: 3, connect: 2]

  alias Nest.Accounts.AuthToken
  alias Nest.Accounts.User, as: UserSchema
  alias Nest.Agents.AgentTestHelpers
  alias NestWeb.ChannelCase
  alias NestWeb.LobbyChannel
  alias NestWeb.UserSocket

  # `Phoenix.ChannelTest.connect/2` is a macro that expands against the *calling*
  # module's `@endpoint` — the same attribute `NestWeb.ChannelCase` sets for test
  # modules — so a support module that connects sockets names it too.
  @endpoint NestWeb.Endpoint

  @doc """
  `payload` with `"workspace_path"` defaulted to a fresh temp directory (removed
  when the test ends). An explicit `"workspace_path"` wins, so the
  workspace-refusal tests still push the path they mean.
  """
  @spec create_space_payload(map()) :: map()
  def create_space_payload(payload) do
    Map.put_new_lazy(payload, "workspace_path", &AgentTestHelpers.default_test_workspace/0)
  end

  @doc """
  Join `"lobby"` as `user_or_token` (a `%User{}` or a signed token) and block
  until both `:after_join` pushes have arrived; returns `{socket, init_payload}`.

  The wait is not optional. `LobbyChannel.after_join/1` spawns a
  `Task.Supervisor` child that runs `Repo.all/1` on *this test process's* sandbox
  checkout and then pushes `"broken_agents_updated"`; a join that does not wait
  for that frame lets the task outlive the owner's `Sandbox.checkin/1`, and
  Postgrex logs `owner #PID<…> exited` — a print, in a suite that may not print.

  Blocking on the push is also the only honest fence: the fetch is asynchronous
  by design, so its frame is the event that says it finished. Both pushes are
  waited for with the same 1_000 ms bound — a backstop for a fetch that never
  answers, not a sleep. (`LobbyChannelArchiveTest` keeps its own join because it
  asserts the `init` frame with a 0 ms bound: the frame is already in the
  mailbox when `subscribe_and_join/3` returns, and that file pins the ordering
  that makes it so. This helper's bound cannot make that claim, so the two are
  not interchangeable.)
  """
  @spec join_lobby(UserSchema.t() | String.t()) :: {Phoenix.Socket.t(), map()}
  def join_lobby(user_or_token) do
    token =
      case user_or_token do
        %UserSchema{id: id} -> AuthToken.sign(id)
        token when is_binary(token) -> token
      end

    {:ok, connected} = connect(UserSocket, %{"token" => token})

    # Through `ChannelCase`, not `Phoenix.ChannelTest`: its wrapper records the
    # channel so the teardown drains it before this process (the sandbox owner)
    # exits.
    {:ok, _, socket} = ChannelCase.subscribe_and_join(connected, LobbyChannel, "lobby")

    assert_push "init", init_payload, 1_000
    assert_push "broken_agents_updated", %{broken_agents: _list}, 1_000
    {socket, init_payload}
  end

  @doc """
  The `providers_updated` push whose provider names are exactly `names`, waited
  for and returned.

  `Providers.save/2` broadcasts on the process-global `"lobby"` topic, so a test
  joined to it receives every *other* joined test's save as well — and
  `assert_push` takes the first frame with that event, which may not be this
  save's. This waits for the frame that names exactly `names` and consumes the
  rest: they belong to tests running beside this one.

  Raises when no such frame arrives within `timeout`. `Providers.save/2`
  initiates the broadcast before it replies, but the frame reaches this process
  through the channel's own `handle_info` afterwards, so the wait is short and
  real; every caller fences on the reply first, which is what makes it short.

  The discriminator is the provider-name *set*, so a concurrent save that wrote
  the same names would be indistinguishable. That is why the tests here use
  names no other save writes.
  """
  @spec assert_providers_updated([String.t()], non_neg_integer()) :: map()
  def assert_providers_updated(names, timeout \\ 500) do
    await_providers_updated(Enum.sort(names), System.monotonic_time(:millisecond) + timeout)
  end

  defp await_providers_updated(names, deadline) do
    receive do
      %Phoenix.Socket.Message{
        event: "providers_updated",
        payload: %{providers: providers} = payload
      } ->
        if providers |> Enum.map(& &1["name"]) |> Enum.sort() == names,
          do: payload,
          else: await_providers_updated(names, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("no providers_updated push naming #{inspect(names)} arrived in time")
    end
  end
end
