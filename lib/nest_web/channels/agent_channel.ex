defmodule NestWeb.AgentChannel do
  @moduledoc """
  Channel for real-time chat with a specific agent.

  Handles joining an agent's chat room, sending and receiving messages, and
  streaming responses via deltas, over Phoenix.PubSub.

  Topic format: `"agent:<space_id>:<name>"` (e.g. `"agent:1:clever-raven"`). The
  space_id and name are parsed from the topic on join and are the authoritative
  identity for every backend call.
  """

  use NestWeb, :channel

  require Logger

  alias Nest.Agents
  alias Nest.Agents.Agent.Broadcasts
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Commands
  alias Nest.Messages.Message
  alias Nest.Messages.Streaming
  alias Nest.Sandbox.ShellJobs
  alias Nest.Spaces
  alias NestWeb.AgentChannel.History
  alias NestWeb.AgentChannel.Join
  alias NestWeb.AgentChannel.Pane
  alias NestWeb.AgentChannel.Replies
  alias NestWeb.AgentChannel.ShellLog
  alias NestWeb.AgentChannel.Sync
  alias NestWeb.ErrorPayload
  alias NestWeb.LobbyChannel.Authz

  # The statuses that cannot accept a chat message at all: the machine's declared
  # blocked phases, which need an operator action (repair, model change, compaction
  # retry/ack) first. Any other status is the agent's call — a busy agent queues.
  @broken_statuses Machine.blocked_phases()

  @impl true
  def join("agent:" <> rest, _payload, socket) do
    current_user = socket.assigns.current_user

    with {:ok, space_id, name} <- parse_topic(rest),
         :ok <- ensure_space_active(space_id),
         {:ok, agent} <- Agents.get_agent(space_id, name),
         :ok <- Join.authorize(space_id, name, current_user) do
      joined_join(space_id, name, agent, current_user, socket)
    else
      {:error, reason} -> {:error, join_refusal(rest, reason)}
    end
  end

  # The refusal a failed join is answered with. Each reason the `with`
  # chain above can return has its own client-facing spelling; `:archived`
  # is deliberately not "not found" — the row exists but the agent is
  # stopped and out of service, so the client is told to restore it.
  # Anything else is a bug or an unexpected error: log it (naming the
  # topic, so the log says which agent) and report it generically.
  defp join_refusal(_rest, :bad_topic), do: %{"reason" => "bad_topic"}
  defp join_refusal(_rest, :not_found), do: %{"reason" => "agent not found"}
  defp join_refusal(_rest, :archived), do: %{"reason" => "agent_archived"}
  defp join_refusal(_rest, :forbidden), do: %{"reason" => "forbidden"}
  defp join_refusal(_rest, :space_archived), do: %{"reason" => "space_archived"}

  # A workspace `Nest.ConfigFile.error/1` refuses. This is the most common way a
  # user meets the refusal — opening a chat for an agent that is not running in a
  # bad workspace — so it names the file, like every other reply path does.
  defp join_refusal(_rest, {:config_file_not_regular, _path, _type} = reason),
    do: ErrorPayload.from_reason(reason)

  defp join_refusal(rest, reason) do
    Logger.warning("agent:#{rest} channel join failed: #{inspect(reason)}")
    %{"reason" => "agent_unavailable"}
  end

  defp joined_join(space_id, name, agent, current_user, socket) do
    # NOTE: we deliberately do NOT call `Phoenix.PubSub.subscribe/2`
    # here. Phoenix.Channel.Server.init_join/3 already subscribes the
    # channel process to the channel topic on every join. Because
    # Phoenix.PubSub does not deduplicate subscriptions, an explicit
    # subscribe here would register this process a SECOND time and
    # every broadcast (e.g. `chat:delta`) would be delivered twice —
    # doubling streamed deltas. Let Phoenix own the subscription.
    send(self(), {:after_join, agent})

    # The pane (issues #119/#120) is the *space's*, so this is a second
    # subscription on a topic of its own — not the channel topic, which Phoenix
    # has already subscribed this process to (and which it must not subscribe
    # twice, or every frame would arrive twice), and not the space topic the
    # lobby uses. `Pane.sync` is the resync frame for a client that missed one.
    #
    # Owner-only, and the join is where it is decided: `Join.authorize/3` above
    # admits a `shared` agent's guest, and the pane belongs to the space rather
    # than to that agent — see `NestWeb.AgentChannel.Pane`'s moduledoc. A guest
    # therefore never subscribes, and every pane handler refuses.
    if match?({:ok, :owner}, Authz.authorize_space_owner(space_id, current_user)) do
      Phoenix.PubSub.subscribe(Nest.PubSub, Broadcasts.pane_topic(space_id))
    end

    socket =
      socket
      |> assign(:space_id, space_id)
      |> assign(:name, name)
      |> assign(:current_user, current_user)

    {:ok, socket}
  end

  # `agent:<space_id>:<name>` — split on the first two
  # colons. A name with a colon would be unusual, but the
  # DB schema allows it; we keep the parse tolerant so
  # names like `dm:1` round-trip correctly.
  defp parse_topic(rest) do
    case String.split(rest, ":", parts: 2) do
      [space_id_str, name] ->
        case Integer.parse(space_id_str) do
          {space_id, ""} -> {:ok, space_id, name}
          _ -> {:error, :bad_topic}
        end

      _ ->
        {:error, :bad_topic}
    end
  end

  # An archived space cannot be joined for chat. Even an owner
  # must inspect it from the archived-spaces view rather than
  # talk to its agents, which are stopped on archive. A space
  # with no row at all falls through to the `get_agent` path,
  # which surfaces the normal `:not_found`.
  defp ensure_space_active(space_id) do
    case Spaces.get_space(space_id) do
      %Nest.Spaces.Space{archived: true} -> {:error, :space_archived}
      _ -> :ok
    end
  end

  @impl true
  def handle_info({:after_join, agent}, socket) do
    push(socket, "init", build_init_payload(agent))
    {:noreply, socket}
  end

  # When a running turn processes a `chat:stop`, the Agent's
  # `{:stop, channel}` transition (run by `Turn.Executor`) acks this
  # channel (the pid that initiated the stop) with a bare `:stopped`.
  # Nothing needs forwarding: the `chat:stop` handler already replied `:ok`, and the
  # client's "Stopping…" state is cleared by the Agent's subsequent
  # `chat:status: idle` broadcast. We just must not crash on it.
  @impl true
  def handle_info(:stopped, socket), do: {:noreply, socket}

  # Handle chat messages from PubSub (broadcast by Agent)
  @impl true
  def handle_info({:chat_message, message}, socket) do
    push(socket, "chat:message", Message.to_json(message))

    {:noreply, socket}
  end

  # Handle streaming delta from PubSub (broadcast by Agent)
  @impl true
  def handle_info({:chat_delta, delta}, socket) do
    push(socket, "chat:delta", %{
      "index" => delta.index,
      "content" => delta.content,
      "charsStart" => delta.chars_start,
      "charsEnd" => delta.chars_end,
      "partType" => delta.part_type,
      # Tool-use fields. They are always on the frame — the
      # client switches on `partType`, and a stable key set is
      # one fewer thing for it to branch on — but they are
      # `null` outside `part_type: :tool_use_start` /
      # `:tool_use_delta`, so the hot text/thinking path
      # carries no tool data.
      "toolCallId" => delta[:tool_call_id],
      "toolCallName" => delta[:tool_call_name],
      "toolCallBlockIndex" => delta[:tool_call_block_index]
    })

    {:noreply, socket}
  end

  # Handle errors from PubSub (broadcast by Agent)
  @impl true
  def handle_info({:chat_error, error}, socket) do
    # Every marker on the frame is forwarded, not just the text: the client
    # routes on them — a compaction failure to its own banner, a provider
    # failure to the turn's banner with Retry/Dismiss, anything else to the
    # connection error. Dropping one silently turns a *turn* failure into a
    # "Connection failed" banner, which is exactly what had happened to
    # `compactionError` before this: the marker never left this function.
    push(socket, "chat:error", %{
      "index" => error.index,
      "content" => error.content,
      "compactionError" => Map.get(error, :compactionError) == true,
      "turnError" => Map.get(error, :turnError) == true
    })

    {:noreply, socket}
  end

  # Handle status changes from PubSub (broadcast by Agent)
  @impl true
  def handle_info({:chat_status, status_payload}, socket) do
    push(socket, "chat:status", status_payload)
    {:noreply, socket}
  end

  # Handle a `chat:compaction` event from PubSub (broadcast
  # by `Broadcasts.compaction/2` after a successful
  # `record_compaction` DB write). The payload carries the
  # marker only; the JS side uses it to render the compaction
  # divider and re-fetches the archive projections it shows.
  @impl true
  def handle_info({:chat_compaction, payload}, socket) do
    push(socket, "chat:compaction", payload)
    {:noreply, socket}
  end

  # Handle a `chat:compaction-loop` event from PubSub (broadcast
  # by `Broadcasts.compaction_loop/3` when the loop-breaker
  # trips). The JS side stores the text via `setCompactionLoop`
  # so the StatusBanner renders the OK button.
  @impl true
  def handle_info({:chat_compaction_loop, payload}, socket) do
    push(socket, "chat:compaction-loop", payload)
    {:noreply, socket}
  end

  # Handle notifications from PubSub (broadcast by Agent)
  @impl true
  def handle_info({:chat_notification, payload}, socket) do
    push(socket, "chat:notification", payload)

    {:noreply, socket}
  end

  # Handle a background shell-job update from PubSub (broadcast by
  # `Nest.Sandbox.ShellJobs` on start, exit, kill, and when the agent that
  # owns the jobs goes away). The payload is the agent's full current job
  # list.
  @impl true
  def handle_info({:shell_jobs, payload}, socket) do
    push(socket, "shell:jobs", payload)
    {:noreply, socket}
  end

  # A pane mutation (broadcast by `Nest.Agents.Agent.Pane`). The frame is a
  # notification, not a payload: the TODO half is per viewer, so the push is
  # built here for the agent whose page this socket is on — one atomic read, so
  # the decisions and the `seq` agree. See `NestWeb.AgentChannel.Pane`.
  @impl true
  def handle_info({:pane_changed, _space_id}, socket) do
    push(socket, "pane:state", Pane.state(socket))
    {:noreply, socket}
  end

  # Handle an async-inbox delta from PubSub (broadcast by
  # `Nest.Agents.Agent.Inbox` on every queue change). The payload is one
  # incremental frame — `op` is `"append"` or `"remove"`, with
  # `count` and `inboxSeq` — never the whole list (issue #27); a client that
  # finds a gap in `inboxSeq` re-requests the full list over the `chat:inbox`
  # push, whose reply is the `op: "replace"` frame.
  @impl true
  def handle_info({:chat_inbox, payload}, socket) do
    push(socket, "chat:inbox", payload)
    {:noreply, socket}
  end

  # Handle API log metadata from PubSub (deprecated - now included with messages)
  @impl true
  def handle_info({:api_log, _api_log}, socket) do
    # Deprecated: API logs are now included with messages via apiLogs field
    {:noreply, socket}
  end

  defp build_init_payload(agent) do
    %{
      "name" => agent.name,
      "space_id" => agent.space_id,
      "model" => agent.model,
      "vocation" => agent.vocation,
      "workspace_path" => agent.workspace_path,
      "messageCount" => length(agent.messages),
      "lastCompactionIndex" => agent.last_compaction_index,
      "compactionCount" => agent.compaction_count,
      "status" => to_string(agent.status),
      "sequenceViolations" => agent.sequence_violations,
      "repairCommand" => agent.repair_command,
      "partial" => build_partial_payload(agent.partial),
      "modes" => agent.modes,
      "defaultMode" => agent.default_mode,
      "currentMode" => agent.current_mode,
      "contextLimit" => agent.context_limit,
      "contextLimitSource" => source_to_string(agent.context_limit_source),
      "usage" => agent.usage,
      "inbox" => agent.pending_messages,
      "pendingMessageCount" => agent.pending_message_count,
      # The queue's delta-stream position (issue #27): `inbox` above is the full
      # list as of this sequence, so a client that stores both is in sync with
      # every `chat:inbox` delta that follows. Read from the same snapshot as
      # the list, never recomputed.
      "inboxSeq" => agent.inbox_seq,
      # The reply debt (issue #31 §1.8): always present, `[]` when nothing is owed.
      "owedReplies" => agent.owed_replies,
      # The provider failure the agent is showing, if any (issue #237): the same
      # phase-gated value the status payload carries, so a client that joins
      # while the agent is jammed — or between retries — renders the banner and
      # its Retry/Dismiss buttons without waiting for a frame.
      "lastError" => agent.last_error,
      "retryAttempt" => agent.retry_attempt,
      "retryMax" => agent.retry_max,
      "shellJobs" => ShellJobs.list({agent.space_id, agent.name})
    }
  end

  defp build_partial_payload(nil), do: nil

  defp build_partial_payload(%Streaming.AssistantAccumulator{} = acc) do
    Streaming.to_json_safe(acc)
  end

  # `agent.partial` arrives here already JSON-serialized from
  # `Nest.Agents.Agent.IntrospectionHandler.build_public_info/1`
  # (which runs `Streaming.to_json_safe/1` before returning the
  # info map). Pass through unchanged — running it through
  # `to_json_safe/1` again would error because the `defimpl
  # Jason.Encoder` is only defined for `%AssistantAccumulator{}`,
  # not for plain maps.
  defp build_partial_payload(%{} = payload), do: payload

  # The context_limit_source is an internal atom (`:config`, `:vllm`,
  # etc.) that survives the JSON wire trip as a string. Convert
  # up-front so the test assertions and the frontend payload agree
  # on shape.
  defp source_to_string(nil), do: nil
  defp source_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp source_to_string(other), do: other

  # A human chat message. The status read here is UX only — a nicer error
  # for the statuses that cannot accept a message at all. The authority is
  # the agent's own read in `Callbacks.chat_or_queue/4`, which runs in the
  # agent process, so the check-and-enqueue cannot race. A busy agent
  # (`:streaming`, `:executing_tools`, `:compacting`) queues the message and
  # delivers it at its next turn boundary.
  @impl true
  def handle_in("chat:message", %{"content" => content} = payload, socket)
      when is_binary(content) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name
    mode = Replies.requested_mode(payload)
    sender = socket.assigns.current_user.username

    case Agents.get_info(space_id, name) do
      {:ok, %{status: status}} when status in @broken_statuses ->
        {:reply, {:error, %{"reason" => "agent_status_#{status}"}}, socket}

      {:ok, _agent} ->
        Replies.reply_chat(socket, Agents.chat(space_id, name, content, mode, sender, :composed))

      # Every refusal, spelled for this channel: `:not_found` is `agent_not_found`
      # here and an archived agent has its own code, because its row must not be
      # resurrected to answer. Anything else — a workspace `Nest.ConfigFile.error/1`
      # refuses, say — goes through `NestWeb.ErrorPayload`: a reason carrying a
      # detail term is not `to_string/1`-able, and passing it to one raised inside
      # the channel and left the client with no reply at all.
      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(Replies.chat_message_reason(reason))}, socket}
    end
  end

  # A payload whose `content` is missing or not a string. Without this clause
  # `handle_in/3` has no match and the channel server raises; a map content
  # would instead reach the agent and crash it when the message is built or
  # the queue is combined.
  def handle_in("chat:message", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_content"}}, socket}
  end

  @impl true
  def handle_in("change_model", %{"model" => model_params}, socket)
      when is_map(model_params) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name

    case Agents.change_model(space_id, name, build_model_map(model_params)) do
      :ok ->
        {:reply, {:ok, %{}}, socket}

      {:error, :agent_busy} ->
        {:reply, {:error, %{"reason" => "agent_busy"}}, socket}

      {:error, {:invalid_model, _reason}} ->
        {:reply, {:error, %{"reason" => "invalid_model"}}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{"reason" => "agent_not_found"}}, socket}

      {:error, reason} ->
        Logger.warning("change_model failed on agent:#{space_id}:#{name}: #{inspect(reason)}")

        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  def handle_in("change_model", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_payload"}}, socket}
  end

  # Restart the agent so it re-reads the DB after an offline
  # `mix nest.repair_messages` run. The next `init` push carries the
  # new status: `idle` when the repair worked, `needs_repair` otherwise.
  @impl true
  def handle_in("reload_agent", _payload, socket) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name

    case Agents.reload_agent(space_id, name) do
      {:ok, _name} -> {:reply, {:ok, %{}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{"reason" => "agent_not_found"}}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  @impl true
  def handle_in("chat:retry-compaction", _payload, socket) do
    Agents.retry_compaction(socket.assigns.space_id, socket.assigns.name)
    |> Replies.reply_control(socket)
  end

  # The jammed provider call's two answers (issue #237). Retry re-sends the same
  # request; Dismiss closes the turn and returns to idle. The agent is the
  # disposition authority for both — it refuses with `agent_status_<status>`
  # unless it is actually jammed — so neither handler decides anything here.
  @impl true
  def handle_in("chat:retry", _payload, socket) do
    Agents.retry_llm(socket.assigns.space_id, socket.assigns.name)
    |> Replies.reply_control(socket)
  end

  @impl true
  def handle_in("chat:dismiss-error", _payload, socket) do
    Agents.dismiss_llm_error(socket.assigns.space_id, socket.assigns.name)
    |> Replies.reply_control(socket)
  end

  # A slash command. A draft whose trimmed text starts with `/` is a command, and
  # the browser forwards it verbatim: it does not decide what a submission means
  # and it never falls back to sending one as chat text, so the command set, the
  # parsing and every refusal are here and in `Nest.Agents.Commands`. A refusal
  # is the control plane's — an unknown name, a bare `/`, a malformed payload or
  # an agent that is not idle — and `Replies.reply_control/2` spells it.
  @impl true
  def handle_in("chat:command", %{"text" => text}, socket) when is_binary(text) do
    case Commands.parse(text) do
      {:ok, name, args} ->
        Commands.run(name, args, {socket.assigns.space_id, socket.assigns.name})
        |> Replies.reply_control(socket)

      {:error, reason} ->
        {:reply, {:error, %{"reason" => command_parse_refusal(reason)}}, socket}
    end
  end

  def handle_in("chat:command", _payload, socket) do
    {:reply, {:error, %{"reason" => "invalid_command"}}, socket}
  end

  @impl true
  def handle_in("chat:loop-detected-ok", _payload, socket) do
    Agents.compaction_loop_detected_ok(socket.assigns.space_id, socket.assigns.name)
    |> Replies.reply_control(socket)
  end

  @impl true
  def handle_in("chat:stop", _payload, socket) do
    Agents.stop_chat(socket.assigns.space_id, socket.assigns.name, self())
    |> Replies.reply_control(socket)
  end

  # Fetch the agent's current background shell jobs. The same list is
  # pushed as `shell:jobs` whenever it changes; this lets the UI's
  # "Refresh" action (or a freshly joined/reconnected client) request it
  # on demand.
  @impl true
  def handle_in("shell:list", _payload, socket) do
    jobs = ShellJobs.list({socket.assigns.space_id, socket.assigns.name})
    {:reply, {:ok, %{"jobs" => jobs}}, socket}
  end

  # Kill a background shell job from the UI. Scoped to this agent, so a
  # client can't touch another agent's jobs.
  @impl true
  def handle_in("shell:kill", %{"id" => id}, socket) do
    case ShellJobs.kill({socket.assigns.space_id, socket.assigns.name}, id) do
      :ok -> {:reply, {:ok, %{}}, socket}
      {:error, :not_found} -> {:reply, {:error, %{"reason" => "job_not_found"}}, socket}
    end
  end

  # Fetch a job's captured log output for the UI's log viewer. The reply
  # is bounded to the head of the log; see `NestWeb.AgentChannel.ShellLog`.
  @impl true
  def handle_in("shell:log", %{"id" => id}, socket) do
    case ShellJobs.output({socket.assigns.space_id, socket.assigns.name}, id) do
      {:ok, content} ->
        {:reply, {:ok, %{"content" => ShellLog.bounded(content)}}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{"reason" => "job_not_found"}}, socket}
    end
  end

  # ---- The pane (issues #119/#120) ----
  #
  # The pane is per space: a client joined to any agent in the space sees the
  # same list. The handlers live in `NestWeb.AgentChannel.Pane` so this module
  # stays within its file budget; each replies with the channel's normal
  # `{:ok, ...}` / `{:error, %{"reason" => ...}}` shape.

  @impl true
  def handle_in("pane:sync", _payload, socket), do: Pane.sync(socket)

  @impl true
  def handle_in("decisions:answer", payload, socket), do: Pane.answer(payload, socket)

  @impl true
  def handle_in("decisions:drop", payload, socket), do: Pane.drop(payload, socket)

  @impl true
  def handle_in("decisions:explain", payload, socket), do: Pane.explain(payload, socket)

  @impl true
  def handle_in("chat:status", _payload, socket) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name

    case Agents.get_info(space_id, name) do
      {:ok, agent} ->
        reply = %{
          "name" => agent.name,
          "space_id" => agent.space_id,
          "model" => agent.model,
          "messageCount" => agent.message_count,
          "status" => to_string(agent.status),
          "partial" => build_partial_payload(agent.partial),
          "contextLimit" => agent.context_limit,
          "contextLimitSource" => source_to_string(agent.context_limit_source),
          "currentMode" => agent.current_mode,
          "usage" => agent.usage,
          "pendingMessageCount" => agent.pending_message_count,
          # The reply debt travels here as well as on the status broadcast.
          "owedReplies" => agent.owed_replies,
          # The archive boundary travels on every status reply so a
          # reconnect that missed a `chat:compaction` broadcast can still
          # reconcile the collapsed-history card (see `setAgentConnected`).
          "lastCompactionIndex" => agent.last_compaction_index,
          "compactionCount" => agent.compaction_count
        }

        {:reply, {:ok, reply}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{"reason" => "agent_not_found"}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  # Soft cap on one chat:sync reply. Always sends at least one message if
  # any remain.
  #
  # This is deliberately large. The **batch count** is the dominant cost of a
  # cold-cache drain (issue #52): every batch costs the client a frame parse, a
  # merge, a sort and a full re-render of the message list, and costs the
  # server a walk of the active messages. A 500-message / 15 MB active window
  # at 64 kB was ~240 sequential round trips; at 1 MiB it is ~16. The old
  # value was chosen to stay "within the WebSocket frame layer". That layer does
  # bound frames, but only **inbound** ones: `WebSockAdapter.upgrade/4` puts a
  # 10 MB `:max_frame_size` default on every adapter
  # (`deps/websock_adapter/lib/websock_adapter.ex`), Bandit's own default is
  # 8 MB (`deps/bandit/lib/bandit/extractor.ex`), and the value is consulted by
  # the inbound frame parser (`Bandit.Extractor.pop_frame/1`) — the send path
  # (`Bandit.WebSocket.Socket.send_frame/3`) never reads it. A reply this channel
  # pushes is outbound, so this cap is not defending against a transport limit;
  # it bounds one frame's allocation, and the batch count is what it buys.
  @sync_size_limit 1_048_576

  # Fetch the agent's current async inbox (queued `agents-send`
  # messages). This is the **resync** frame (issue #27): the queue itself is
  # published as incremental `chat:inbox` deltas, so a client that missed one
  # (or has just joined) asks for the whole list here and gets it with the
  # `inboxSeq` it was taken at — `op` is `"replace"` so the frame is
  # self-describing. `count` is the same list's length.
  @impl true
  def handle_in("chat:inbox", _payload, socket) do
    case Agents.get_info(socket.assigns.space_id, socket.assigns.name) do
      {:ok, agent} ->
        {:reply,
         {:ok,
          %{
            "op" => "replace",
            "messages" => agent.pending_messages,
            "count" => agent.pending_message_count,
            "inboxSeq" => agent.inbox_seq
          }}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{"reason" => "agent_not_found"}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  @impl true
  def handle_in("chat:sync", %{"lastIndex" => last_index}, socket) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name

    case Agents.get_agent_sync(space_id, name) do
      {:ok, agent} ->
        {reply_messages, _bytes} =
          agent.messages
          |> Enum.filter(&index_gt?(&1, last_index))
          |> Sync.take(@sync_size_limit)

        partial = partial_payload(agent.partial, last_index)

        reply = %{
          "messages" => reply_messages,
          "partial" => partial,
          "status" => to_string(agent.status),
          "messageCount" => agent.message_count
        }

        {:reply, {:ok, reply}, socket}

      {:error, :not_found} ->
        {:reply, {:error, %{"reason" => "agent_not_found"}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  @impl true
  def handle_in("chat:api-logs", %{"index" => index}, socket) do
    space_id = socket.assigns.space_id
    name = socket.assigns.name

    case Agents.get_api_logs(space_id, name, index) do
      {:ok, api_logs} ->
        {:reply, {:ok, %{"apiLogs" => api_logs}}, socket}

      {:error, reason} ->
        {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  # A page of the agent's archived (pre-compaction) history — a pure
  # DB read, never part of the join payload. See
  # `NestWeb.AgentChannel.History`.
  @impl true
  def handle_in("chat:history", payload, socket) do
    case History.page(socket.assigns.space_id, socket.assigns.name, payload) do
      {:ok, reply} -> {:reply, {:ok, reply}, socket}
      {:error, reason} -> {:reply, {:error, ErrorPayload.from_reason(reason)}, socket}
    end
  end

  # Filter helper for `chat:sync`: keep only messages whose
  # `index` is greater than `last_index`. The `chat_state.messages`
  # list holds `{role, %{index: idx, ...}}` tuples (compaction
  # markers and other non-indexed entries are ignored).
  defp index_gt?({_, %{index: idx}}, last_index), do: idx > last_index
  defp index_gt?(_, _), do: false

  # A command's text that does not parse. The two spellings are the client's
  # contract: `empty_command` is a `/` with no name after it (a typo the user can
  # see and fix), `invalid_command` is a payload that is not command text at all.
  defp command_parse_refusal(:empty), do: "empty_command"
  defp command_parse_refusal(:not_a_command), do: "invalid_command"

  # Build the partial-message payload if the partial is past
  # the client's last seen index; otherwise return nil.
  #
  # `agent.partial` is the already-serialized `Streaming.to_json/1`
  # map, so its keys are strings (`%{"index" => idx}`), not atoms.
  # Matching on `%{index: idx}` here silently failed, so `chat:sync`
  # always replied `partial: nil`; the client then cleared its
  # streaming state on every sync, which turned a delta gap into an
  # endless sync loop (each reply re-created the gap).
  defp partial_payload(%{"index" => idx} = partial, last_index) when idx > last_index do
    build_partial_payload(partial)
  end

  defp partial_payload(_, _), do: nil

  # Build the model map accepted by `Agents.change_model/3`, preserving
  # the thinking level alongside name/provider.
  defp build_model_map(model_params) do
    %{
      name: model_params["name"] || model_params[:name],
      provider: model_params["provider"] || model_params[:provider],
      thinking_level: model_params["thinking_level"] || model_params[:thinking_level]
    }
  end
end
