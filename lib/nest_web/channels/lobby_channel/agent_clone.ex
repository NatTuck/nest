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
  alias Nest.Agents.Agent.Config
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

  # A clone can be refused for reasons the client has no wording for. Two of them
  # are things a person can act on or at least understand, so they get a sentence
  # here — the clone path's own, not the spawn dialog's — and everything else is
  # one code on the wire with its tag in the sentence. The reason in full goes to
  # the log either way: `clone_failed` alone would leave the user with nothing to
  # report and the operator with nothing to grep for.
  defp clone_failed(reason) do
    Logger.warning("clone_agent refused: #{inspect(reason)}")

    %{"reason" => "clone_failed", "message" => wording(reason)}
  end

  # `Nest.Agents.Agent.SubAgent` refuses a spawn that would sit deeper than the
  # tree allows. The agent itself is fine — that is the part worth saying, because
  # the alternative reading of this refusal is that the agent is broken.
  defp wording(:max_depth_reached) do
    "An agent at the deepest level this tree allows (#{Config.configured_max_depth()}) " <>
      "cannot be cloned: the clone would be one level deeper. The agent itself is fine."
  end

  # A `"none"`-space clone takes a generated name, and such a space's agents live
  # at `/tmp/<name>` in the host's one `/tmp` — so the name can collide with
  # another live agent's directory (`PreSpawn` refuses it there). The name is
  # generated, so trying again picks a different one; the sentence says so rather
  # than asking the user to invent a name this action never took.
  defp wording({:scratch_name_in_use, space}) do
    "The name picked for the clone is already used by a live agent in space " <>
      "#{inspect(space)}. Spaces on the \"none\" sandbox backend share the host /tmp, " <>
      "so agent names must be unique across them. Try again and a different name is picked."
  end

  defp wording({:scratch_path_taken, path}) do
    "The name picked for the clone's scratch directory is already taken on the server " <>
      "by something that is not this space's: #{path}. " <>
      "Try again and a different name is picked."
  end

  defp wording(reason), do: "The clone could not be created (#{tag(reason)})."

  defp tag(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp tag(reason), do: inspect(reason)
end
