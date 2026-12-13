defmodule NestWeb.LobbyChannel.AgentArchive do
  @moduledoc """
  The lobby's two agent lifecycle actions: `archive_agent` stops an agent and
  takes it out of the space's active tree, and `unarchive_agent` puts it back.

  Split out of `NestWeb.LobbyChannel` the way the other subjects are
  (`SpaceForms`, `Invites`, `AgentSpawn`): the channel keeps the `handle_in/3`
  heads — a client's push has to match a head there — and this owns the
  decisions. They live together because they are one pair: everything archiving
  takes away, restoring gives back, and the two must agree about what that is.

  ## Archiving asks first

  Archiving is not just a hide. It stops the agent, so its scratch directory is
  removed with the process (`Nest.Agents.Agent.Shutdown`), and it recurses over
  the agent's children. The confirmation is the client's
  (`ConfirmArchiveAgentDialog`); this module is what actually does it, and those
  consequences are why it may only be reached from one.

  Restoring brings the rows back — the directory is made again, empty, the next
  time the agent runs. That asymmetry is why the dialog says "irreversibly" about
  the directory and not about the agent.

  ## Who may do either

  Only the agent's owner. A caller who can see it because it is shared passes the
  same `Authz.authorize_owner_or_shared/3` check every agent mutation uses, and is
  then answered `shared_read_only` — sharing makes an agent readable, not
  disposable.

  ## The announcements

  Nothing is broadcast from here. `Supervisor.archive_agent/2` emits
  `agent:archived` and `Supervisor.unarchive_agent/2` emits `agent:unarchived`
  — once per agent moved, since both walk a subtree — and both ride the space's
  topic (`Broadcasts.agent_archived/2`, `Broadcasts.agent_unarchived/2`), which
  the channel forwards as the same-named push. So a second browser's tree moves
  the row without a reload, only clients that can see the space are told, and
  neither reply carries state the frames do not.
  """

  alias Nest.Agents
  alias NestWeb.ErrorPayload
  alias NestWeb.LobbyChannel.Authz

  @doc """
  Archive `payload["name"]` in `payload["space_id"]` and answer the push.

  A payload whose keys are missing or of the wrong type is `invalid_payload` —
  a client bug, not a refusal the user can act on.
  """
  def archive_agent(%{"name" => name, "space_id" => space_id}, socket)
      when is_binary(name) and is_integer(space_id) do
    case Authz.authorize_owner_or_shared(space_id, name, socket.assigns.current_user) do
      {:ok, :owner} -> do_archive(space_id, name, socket)
      {:ok, :shared} -> {:reply, {:error, %{"reason" => "shared_read_only"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def archive_agent(_payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  @doc """
  Restore `payload["name"]` in `payload["space_id"]` — and its whole archived
  subtree — to the space's active list, and answer the push.

  A child whose parent is still archived is refused with `parent_archived` and
  the parent's name: the sidebar nests by parent, so a restored child of an
  archived parent would render inside a collapsed group and look like nothing
  happened.
  """
  def unarchive_agent(%{"name" => name, "space_id" => space_id}, socket)
      when is_binary(name) and is_integer(space_id) do
    case Authz.authorize_owner_or_shared(space_id, name, socket.assigns.current_user) do
      {:ok, :owner} -> do_unarchive(space_id, name, socket)
      {:ok, :shared} -> {:reply, {:error, %{"reason" => "shared_read_only"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def unarchive_agent(_payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # `Supervisor.archive_agent/2`'s only refusal is a row that is gone — the
  # authorisation above read it, so this is the window between the two reads
  # (another session deleted the agent). It is the same code the authorisation's
  # own miss answers with, so the client words one case, not two.
  defp do_archive(space_id, name, socket) do
    case Agents.archive_agent(space_id, name) do
      :ok -> {:reply, {:ok, %{}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{"reason" => "not_found"}}, socket}
    end
  end

  defp do_unarchive(space_id, name, socket) do
    case Agents.unarchive_agent(space_id, name) do
      :ok ->
        {:reply, {:ok, %{}}, socket}

      # The one refusal a restore can really hit, and the only one the client
      # can act on — it names the parent to restore first.
      {:error, {:parent_archived, parent}} ->
        {:reply, {:error, %{"reason" => "parent_archived", "parent" => parent}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end
end
