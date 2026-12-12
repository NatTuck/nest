defmodule NestWeb.LobbyChannel.AgentClone do
  @moduledoc """
  The lobby's `clone_agent` action: copy an agent as it was at one of its
  messages.

  Split out of `NestWeb.LobbyChannel` the way the other subjects are
  (`SpaceForms`, `Invites`, `AgentSpawn`): the channel keeps the `handle_in/3`
  head — a client's push has to match a head there — and this owns the decision.

  ## What a clone is

  A new agent in the same space, sharing the parent's sequence up to and
  including `index`, owning no messages of its own. It is a child in the tree
  (so archiving the parent archives it) and it is idle: nothing is asked of it,
  so nothing waits for it. The sequence it starts from is
  `Nest.Agents.Agent.ManualFork`'s — the parent truncated at that message,
  identical whether or not the parent has compacted since.

  ## Who may clone

  The agent's owner, and a user who can see it because it is shared — the same
  `Authz.authorize_owner_or_shared/3` pair every agent mutation uses. A shared
  caller is answered `shared_read_only`, exactly as `archive_agent` answers one:
  a shared agent is readable, and cloning it would make a private copy of it.

  ## The announcement

  Nothing is broadcast from here. The spawn path emits `agent:created` on the
  space topic (`SubAgent`), which is what puts the clone in every other
  session's sidebar tree. The reply carries the new name, which is generated
  server-side; the client navigates to it.
  """

  require Logger

  alias Nest.Agents
  alias NestWeb.ErrorPayload
  alias NestWeb.LobbyChannel.Authz

  @doc """
  Clone `payload["name"]` at message `payload["index"]` and answer the push.

  A payload whose keys are missing or of the wrong type is `invalid_payload` —
  a client bug, not a refusal the user can act on. An index the agent's sequence
  does not reach is `index_not_found`, which is a stale page rather than a bug:
  the message the button was on is no longer there to fork from.
  """
  def clone_agent(%{"index" => index, "name" => name, "space_id" => space_id}, socket)
      when is_integer(index) and is_binary(name) and is_integer(space_id) do
    case Authz.authorize_owner_or_shared(space_id, name, socket.assigns.current_user) do
      {:ok, :owner} -> do_clone(space_id, name, index, socket)
      {:ok, :shared} -> {:reply, {:error, %{"reason" => "shared_read_only"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def clone_agent(_payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  defp do_clone(space_id, name, index, socket) do
    case Agents.clone_agent(space_id, name, index) do
      {:ok, clone_name} ->
        {:reply, {:ok, %{"name" => clone_name}}, socket}

      {:error, reason} when reason in [:index_not_found, :not_found] ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}

      {:error, reason} ->
        {:reply, {:error, clone_failed(reason)}, socket}
    end
  end

  # A clone can be refused for reasons the client has no wording for — the depth
  # cap, a `"none"` space's name collision, an agent that is mid-stop. They are
  # one code on the wire, and the reason is named in the message so the user can
  # report it and the log can be grepped for it: `clone_failed` alone would leave
  # both halves of that with nothing.
  defp clone_failed(reason) do
    Logger.warning("clone_agent refused: #{inspect(reason)}")

    %{"reason" => "clone_failed", "message" => "The clone could not be created (#{tag(reason)})."}
  end

  defp tag(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp tag(reason), do: inspect(reason)
end
