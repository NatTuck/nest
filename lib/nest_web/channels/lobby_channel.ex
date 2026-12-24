defmodule NestWeb.LobbyChannel do
  @moduledoc """
  Channel for space and agent management operations.

  Handles:
  - Listing the user's spaces and the agents in each
  - Creating a new space (with its root agent)
  - Deleting agents
  - Changing an agent's model
  - Spawning an agent into a space, as a peer of its root
  - The space feed's read and its composer's send (`SpaceFeed`)

  The `:after_join` loads the user's spaces and the agents
  across all of them (so the sidebar can render every space's
  agent tree). Every operation that touches an agent carries
  its `space_id` explicitly in the payload.

  Topic format: `"lobby"`. The wire payload of the `init`
  event includes the user's full spaces list and the agents
  across all spaces, so the sidebar can render the selection
  without an extra round-trip.

  The payload also carries the configured providers, and **not** their api keys:
  each one says `has_api_key`, never the value (#202). `init` goes to every
  authenticated user, so a key in it would be readable by any of them — see
  `NestWeb.LobbyChannel.Providers`.

  The subscription set is also the feed's read scope: every space topic the
  user can see is subscribed, which is where `{:user_note, _}` frames arrive.
  """

  use NestWeb, :channel

  require Logger

  alias Nest.Accounts
  alias Nest.Agents
  alias Nest.Agents.Agent.Broadcasts
  alias Nest.Agents.Agent.Config, as: AgentConfig
  alias Nest.Agents.SpaceGate
  alias Nest.Blueprints
  alias Nest.Models
  alias Nest.Sandbox.ShellJobs
  alias Nest.Spaces
  alias Nest.Vocations
  alias NestWeb.ErrorPayload
  alias NestWeb.InviteJSON
  alias NestWeb.LobbyChannel.AgentArchive
  alias NestWeb.LobbyChannel.AgentClone
  alias NestWeb.LobbyChannel.AgentEdit
  alias NestWeb.LobbyChannel.AgentErrors
  alias NestWeb.LobbyChannel.AgentSpawn
  alias NestWeb.LobbyChannel.Authz
  alias NestWeb.LobbyChannel.Invites
  alias NestWeb.LobbyChannel.ProbeCache
  alias NestWeb.LobbyChannel.Providers
  alias NestWeb.LobbyChannel.SpaceFeed
  alias NestWeb.LobbyChannel.SpaceForms
  alias NestWeb.LobbyChannel.SpaceJobs

  @impl true
  def join("lobby", _payload, socket) do
    send(self(), :after_join)
    {:ok, socket}
  end

  # `Models.list/0` is a `GenServer.call/2` to the `Nest.Models`
  # GenServer with the default 5000ms timeout. Auto-discovery probes
  # for slow providers can stack up and surface as `:exit` from the
  # call. The lobby's `:after_join` is the user's first WS frame —
  # a hung frame makes the lobby look broken even when the rest of
  # the system is fine. Catch the exit and surface an empty catalog
  # so the JS side can render whatever it has.
  defp safe_models_list do
    Models.list()
  rescue
    _ -> []
  catch
    :exit, _ -> []
  end

  @impl true
  def handle_info(:after_join, socket) do
    {:noreply, after_join(socket)}
  end

  @impl true
  def handle_info({:lobby_broken_agents_loaded, broken}, socket)
      when is_list(broken) do
    push(socket, "broken_agents_updated", %{broken_agents: broken})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:models_updated, payload}, socket) when is_list(payload) do
    broadcast(socket, "models_updated", %{models: payload})
    {:noreply, socket}
  end

  # Terminal event for a scan. Answer every push waiting on that scan with what
  # the scan achieved — `pending` (providers that never answered) and `failed`
  # (providers whose fetch errored) — so the client can say the catalog may be
  # incomplete instead of quietly re-enabling its button. A missing field travels
  # as nil rather than dropping the event: an unanswered push is a permanently
  # disabled button. The catalog itself already went out via `models_updated`.
  @impl true
  def handle_info({:models_scan_complete, %{scan_id: scan_id} = event}, socket) do
    {:noreply, answer_scan_waiters(socket, scan_id, event[:pending], event[:failed])}
  end

  # A space's agent changed status. The frame arrives on the space topic, so
  # only clients whose user can see that space are reached (#53).
  @impl true
  def handle_info({:agent_status, payload}, socket) do
    push(socket, "agent:status", payload)
    {:noreply, socket}
  end

  # An agent's running background-job count changed (#175). Its own frame
  # rather than a status field, because starting or finishing a job does not
  # change the agent's status — so no status frame would carry the news, and a
  # client would keep rendering a count that went stale.
  @impl true
  def handle_info({:agent_jobs, payload}, socket) do
    push(socket, "agent:jobs", payload)
    {:noreply, socket}
  end

  # The space-wide job list (#225) — every agent's jobs, holder-death marking included (#224).
  @impl true
  def handle_info({:space_jobs, payload}, socket), do: SpaceJobs.frame(payload, socket)

  # Agent lifecycle (#41). Same shape as `{:agent_status, _}`: the frame
  # arrives on the space topic the channel subscribed to, and `push/3`
  # delivers it to this client only. Every one of the user's sessions holds
  # its own subscription, so they all get it — and no other user does, which
  # is what the pre-#41 global `"lobby"` broadcast could not promise.
  #
  # One clause for all five because the bodies are identical. The event names
  # are spelled out rather than derived from the tag: they are the client's
  # contract, and a frame whose name stopped matching its tag would otherwise
  # reach the browser under an event nothing listens for.
  @lifecycle_events %{
    agent_created: "agent:created",
    agent_stopped: "agent:stopped",
    agent_archived: "agent:archived",
    agent_unarchived: "agent:unarchived",
    agent_updated: "agent:updated"
  }

  @impl true
  def handle_info({tag, payload}, socket) when is_map_key(@lifecycle_events, tag) do
    push(socket, Map.fetch!(@lifecycle_events, tag), payload)
    {:noreply, socket}
  end

  # This user's space *set* changed — another session created/archived/
  # unarchived/deleted a space (or, once sharing lands, a membership
  # change). Re-read the visible set and make our subscriptions match.
  # Unlike a `broadcast/3` on this channel's own topic, a PubSub frame
  # arrives here as a plain message, so the session that made the change
  # sees it too.
  @impl true
  def handle_info({:spaces_changed, user_id}, socket) when user_id == socket.assigns.user_id do
    {:noreply, reconcile_space_subscriptions(socket)}
  end

  def handle_info({:spaces_changed, _user_id}, socket), do: {:noreply, socket}

  # Space lifecycle rides the per-user topic (#41) for the same reason the
  # agent frames ride the space topic: `space:archived` names a space, and
  # only its owner's sessions should hear about it.
  @impl true
  def handle_info({:space_created, payload}, socket) do
    push(socket, "space:created", payload)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:space_updated, payload}, socket) do
    push(socket, "space:updated", payload)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:space_archived, payload}, socket) do
    push(socket, "space:archived", payload)
    {:noreply, socket}
  end

  @impl true
  def handle_info({:space_unarchived, payload}, socket) do
    push(socket, "space:unarchived", payload)
    {:noreply, socket}
  end

  # The space's before-starts latch (`Nest.Agents.SpaceGate`): an environment edit
  # is in progress, so work in the space is held. Every session that can see the
  # space is told, not only the one editing it — a second browser has to show that
  # work is paused, and why, or the space looks broken.
  @impl true
  def handle_info({:space_locked, space_id}, socket) do
    push(socket, "space:paused", %{"space_id" => space_id})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:space_unlocked, space_id}, socket) do
    push(socket, "space:resumed", %{"space_id" => space_id})
    {:noreply, socket}
  end

  # `SpaceGate.await/2` broadcasts this when a caller actually parks at the
  # latch, so that "it reached the gate" is an event a test can assert instead
  # of something inferred from a clock. It reports a waiter arriving, not a
  # change to the space, so the lobby has nothing to show for it — but it has to
  # be matched here, because the catch-all below logs a warning for any frame it
  # does not know, and this one fires on every tool call that parks during an
  # edit, which is exactly the case it exists for.
  @impl true
  def handle_info({:space_waiting, _space_id}, socket), do: {:noreply, socket}

  # A note with a human at one end (`Nest.Notes`), broadcast on the space's
  # topic by every insert. The space is already scoped by the subscription the
  # frame arrived on; `SpaceFeed.note_created/2` applies the other half of the
  # rule (the human at one end) and pushes the feed's frame.
  @impl true
  def handle_info({:user_note, note}, socket), do: SpaceFeed.note_created(note, socket)

  # Anything else on a topic we subscribed to is a frame we do not know.
  # Without this clause a single unrecognised PubSub message would raise a
  # `FunctionClauseError` in `handle_info/2` and take the whole channel
  # down, disconnecting the client's lobby. The channel subscribes to two
  # topic families now (per-space and per-user), so an unknown tag is a
  # live possibility rather than a theoretical one: log it and carry on.
  @impl true
  def handle_info(message, socket) do
    Logger.warning("LobbyChannel ignoring unknown PubSub frame: #{inspect(message)}")
    {:noreply, socket}
  end

  # --- helpers for the `handle_info/2` frames above ---
  #
  # `handle_info/2` is one function however many clauses it has, so credo's ABC
  # budget counts them all together; the bodies that are more than a push live
  # here rather than between the clauses (which the compiler also warns about).

  # The `init` push and the subscriptions around it.
  #
  # `user_id` is assigned before anything subscribes: every frame handler keys off
  # `socket.assigns.user_id` — notably the `{:spaces_changed, _}` guard, which
  # would otherwise fall through to the drop clause — so the assign must not be
  # something a later reader can outrun.
  #
  # And the subscriptions come BEFORE the reads: a frame that lands while we are
  # reading is queued in this process's mailbox and handled after the `init`
  # push, so the client always applies the newer state last.
  defp after_join(socket) do
    user = socket.assigns.current_user

    socket = assign(socket, :user_id, user.id)

    Phoenix.PubSub.subscribe(Nest.PubSub, Spaces.user_topic(user.id))
    space_subs = subscribe_space_topics(user.id)
    spaces = Spaces.list_for_user(user.id)

    push(socket, "init", init_payload(spaces, user))

    Phoenix.PubSub.subscribe(Nest.PubSub, "models")

    socket = assign(socket, :space_subs, space_subs)

    fetch_broken_agents_async(socket, spaces, user.id)
    socket
  end

  defp init_payload(spaces, user) do
    # One load for both halves of the provider payload; see
    # `NestWeb.LobbyChannel.Providers.providers_and_deleted/0`.
    {providers, deleted_providers} = Providers.providers_and_deleted()

    %{
      spaces: spaces,
      archived_spaces: Spaces.list_archived_for_user(user.id),
      # A session that joins while a space is paused has missed the
      # `space:paused` frame, so the pause travels with the payload.
      paused_space_ids: for(space <- spaces, SpaceGate.held?(space.id), do: space.id),
      agents: visible_agents_across_spaces(spaces, user.id),
      archived_agents: archived_agents_across_spaces(spaces, user.id),
      space_jobs: SpaceJobs.across_spaces(spaces),
      broken_agents: [],
      blueprints: Blueprints.list_blueprints(),
      models: safe_models_list(),
      vocations: Vocations.list_vocations(),
      providers: providers,
      deleted_providers: deleted_providers,
      suggested_name: Spaces.suggest_name(),
      # The resolved default reasoning-effort level (#252): the form's
      # `default` option shows the actual level this resolves to, and the
      # server is the authority on it (the configured default, else the
      # hardcoded fallback).
      default_thinking_effort: Providers.default_thinking_effort(),
      # The configured tool-call cap (#252): what a space with no
      # `default_max_tool_calls` and an agent with no `max_tool_calls` runs with.
      default_max_tool_calls: AgentConfig.configured_max_tool_iterations(),
      current_user: public_current_user(user),
      invites:
        user.id
        |> Accounts.list_user_invites()
        |> Enum.map(&InviteJSON.public_invite/1)
    }
  end

  # A rescan's terminal event: answer every push waiting on that scan with what
  # the scan actually achieved. `pending` and `failed` name the providers it is
  # missing, so the reply claims nothing more than the scan settled.
  defp answer_scan_waiters(socket, scan_id, pending, failed) do
    waiting = Map.get(socket.assigns, :pending_rescan, [])

    {matching, rest} = Enum.split_with(waiting, fn {id, _ref} -> id == scan_id end)

    outcome = %{"scan_id" => scan_id, "pending" => pending, "failed" => failed}
    Enum.each(matching, fn {_id, ref} -> reply(ref, {:ok, outcome}) end)

    assign(socket, :pending_rescan, rest)
  end

  # All `handle_in` clauses grouped together so the compiler
  # is happy with the multi-head pattern matching.
  @impl true
  def handle_in("create_space", payload, socket) when is_map(payload),
    do: SpaceForms.create_space(payload, socket)

  @impl true
  def handle_in(
        "change_model",
        %{"model" => model_params, "name" => name, "space_id" => space_id},
        socket
      )
      when is_map(model_params) do
    case Authz.authorize_owner_or_shared(space_id, name, socket.assigns.current_user) do
      {:ok, :owner} -> do_change_model(space_id, name, model_params, socket)
      {:ok, :shared} -> {:reply, {:error, %{"reason" => "shared_read_only"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def handle_in("change_model", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  @impl true
  def handle_in("edit_agent", payload, s) when is_map(payload),
    do: AgentEdit.edit_agent(payload, s)

  def handle_in("edit_agent", _payload, s),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, s}

  @impl true
  def handle_in("rescan_models", _payload, socket) do
    # `Nest.Models` broadcasts one `models_updated` per scan, when it
    # completes, and then a single `models_scan_complete` for that scan
    # (#71). We hold each push open and reply only on the terminal event
    # so the client's "rescanning" state tracks the whole scan. The
    # channel process is never blocked: `socket_ref/1` + `reply/2`
    # answer later from `handle_info/2`.
    scan_id = Models.rescan()
    pending = Map.get(socket.assigns, :pending_rescan, [])

    {:noreply, assign(socket, :pending_rescan, [{scan_id, socket_ref(socket)} | pending])}
  end

  @impl true
  def handle_in("suggest_space_name", _payload, socket),
    do: {:reply, {:ok, %{"name" => Spaces.suggest_name()}}, socket}

  @impl true
  def handle_in("archive_space", %{"space_id" => space_id}, socket)
      when is_integer(space_id) do
    user = socket.assigns.current_user

    case Authz.authorize_space_owner(space_id, user) do
      {:ok, :owner} ->
        # The owner check already resolved the space, so archiving
        # can only succeed here (no `:not_found` possible).
        _ = Spaces.archive_space(space_id)
        broadcast_space_archived(socket, space_id)
        {:reply, {:ok, %{}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def handle_in("archive_space", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  @impl true
  def handle_in("edit_space", %{"space_id" => space_id} = payload, socket)
      when is_integer(space_id),
      do: SpaceForms.edit_space(payload, socket)

  def handle_in("edit_space", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  @impl true
  def handle_in("cancel_edit_space", payload, socket) when is_map(payload),
    do: SpaceForms.cancel_edit_space(payload, socket)

  def handle_in("cancel_edit_space", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  @impl true
  def handle_in("unarchive_space", %{"space_id" => space_id}, socket)
      when is_integer(space_id) do
    user = socket.assigns.current_user

    case Authz.authorize_space_owner(space_id, user) do
      {:ok, :owner} ->
        # The owner check already resolved the space, so restoring
        # can only succeed here (no `:not_found` possible).
        _ = Spaces.unarchive_space(space_id)
        broadcast_space_unarchived(socket, space_id)
        {:reply, {:ok, %{}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def handle_in("unarchive_space", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # Restore an archived agent (and its archived subtree) to the space's active
  # list. The agent comes back on demand, not eagerly: the rows are unmarked and
  # every session's sidebar moves it out of its Archived group.
  @impl true
  def handle_in("unarchive_agent", payload, socket) when is_map(payload),
    do: AgentArchive.unarchive_agent(payload, socket)

  def handle_in("unarchive_agent", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # Stop an agent and take it (and its subtree) out of the active tree. The
  # client confirms first: the stop deletes the agent's scratch directory.
  @impl true
  def handle_in("archive_agent", payload, socket) when is_map(payload),
    do: AgentArchive.archive_agent(payload, socket)

  def handle_in("archive_agent", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # One more agent at the top of a space, a peer of its root (#209).
  @impl true
  def handle_in("spawn_agent", payload, socket) when is_map(payload),
    do: AgentSpawn.spawn_agent(payload, socket)

  def handle_in("spawn_agent", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # Copy an agent as it was at one of its messages (#238): a new agent sharing
  # the sequence up to that message, idle and untracked.
  @impl true
  def handle_in("clone_agent", payload, socket) when is_map(payload),
    do: AgentClone.clone_agent(payload, socket)

  def handle_in("clone_agent", _payload, socket),
    do: {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}

  # The space feed (`/space/:slug`): its initial read, the composer's send, and
  # the advisory banner's Ignore.
  @impl true
  def handle_in("space_feed", payload, socket), do: SpaceFeed.read(payload, socket)

  @impl true
  def handle_in("send_note", payload, socket), do: SpaceFeed.send_note(payload, socket)

  @impl true
  def handle_in("dismiss_queries", payload, socket),
    do: SpaceFeed.dismiss_queries(payload, socket)

  # The space-wide job view (#225): its refresh, a kill, and a log read.
  @impl true
  def handle_in("space_jobs", payload, socket), do: SpaceJobs.read(payload, socket)

  @impl true
  def handle_in("kill_space_job", payload, socket), do: SpaceJobs.kill(payload, socket)

  @impl true
  def handle_in("space_job_log", payload, socket), do: SpaceJobs.log(payload, socket)

  @impl true
  def handle_in("create_invite", payload, socket), do: Invites.create_invite(payload, socket)

  @impl true
  def handle_in("revoke_invite", payload, socket), do: Invites.revoke_invite(payload, socket)

  @impl true
  def handle_in("probe_cache_stats", payload, socket), do: ProbeCache.stats(payload, socket)

  @impl true
  def handle_in("clear_probe_cache", payload, socket), do: ProbeCache.clear(payload, socket)

  @impl true
  def handle_in("save_providers", payload, socket) do
    case Authz.authorize_admin(socket.assigns.current_user) do
      {:ok, :admin} -> Providers.save(payload, socket)
      {:error, _reason} -> {:reply, {:error, %{"reason" => "forbidden"}}, socket}
    end
  end

  # -- Private helpers --

  # Subscribe this channel process to every space the user can see, and
  # return the subscribed id set. The visible set is the authority (never
  # client input); a future membership table slots in right here.
  defp subscribe_space_topics(user_id) do
    user_id |> visible_space_ids() |> subscribe_space_ids()
  end

  defp visible_space_ids(user_id) do
    (Spaces.list_for_user(user_id) ++ Spaces.list_archived_for_user(user_id))
    |> Enum.map(& &1.id)
    |> MapSet.new()
  end

  # Two topics per space: the frames about its agents, and the latch's
  # paused/resumed pair. The latch has its own topic because a `{:space_unlocked,
  # _}` frame on the space topic would reach the unknown-frame clause below for
  # every watcher.
  defp subscribe_space_ids(ids) do
    Enum.each(ids, fn id ->
      Phoenix.PubSub.subscribe(Nest.PubSub, Broadcasts.space_topic(id))
      Phoenix.PubSub.subscribe(Nest.PubSub, SpaceGate.topic(id))
    end)

    ids
  end

  # Bring the space subscriptions in line with the user's current visible
  # set. Idempotent, so it is safe to call from several paths.
  #
  # Public for `NestWeb.LobbyChannel.SpaceForms`'s create path, which must
  # subscribe to the new space's topic before announcing its root agent.
  @doc false
  def reconcile_space_subscriptions(socket) do
    have = Map.get(socket.assigns, :space_subs, MapSet.new())
    wanted = visible_space_ids(socket.assigns.user_id)

    wanted
    |> MapSet.difference(have)
    |> subscribe_space_ids()

    have
    |> MapSet.difference(wanted)
    |> Enum.each(fn id ->
      Phoenix.PubSub.unsubscribe(Nest.PubSub, Broadcasts.space_topic(id))
      Phoenix.PubSub.unsubscribe(Nest.PubSub, SpaceGate.topic(id))
    end)

    assign(socket, :space_subs, wanted)
  end

  # Agents visible to `user_id` across every space in `spaces`,
  # flattened into one list. The sidebar renders a per-space agent
  # tree, so the init payload carries every space's agents rather
  # than a single "primary" space's.
  #
  # Each row carries its agent's running background-job count (#175), because
  # a page load is exactly when the user cannot yet have seen an `agent:jobs`
  # frame. One read per space, not one per row.
  defp visible_agents_across_spaces(spaces, user_id) do
    Enum.flat_map(spaces, fn %Spaces.Space{id: space_id} ->
      counts = ShellJobs.running_counts(space_id)

      Agents.list_visible_agents_for(space_id, user_id)
      |> Enum.map(&Map.put(&1, :running_jobs, Map.get(counts, &1.name, 0)))
    end)
  end

  defp archived_agents_across_spaces(spaces, user_id) do
    Enum.flat_map(spaces, fn %Spaces.Space{id: space_id} ->
      Agents.list_archived_agents_for(space_id, user_id)
    end)
  end

  defp fetch_broken_agents_async(_socket, spaces, user_id) do
    parent = self()

    Task.Supervisor.start_child(Nest.Agents.TaskSupervisor, fn ->
      result =
        try do
          Enum.flat_map(spaces, fn %Spaces.Space{id: space_id} ->
            fetch_broken_agents(space_id, user_id)
          end)
        catch
          _, _ -> []
        end

      send(parent, {:lobby_broken_agents_loaded, result})
    end)

    :ok
  end

  @doc false
  defp fetch_broken_agents(space_id, user_id) do
    Agents.list_broken_agents(space_id)
    |> Enum.filter(fn broken ->
      row_owner = broken_agent_owner(broken)
      row_shared = broken_agent_shared?(broken)

      row_owner == user_id or row_shared
    end)
  rescue
    e ->
      Logger.debug("fetch_broken_agents rescued: #{Exception.message(e)}")
      []
  catch
    kind, reason ->
      Logger.debug("fetch_broken_agents caught #{kind}: #{inspect(reason)}")
      []
  end

  defp broken_agent_owner(%{created_by_user_id: id}), do: id
  defp broken_agent_owner(_), do: nil

  defp broken_agent_shared?(%{shared: shared}), do: shared == true
  defp broken_agent_shared?(_), do: false

  defp broadcast_space_archived(socket, space_id),
    do: broadcast_to_user(socket, :space_archived, %{"space_id" => space_id})

  defp broadcast_space_unarchived(socket, space_id),
    do: broadcast_to_user(socket, :space_unarchived, %{"space_id" => space_id})

  # Announce a space-set change on the per-user topic (#41). Every lobby
  # channel of this user is subscribed, so all of their sessions hear it and
  # no other user does — the pre-#41 `broadcast(socket, …)` went to the shared
  # `"lobby"` topic, which every connected user is on.
  #
  # Public for `NestWeb.LobbyChannel.SpaceForms`, which announces a created or
  # edited space through it.
  @doc false
  def broadcast_to_user(socket, tag, payload) do
    Phoenix.PubSub.broadcast(
      Nest.PubSub,
      Spaces.user_topic(socket.assigns.user_id),
      {tag, payload}
    )
  end

  @doc false
  # Public for `AgentEdit`, which announces an agent edit on the space topic
  # through the same `Broadcasts` call every other site uses.
  def broadcast_agent_updated(space_id, payload),
    do: Broadcasts.agent_updated(space_id, payload)

  defp do_change_model(space_id, name, model_params, socket) do
    case Agents.change_model(space_id, name, build_model_map(model_params)) do
      :ok ->
        Broadcasts.agent_updated(space_id, %{
          "name" => name,
          "model" => model_params,
          "space_id" => space_id
        })

        {:reply, {:ok, %{}}, socket}

      {:error, reason} ->
        {:reply, AgentErrors.change_model_payload(name, reason), socket}
    end
  end

  # The model map a client's model params become. Public for
  # `NestWeb.LobbyChannel.SpaceForms`: a create and an agent edit send the same
  # shape, so there is one builder rather than two copies.
  @doc false
  def build_model_map(model_params) do
    %{
      name: model_params["name"] || model_params[:name],
      provider: model_params["provider"] || model_params[:provider],
      thinking_level: model_params["thinking_level"] || model_params[:thinking_level]
    }
  end

  defp public_current_user(%Nest.Accounts.User{} = user) do
    %{
      id: user.id,
      username: user.username,
      is_admin: user.is_admin
    }
  end
end
