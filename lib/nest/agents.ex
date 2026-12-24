defmodule Nest.Agents do
  @moduledoc """
  Public API for agent management.

  This module provides a high-level interface for creating, managing, and
  interacting with agents. Agent names are unique within a space, and the
  identity tuple `{space_id, name}` is carried positionally through every
  public function — it never lives in `opts`.
  """

  alias Nest.Address
  alias Nest.Agents.{Agent, Registry, Supervisor}
  alias Nest.Agents.PersistedAgent
  alias Nest.Agents.Visibility
  alias Nest.ChatModel
  alias Nest.Notes
  alias Nest.Persistence
  alias Nest.Vocations

  @doc """
  Creates a new agent with the given model in `space_id`.

  ## Parameters

  * `space_id` — the id of the space the agent belongs to (required)
  * `model` — a map with `:name` and optionally `:provider`
  * `opts` — additional parameters:
    * `:name` — explicit agent name (default: auto-generated)
    * `:vocation_id` — id of the vocation to use
  * `:mode` — the mode the agent starts in (`Nest.Modes`); defaults to the
    space's blueprint `default_mode` (`Agent.PreSpawn`)
  * `:created_by_user_id` — the owning user
  * `:shared` — visibility flag (default `false`)
  * `:parent_id` — integer `agents.id` of the spawning agent
  * `:parent_name` — readable name of the spawning agent
  * `:depth` — tree depth (default 0); children get `parent + 1`
  * `:max_tool_calls` — per-agent tool-call cap override (`nil` = inherit)

  The attrs map that reaches `Agent.Init` honours the internal, test-only
  `:context_limit_lookup` key (a `(provider, model) -> {source, limit} | nil`
  fun overriding the context-limit cache tier); it is not exposed through
  `opts`.

  ## Returns

  * `{:ok, name}` — agent created successfully with readable name
  * `{:error, reason}` — failed to create agent
  """
  @spec create_agent(integer(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def create_agent(space_id, model, opts \\ []) when is_integer(space_id) and is_map(model) do
    attrs = new_agent_attrs(space_id, model, opts)

    # `pre_spawn` renders the system prompt from the loaded `vocation`
    # struct (it needs the struct, not just the id) so the initial
    # system message row is persisted at index 0. Without this, root
    # agents were created with no system message in the DB — the
    # "hd(messages) is always a system message" invariant was broken.
    attrs = Persistence.build_agent_attrs(attrs)

    with :ok <- Nest.Sandbox.workspace_error(attrs.workspace_path),
         {:ok, agent_id} <- Agent.pre_spawn(attrs) do
      start_pre_spawned_agent(attrs, agent_id, space_id)
    end
  end

  # The attrs `create_agent/3` starts from, one `opts` key per line so the
  # caller stays a straight-line pipeline.
  defp new_agent_attrs(space_id, model, opts) do
    %{
      name: name_or_generate(space_id, opts),
      space_id: space_id,
      model: enrich_model(model),
      vocation_id: Keyword.get(opts, :vocation_id),
      mode: Keyword.get(opts, :mode),
      created_by_user_id: Keyword.get(opts, :created_by_user_id),
      shared: Keyword.get(opts, :shared, false),
      parent_id: Keyword.get(opts, :parent_id),
      parent_name: Keyword.get(opts, :parent_name),
      depth: Keyword.get(opts, :depth, 0),
      max_tool_calls: Keyword.get(opts, :max_tool_calls)
    }
  end

  # The row (and its index-0 system message) is in the DB before the process
  # exists, so a start that fails — or raises, e.g. inside
  # `Agent.pre_load_heal/1` — would leave an orphan row that also blocks every
  # retry with the same name (`unique_constraint([:space_id, :name])`).
  # `start_pre_spawned/3` rolls that row back, by `agent_id`.
  defp start_pre_spawned_agent(attrs, agent_id, space_id) do
    Supervisor.start_pre_spawned(attrs, agent_id, fn ->
      Supervisor.fetch_or_start_agent(space_id, attrs)
    end)
  end

  defp name_or_generate(space_id, opts) do
    Keyword.get(opts, :name) || Supervisor.generate_unique_name_for_space(space_id)
  end

  # Fill in the provider a caller left off, from the model's identity.
  #
  # The rule is `ChatModel.resolve_provider/1`'s — the same resolution the agent
  # will run on, over the same catalog (discovered models included, which is
  # what a provider added on the Providers page has). A name the catalog serves
  # from several providers resolves to `nil`, so the map is left alone and the
  # agent starts in `:model_missing` with a reason naming them; picking one here
  # would silently run the agent on an endpoint the caller did not choose.
  #
  # The catalog is the *last completed scan's* answer. A create that lands while
  # a scan is in flight therefore sees a catalog that may be missing the provider
  # about to answer, and can pin a provider a completed scan would have called
  # ambiguous. That window is the scan's deadline, it only affects a caller that
  # sends a bare name, and the pin is the provider the agent would have resolved
  # to microseconds later anyway — the row and the running agent agree, which is
  # what this function is for.
  defp enrich_model(model) when is_map(model) do
    if ChatModel.model_provider(model) == nil do
      case ChatModel.resolve_provider(model) do
        nil -> model
        provider -> put_provider(model, provider)
      end
    else
      model
    end
  end

  defp enrich_model(model), do: model

  # The key spelling the map already uses: a map carrying both `:provider` and
  # `"provider"` would encode to a JSON object with a duplicate member, and a
  # map read back through the jsonb column is string-keyed.
  defp put_provider(model, provider) do
    key = if Map.has_key?(model, :name), do: :provider, else: "provider"
    Map.put(model, key, provider)
  end

  @doc """
  Gets the public info of an agent by its `{space_id, name}`.
  """
  @spec get_info(integer(), String.t()) ::
          {:ok, map()}
          | {:error, :not_found | {:config_file_not_regular, String.t(), atom()}}
  def get_info(space_id, name) do
    with_agent(space_id, name, &{:ok, Agent.get_public_info(&1)})
  end

  # Resolve `{space_id, name}` to a pid and call `fun` on it, reporting a process
  # that goes away underneath the call as `{:error, :not_found}`.
  #
  # `Supervisor.get_agent/2`'s liveness check is a TOCTOU — it reads the Registry
  # and then `Process.alive?/1` — so an agent stopped between the two is handed
  # back as a pid that is already doomed. That is the normal case, not a corner
  # one: the agent traps exits, so `Supervisor.stop_agent/2` only *queues* its
  # `:shutdown` for the agent to handle when it next runs, and `Agent.set_model/2`
  # and `Agent.edit_agent/2` call with `:infinity`. A caller that wins the race
  # therefore waits for the death and then takes an exit; from a channel's
  # `handle_in` that is a dead socket and no reply at all, which is the one
  # outcome the lobby's refusal tests exist to rule out. So every call this
  # context makes into an agent process goes through here.
  defp with_agent(space_id, name, fun) do
    case Supervisor.get_agent(space_id, name) do
      {:ok, pid} ->
        try do
          fun.(pid)
        catch
          # The reason is deliberately dropped, not swallowed: the agent's own
          # process logs its crash, so nothing is silent system-wide, and a caller
          # that reaches this arm has a `{space_id, name}` and no live process
          # behind it — which is what `:not_found` says. Logging here instead
          # would print from every test that exercises the window.
          :exit, _ -> {:error, :not_found}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Gets the full agent state by its `{space_id, name}`.
  """
  @spec get_agent(integer(), String.t()) ::
          {:ok, map()} | {:error, :not_found | term()}
  def get_agent(space_id, name) do
    with_agent(space_id, name, &build_agent_data/1)
  end

  defp build_agent_data(pid) do
    info = Agent.get_public_info(pid)
    messages = Agent.get_messages(pid)
    vocation = get_vocation_info(info.vocation_id)

    agent = %{
      name: info.name,
      space_id: info.space_id,
      model: info.model,
      workspace_path: info.workspace_path,
      vocation: vocation,
      messages: messages,
      last_compaction_index: info.last_compaction_index,
      compaction_count: info.compaction_count,
      status: info.status,
      partial: info.partial,
      modes: info.modes,
      default_mode: info.default_mode,
      current_mode: info.current_mode,
      context_limit: info.context_limit,
      context_limit_source: info.context_limit_source,
      usage: info.usage,
      sequence_violations: info.sequence_violations,
      repair_command: info.repair_command,
      vocation_slug: info.vocation_slug,
      pending_messages: info.pending_messages,
      pending_message_count: info.pending_message_count,
      inbox_seq: info.inbox_seq,
      owed_replies: info.owed_replies,
      last_error: info.last_error,
      retry_attempt: info.retry_attempt,
      retry_max: info.retry_max,
      max_tool_calls: info.max_tool_calls,
      max_tool_calls_effective: info.max_tool_calls_effective
    }

    {:ok, agent}
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @doc """
  Lightweight agent lookup for channel sync replies.

  Unlike `get_agent/2`, this does NOT resolve the vocation from
  the database and does NOT fetch history — `chat:sync` uses
  neither. A client that falls into a sync loop would otherwise
  turn every frame into a `vocations` round-trip.
  """
  @spec get_agent_sync(integer(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_agent_sync(space_id, name) do
    with_agent(space_id, name, fn pid ->
      info = Agent.get_public_info(pid)
      {:ok, Map.put(info, :messages, Agent.get_messages(pid))}
    end)
  end

  @doc """
  Fetch API logs for a specific message by index. Returns the
  response logs for assistant and system messages (persisted),
  or rebuilds request logs for user and tool messages on demand
  from the agent's active message list.

  An index in the archived (pre-compaction) slice answers
  `{:error, :archived}`: that request log would have to be rebuilt from
  rows the process does not hold, and the archive is not a request.
  """
  @spec get_api_logs(integer(), String.t(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def get_api_logs(space_id, name, index) do
    with_agent(space_id, name, fn pid -> Agent.get_api_logs(pid, index) end)
  end

  defp get_vocation_info(nil), do: nil

  defp get_vocation_info(vocation_id) do
    case Vocations.get_vocation(vocation_id) do
      nil -> nil
      v -> %{"id" => v.id, "name" => v.name, "slug" => v.slug}
    end
  end

  @doc """
  Lists all running agent names in `space_id`.
  """
  @spec list_agents_for_space(integer()) :: list(String.t())
  def list_agents_for_space(space_id) do
    Registry.list_for_space(space_id)
  end

  @doc """
  Lists public info for all non-archived agents in `space_id`,
  whether or not they currently have a live process.

  Merges the registry-resident agents with the persisted rows
  (de-duplicated by name), so an agent whose BEAM pid is down is
  still listed.
  """
  @spec list_agents_info_for_space(integer()) :: list(map())
  def list_agents_info_for_space(space_id) do
    Visibility.list_non_archived_agents_for_space(space_id)
  end

  @doc """
  Lists public info for the agents in `space_id` that the given
  user is allowed to see.
  """
  @spec list_visible_agents_for(integer(), integer()) :: list(map())
  def list_visible_agents_for(space_id, user_id) do
    Visibility.list_visible_agents_for(space_id, user_id)
  end

  @doc """
  Lists public info for the *archived* agents in `space_id` that
  the given user is allowed to see. Same wire shape as
  `list_visible_agents_for/2`, plus `archived: true`.
  """
  @spec list_archived_agents_for(integer(), integer()) :: list(map())
  def list_archived_agents_for(space_id, user_id) do
    Visibility.list_archived_agents_for(space_id, user_id)
  end

  @doc """
  Lists public info for *every* archived agent in `space_id`, with
  no per-user filter (the `agents-list-archived` tool's read).
  """
  @spec list_archived_agents_for_space(integer()) :: list(map())
  def list_archived_agents_for_space(space_id) do
    Visibility.list_archived_agents_for_space(space_id)
  end

  @doc """
  Clone an agent as it was at message `index`: a new agent in `space_id` that
  shares the parent's sequence up to and including that message, and owns no
  messages of its own.

  The clone is the same agent whether or not the parent has compacted since
  `index` — its boundary is the highest compaction marker at or below `index`,
  not the parent's current one (`Nest.Agents.Agent.ManualFork`). It is a child
  in the tree (so archiving the parent archives it) and it is *not* tracked as an
  outstanding query: the human asked for it, not the parent's model, so the
  parent has nothing to wait for.

  `index` is checked against the parent's own sequence: one that is negative or
  past its last message is `{:error, :index_not_found}`, and nothing is created.
  """
  @spec clone_agent(integer(), String.t(), integer()) :: {:ok, String.t()} | {:error, term()}
  def clone_agent(space_id, name, index) when is_integer(index) do
    # The existing spawn call, not a new one: the agent is the only process that
    # holds the sequence a fork is derived from, and this is the call that already
    # carries a clone request into it. `query` is empty because nothing is being
    # asked of the clone — that is also what keeps it out of the children machine.
    opts = %{clone_context: true, fork_at: index, query: ""}

    with_agent(space_id, name, fn pid ->
      GenServer.call(pid, {:spawn_agent_request, self(), opts}, Agent.spawn_request_timeout())
    end)
  end

  @doc """
  Stops an agent in `space_id` and marks it archived — along with every
  descendant — so it leaves the active list and stops appearing to `agents-list`.

  The scratch directory goes with the process: a stop removes `/tmp/<name>/`
  (`Nest.Agents.Agent.Shutdown`), so archiving an agent destroys whatever it
  left there. That is why the UI asks first. `unarchive_agent/2` brings the rows
  back — the directory is made again the next time the agent runs, empty.

  The agent is stopped whether or not it was running, and the rows are marked
  either way, so this is `:ok` for a stopped agent too. Returns
  `{:error, :not_found}` when no row exists.
  """
  @spec archive_agent(integer(), String.t()) :: :ok | {:error, :not_found}
  def archive_agent(space_id, name) do
    Supervisor.archive_agent(space_id, name)
  end

  @doc """
  Restores an archived agent in `space_id` (and its whole archived
  subtree) to the active list: clears the rows' `archived` flag and
  broadcasts `agent:unarchived` for each restored agent on the space's
  topic. The agents are rehydrated on demand, not eagerly restarted.
  Restoring an already-active agent is a no-op; restoring a child whose
  parent is still archived is refused with
  `{:error, {:parent_archived, parent_name}}`.
  """
  @spec unarchive_agent(integer(), String.t()) :: :ok | {:error, term()}
  def unarchive_agent(space_id, name) do
    Supervisor.unarchive_agent(space_id, name)
  end

  @doc """
  Gets the messages for an agent by its `{space_id, name}`.
  """
  @spec get_messages(integer(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def get_messages(space_id, name) do
    with_agent(space_id, name, fn pid -> {:ok, Agent.get_messages(pid)} end)
  end

  @doc """
  Sends a chat message to an agent in `space_id`.

  `sender` identifies the human behind the message (the channel passes the
  socket's username); the agent records it on a queued inbox entry when it
  is busy. `mode` is the human's requested mode.

  `human?` says whether the content is the human's own words. It has exactly
  two production callers: the per-agent chat channel
  (`NestWeb.AgentChannel`'s `chat:message` handler) passes `true`, and
  `SubAgent.handle_spawn_request/3` passes `false` for an `agents-spawn`
  `query` kickoff. Only a human message is tagged `origin: "human"` for the
  Ctrl/Cmd+Up recall list.
  """
  @spec chat(integer(), String.t(), String.t(), String.t() | nil, String.t() | nil, boolean()) ::
          :ok | {:error, term()}
  def chat(space_id, name, content, mode \\ nil, sender \\ nil, source \\ false) do
    with_agent(space_id, name, fn pid ->
      Agent.chat(pid, content, mode, sender, source)
      :ok
    end)
  end

  @doc """
  Asynchronously deliver `content` from `from_name` to the addressee `target`
  (`agents-send` and `agents-query`, and the space page's composer).

  `target` is an **address** (`Nest.Address`): a bare name is an agent's, and
  `@<username>` is a human's. The two take different paths because they are
  different things:

    * an **agent** has a process — `Supervisor.get_agent/2` loads it and
      `Agent.deliver_note/5` hands the note to its inbox, exactly as before;
    * a **human** has none. A note to one is a row in `user_notes` and a frame
      (`Nest.Notes.deliver/5`); there is no process to call, no inbox to drain
      and no transcript to append to, so the disposition is `:delivered` — a
      human is never busy.

  `from_name` is an address too, and the sigil is what says a *human* sent it:
  `"@nat"` persists `from_kind: :user` and rides the delivered entry's sender as
  `"@nat"`, which is what the recipient's reply obligation is keyed on and what
  its header states. A human's note to an agent is written **twice**, for two
  readers: the row the human's feed reads, and the message the model reads.

  `kind` is the entry's provenance (`Nest.Agents.Agent.Inbox.t:kind/0`) and
  decides only how the target renders the entry — a `:query` also obliges the
  target to answer it. It is carried positionally, like the identity tuple.

  Returns `{:ok, :delivered}` when the target was idle and a turn started (or
  the target was a human, who has no turn to start), `{:ok, :queued}` when an
  agent was busy, or `{:error, reason}` when the target is missing or in a
  broken state.
  """
  @spec send_note(
          integer(),
          String.t(),
          String.t(),
          String.t(),
          Agent.Inbox.kind(),
          String.t() | nil
        ) ::
          {:ok, :delivered | :queued} | {:error, term()}
  def send_note(space_id, from_name, target, content, kind \\ :agent, mode \\ nil) do
    from = Address.parse(from_name)

    case Address.parse(target) do
      {:user, _username} = to -> note_to_user(space_id, from, to, content, kind)
      {:agent, name} -> deliver_to_agent(space_id, from, name, content, kind, mode)
    end
  end

  # A human target: one row and one frame. `:delivered` is the honest
  # disposition — there is no process that could be busy and no queue to wait
  # in.
  defp note_to_user(space_id, from, to, content, kind) do
    case Notes.deliver(space_id, from, to, content, note_kind(kind)) do
      {:ok, _note} -> {:ok, :delivered}
      {:error, reason} -> {:error, reason}
    end
  end

  # An agent target. The note is recorded and then delivered, so a target that
  # does not exist writes nothing — nothing was sent, so there is nothing to
  # remember. `answered_at` is marked only after a delivery that actually
  # happened, because a note that never arrived answered nothing.
  # The pid is resolved *before* the note is recorded, and `with_agent/3` does not
  # make the pair atomic: a delivery that fails with `{:error, :not_found}` leaves
  # the row written. That is unchanged from before the helper, and a returned
  # error still beats the crash this used to be.
  defp deliver_to_agent(space_id, from, name, content, kind, mode) do
    with_agent(space_id, name, fn pid ->
      with :ok <- record_human_note(space_id, from, name, content, kind),
           {:ok, disposition} <-
             Agent.deliver_note(pid, Address.format(from), content, kind, mode) do
        mark_answered(space_id, from, name)
        {:ok, disposition}
      end
    end)
  end

  # The human's side of a note to an agent: the row the feed reads. Nothing to
  # do for an agent sender — an agent-to-agent note is the inbox's, and a copy
  # in `user_notes` would be a second spelling of what an agent was told.
  defp record_human_note(space_id, {:user, username}, name, content, kind) do
    case Notes.deliver(space_id, {:user, username}, {:agent, name}, content, note_kind(kind)) do
      {:ok, _note} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_human_note(_space_id, _from, _name, _content, _kind), do: :ok

  defp mark_answered(space_id, {:user, username}, name) do
    Notes.mark_answered(space_id, username, name)
  end

  defp mark_answered(_space_id, _from, _name), do: :ok

  # The note kind a delivery's inbox kind becomes. The two vocabularies answer
  # different questions: an inbox kind says how a *process* renders an entry
  # (`:user` is a human's own words, `:agent` a peer's), while a note's kind says
  # what kind of note it is — `:query` obliges an answer, `:agent` is a plain
  # note, `:runtime` is the runtime speaking. A human's words are a plain note;
  # `from_kind` already says a human said them.
  defp note_kind(:query), do: :query
  defp note_kind(:runtime), do: :runtime
  defp note_kind(_plain), do: :agent

  @doc """
  The sentence a tool reports for a `target` that resolved to nobody.

  Two possibilities, and the sentence names both: a bare name is an agent's and
  an address is a human's, and the sigil is the only thing that tells them
  apart. So a bare name that matches no agent says so **and**, when a human of
  that name exists, points at `@name`; an address that names no user does the
  mirror image.

  The hint appears only when the other end actually exists, and it is resolved
  the way an address is: a human is any user with that username
  (`Nest.Accounts.get_user_by_username/1`), an agent is a row in **this** space.
  A suggestion that named somebody the address could not reach would be a second
  wrong answer.
  """
  @spec target_error(integer(), String.t()) :: String.t()
  def target_error(space_id, target) do
    case Address.parse(target) do
      {:user, username} -> human_error(space_id, username)
      {:agent, name} -> agent_error(space_id, name)
    end
  end

  defp agent_error(_space_id, name) do
    base = "Agent #{name} not found in this space."

    if Notes.human?(name),
      do: base <> " Did you mean the human #{Address.format({:user, name})}?",
      else: base
  end

  defp human_error(_space_id, "") do
    "An address is `@` followed by a username; `@` alone names nobody."
  end

  defp human_error(space_id, username) do
    base = "No human #{Address.format({:user, username})}."

    if agent_exists?(space_id, username),
      do: base <> " Did you mean the agent #{username}?",
      else: base
  end

  # A row read, not `Supervisor.get_agent/2`: this only decides whether to
  # suggest the other address, and a refusal must never load (and start) the
  # agent it is refusing about.
  defp agent_exists?(space_id, name) do
    match?({:ok, _row}, Persistence.fetch_agent(space_id, name))
  end

  @doc """
  Signal the in-flight chat task on the named agent to stop.
  """
  @spec stop_chat(integer(), String.t(), pid()) :: :ok | {:error, term()}
  def stop_chat(space_id, name, from) do
    with_agent(space_id, name, fn pid ->
      Agent.stop_chat(pid, from)
      :ok
    end)
  end

  @doc """
  Retry a compaction that previously failed.
  """
  @spec retry_compaction(integer(), String.t()) :: :ok | {:error, term()}
  def retry_compaction(space_id, name) do
    with_agent(space_id, name, &Agent.retry_compaction/1)
  end

  @doc "Retry a jammed provider call (issue #237)."
  @spec retry_llm(integer(), String.t()) :: :ok | {:error, term()}
  def retry_llm(space_id, name), do: with_agent(space_id, name, &Agent.retry_llm/1)

  @doc "Dismiss a jammed provider call (issue #237)."
  @spec dismiss_llm_error(integer(), String.t()) :: :ok | {:error, term()}
  def dismiss_llm_error(space_id, name),
    do: with_agent(space_id, name, &Agent.dismiss_llm_error/1)

  @doc """
  Stage a compaction now for the named agent (the user's `/compact <focus>`).

  `focus` is the optional operator guidance for the summary (`nil` when the
  command had no args). Only valid while the agent is `:idle`; any other
  status returns `{:error, {:not_idle, status}}`. The Agent is the authority
  on the status check (no channel-side pre-check).
  """
  @spec compact(integer(), String.t(), String.t() | nil) ::
          :ok | {:error, term()}
  def compact(space_id, name, focus) do
    with_agent(space_id, name, &Agent.compact(&1, focus))
  end

  @doc """
  Acknowledge a `:compaction_loop_detected` status.
  """
  @spec compaction_loop_detected_ok(integer(), String.t()) :: :ok | {:error, term()}
  def compaction_loop_detected_ok(space_id, name) do
    with_agent(space_id, name, &Agent.compaction_loop_detected_ok/1)
  end

  @doc """
  Change an agent's persisted `model` and resolved LLM client.
  """
  @spec change_model(integer(), String.t(), map()) :: :ok | {:error, term()}
  def change_model(space_id, name, new_model) when is_map(new_model) do
    with_agent(space_id, name, &Agent.set_model(&1, new_model))
  end

  @doc """
  Stop and restart an agent so it re-reads its persisted messages.

  Used after an offline `mix nest.repair_messages` run: the running
  process still holds the pre-repair sequence, so the operator (or
  the UI's repair banner) reloads it. The next `init/1` re-runs the
  on-load validation, so the agent comes back `:idle` when the
  sequence is now valid and `:needs_repair` otherwise.

  Returns `{:ok, name}` on a successful restart or `{:error, reason}`.
  """
  @spec reload_agent(integer(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def reload_agent(space_id, name) do
    Supervisor.restart_agent(space_id, name)
  end

  @doc """
  Change an agent's model (and thinking level) and, when `opts` names it
  `:max_tool_calls`, its tool-call override (`nil` clears it). The working
  directory is not here: a workspace is a space property
  (`spaces.workspace_path`), so it is edited on the space, not an agent.
  """
  @spec edit_agent(integer(), String.t(), map(), keyword()) :: :ok | {:error, term()}
  def edit_agent(space_id, name, new_model, opts \\ []) when is_map(new_model) do
    with_agent(space_id, name, &Agent.edit_agent(&1, new_model, opts))
  end

  @doc """
  List agents in `space_id` whose persisted `model` no longer
  resolves to a runtime provider.
  """
  @spec list_broken_agents(integer()) :: [map()]
  def list_broken_agents(space_id) when is_integer(space_id) do
    Enum.flat_map(Persistence.fetch_all_agents_for_space(space_id), &maybe_report_broken/1)
  end

  defp maybe_report_broken(%PersistedAgent{
         name: name,
         space_id: space_id,
         model: model,
         created_by_user_id: owner_id,
         shared: shared
       }) do
    cond do
      agent_alive?(space_id, name) ->
        []

      not agent_loadable?(model) ->
        [
          %{
            name: name,
            space_id: space_id,
            model: model,
            created_by_user_id: owner_id,
            shared: shared,
            status: :model_missing
          }
        ]

      true ->
        []
    end
  end

  defp agent_alive?(space_id, name) do
    case Registry.lookup(space_id, name) do
      {:ok, _pid} -> true
      {:error, :not_found} -> false
    end
  end

  defp agent_loadable?(model) do
    case Agent.Config.create_client_config(model) do
      {:ok, _client_config} -> true
      {:error, _reason} -> false
    end
  end
end
