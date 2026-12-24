defmodule NestWeb.LobbyChannel.AgentEdit do
  @moduledoc """
  The lobby's `edit_agent` action (#252): change an agent's model (and thinking
  level), and optionally its per-agent `max_tool_calls` override.

  Split out of `NestWeb.LobbyChannel` the way the other subjects are
  (`SpaceForms`, `AgentSpawn`, `AgentArchive`): the channel keeps the
  `handle_in/3` head — a client's push has to match a head there — and this owns
  the decision.

  ## The override's three states

  `max_tool_calls` is optional in the payload:

    * **absent** — leave the row's value alone (a model-only edit from an older
      bundle, and every `change_model` push);
    * **`nil`** — clear the override, so the agent inherits its space's default;
    * **a positive integer** — set the override.

  Anything else is a client bug (`invalid_payload`). The change is persisted and
  the new effective cap is announced to the agent in a runtime notice pair
  (`Nest.Agents.Agent.ModelHandler`), never by rebuilding the system prompt.
  """

  alias Nest.Agents
  alias NestWeb.ErrorPayload
  alias NestWeb.LobbyChannel
  alias NestWeb.LobbyChannel.AgentErrors
  alias NestWeb.LobbyChannel.Authz

  @doc """
  Edit the agent named by `payload["name"]` in `payload["space_id"]`.

  Only the owner may edit (`Authz.authorize_owner_or_shared/3`, then
  `shared_read_only` for a guest). The reply is `:ok` with an empty map, and the
  `agent:updated` frame rides the space topic with the new model and, when the
  edit named it, the override.
  """
  def edit_agent(%{"model" => mp, "name" => name, "space_id" => sid} = payload, socket)
      when is_map(mp) do
    case opts(payload) do
      {:ok, opts} -> authorized_edit(sid, socket, name, mp, opts)
      :invalid_payload -> {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
    end
  end

  def edit_agent(_payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  defp authorized_edit(sid, socket, name, mp, opts) do
    case Authz.authorize_owner_or_shared(sid, name, socket.assigns.current_user) do
      {:ok, :owner} -> do_edit(sid, socket, name, mp, opts)
      {:ok, :shared} -> {:reply, {:error, %{"reason" => "shared_read_only"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  # The optional per-agent `max_tool_calls` override (#252): absent leaves the
  # row's value alone; nil clears the override (inherit the space default); a
  # positive integer sets it. Anything else is a client bug.
  defp opts(payload) do
    case Map.fetch(payload, "max_tool_calls") do
      :error -> {:ok, []}
      {:ok, nil} -> {:ok, [max_tool_calls: nil]}
      {:ok, value} when is_integer(value) and value > 0 -> {:ok, [max_tool_calls: value]}
      {:ok, _other} -> :invalid_payload
    end
  end

  defp do_edit(space_id, socket, name, mp, opts) do
    case Agents.edit_agent(space_id, name, LobbyChannel.build_model_map(mp), opts) do
      :ok ->
        LobbyChannel.broadcast_agent_updated(
          space_id,
          Map.merge(
            %{"name" => name, "model" => mp, "space_id" => space_id},
            max_tool_calls_frame(opts)
          )
        )

        {:reply, {:ok, %{}}, socket}

      {:error, reason} ->
        {:reply, AgentErrors.edit_payload(name, reason), socket}
    end
  end

  # Carry the override on `agent:updated` only when the edit named it, so a
  # model-only edit does not tell a client the override became nil.
  defp max_tool_calls_frame(opts) do
    case Keyword.fetch(opts, :max_tool_calls) do
      :error -> %{}
      {:ok, value} -> %{"max_tool_calls" => value}
    end
  end
end
