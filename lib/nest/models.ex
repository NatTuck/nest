defmodule Nest.Models do
  @moduledoc """
  **Non-blocking** GenServer that maintains a cached merged view of
  static (`~/.config/nest/config.toml`) and auto-discovered models.

  Per SMELLS.md:20-23, this GenServer does not block for an unknown
  amount of time. All HTTP I/O (auto-discovery queries) runs in a
  separate `Task.Supervisor` worker (`Nest.Models.TaskSupervisor`).
  The GenServer's own mailbox processes only metadata updates.

  ## Refresh

    * `refresh/0` — fire-and-forget cast. Spawns a scan if `:idle`,
      no-ops if `:scanning`. Callers that need fresh data should
      subscribe to the `"models"` PubSub topic.
    * `reload_static/0` — synchronous `config.toml` reload. Fast,
      no HTTP. Broadcasts `{:models_updated, payload}` immediately
      when no scan is running; if a scan is running, its completion
      broadcast reflects the new static_config (the merge uses the
      current state, not the snapshot the scan captured at start).
    * `rescan/0` — the user-triggered path. Reloads `config.toml`
      **without** broadcasting, then starts a scan if idle (joins
      the in-flight scan otherwise) and returns the scan id. A
      rescan emits **one** `{:models_updated, _}`, when its scan
      completes (see "Streaming scans"), and the signal that it is
      finished is the scan's terminal
      `{:models_scan_complete, %{scan_id: id, ...}}` broadcast.

  ## Streaming scans

  A scan queries every auto-models provider concurrently. Each
  provider's result is delivered to the GenServer as it completes and
  merged into the scan's accumulator, and **one**
  `{:models_updated, payload}` is broadcast when the scan completes —
  the last provider answering, or the deadline firing with providers
  still pending. The accumulator is the whole catalog, so a
  per-provider broadcast carried no more than the last one did, at P×
  the fan-out for P providers (#71).

  Every scan ends with **exactly one** terminal broadcast,
  `{:models_scan_complete, %{scan_id: id, models: payload}}`:
  emitted when the last pending provider answers, or when the
  5000ms deadline fires with providers still pending. The scan
  stays alive after the deadline so late answers still produce
  `models_updated` (one more, when the last of them lands), but no
  second completion is emitted. The deadline timer is cancelled when
  a scan finishes (or is replaced), so a stale timer can never
  announce completion for a later scan.

  ## Reads

  `list/0`, `context_limit/2`, `loading?/0` are synchronous
  `GenServer.call`s that read the current state in microseconds.

  ## PubSub

  Topic: `"models"`. Subscribers receive `{:models_updated, payload}`
  once per scan, when it completes (payload matches `list/0`'s shape —
  string-keyed JSON-safe map), plus `reload_static/0`'s immediate
  broadcast when no scan is running. Each scan also emits exactly
  one terminal `{:models_scan_complete, %{scan_id: id, models: payload}}`
  (see "Streaming scans").

  The standard sub-then-list flow:

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")
      current = Models.list()              # catch-up read
      receive do
        {:models_updated, payload} -> ...        # this scan's complete list
        {:models_scan_complete, %{}} -> ...      # scan finished
      end

  ## Partial failure

  Auto-discovery providers fail independently. A provider returning
  HTTP 500 or timing out is logged and dropped from that scan's
  results. If all providers fail, the scan completes with empty
  auto-discovered maps and the cache falls back to
  `static_config.models` only.
  """

  use GenServer

  require Logger

  alias Nest.ChatModel
  alias Nest.DotConfig
  alias Nest.Models.Catalog
  alias Nest.Models.ContextLimits
  alias Nest.Models.MultiModal

  @type source :: Nest.LLM.Discover.source()

  # How long a scan waits for the `/models` fetch of every auto provider.
  @models_fetch_deadline_ms 5_000

  # How much longer a scan that opted into multi-modal probing may run, on top
  # of the fetch deadline, so its probes can actually finish.
  #
  # A probe is up to two requests of up to 20 s each (`MultimodalProbe`), and
  # the measured cost on a real provider is ~11 s per model. Probing runs
  # concurrently (see `@probe_max_concurrency`), so one round of up to four
  # models costs about one model's worth of wall clock; 25 s covers two such
  # rounds with room to spare on a slow host.
  #
  # This is a *hard* bound, not a hope: it is the scan's own deadline timer,
  # and the probe path is given an instant inside it as an absolute deadline so
  # it stops asking rather than overrunning. Without it the deadline fired
  # while probes were still in flight, so `{:models_scan_complete, _}` — which
  # re-enables the GUI's rescan button — fired before the probed models were in
  # the payload.
  @probe_budget_ms 25_000

  # How much earlier than the scan's own deadline the probes must give up.
  #
  # The budget bounds the *probing*; this margin guarantees the answers get
  # home. A probe that finished at exactly the scan deadline would race the
  # deadline timer for the GenServer's mailbox, and if the timer won, the scan
  # would announce completion for a payload missing precisely the models the
  # budget existed to wait for — the original bug, narrowed to a race. Probing
  # stops this much sooner, which is time for the probe's verdict to be
  # returned, folded into the provider's result, sent to the GenServer, and
  # merged before the timer can fire.
  #
  # A few hundred milliseconds is ample: every step it covers is an in-memory
  # handoff between local processes, not a network round trip. It is not free
  # of the budget, it is taken out of it.
  @probe_deadline_slack_ms 500

  # How many models of one provider are probed at once. A probe is network
  # bound and idle between its two requests, so a handful in flight turns a
  # provider's probes from a serial ~11 s per model into roughly one model's
  # latency. Four is deliberately modest: it bounds the burst a single rescan
  # aims at a local inference server, which is where this matters most.
  @probe_max_concurrency 4

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Returns the merged list of all models (static + auto-discovered).

  **One entry per `{provider, model}`**, sorted by provider then name. Two
  providers serving the same model name are two entries: the name alone is not
  an identity, and collapsing them let one provider's copy silently stand in for
  another's.

  Models are returned as maps with string keys for JSON serialization:
    * `"name"` — Model name
    * `"provider"` — Provider name
    * `"context_limit"` — Effective context limit (per-model static,
      auto-discovery cache hit, or provider default)
    * `"multi_modal"` — Multi-modal input vocabulary
      (`%{"input" => ["image"]}`): an explicit static `multi-modal`
      verbatim, with the scan's detection as a fill-in when static
      config sets nothing
    * `"thinking_levels"` — the reasoning-effort levels to offer for this
      model: `Nest.DotConfig.thinking_levels/0` (always) unioned with whatever
      the provider's `/models` body advertised (if anything). It is a set of
      *suggestions*, never a constraint — the picker also accepts free text and
      numbers, and a level a model turns out to reject is reported by the
      model's own error rather than filtered out here. See
      `Nest.Models.ThinkingEffort`.
  """
  @spec list() :: [map()]
  def list, do: GenServer.call(__MODULE__, :list)

  @doc """
  `list/0`, or `[]` when the catalog's manager cannot be asked.

  Two readers ask the catalog a question they must answer anyway — the
  multimodal verdict (`Nest.Models.MultiModal.input_support/3`) and "which
  provider is this model on" (`Nest.ChatModel.resolve_provider/1`) — and
  neither may take the caller down. Both run in paths that cannot afford it:
  prompt composition runs in `Agent.init/1` and in the compaction path, and a
  `file-read` is a tool call. A `GenServer.call` that times out exits the
  caller, and `:noproc` does too while the server is restarting, so both become
  `[]` — "the catalog cannot be asked", which every reader already treats as
  "nothing declares this" rather than as a claim about the model.

  `__MODULE__.list/0` is a remote self-call on purpose: `Nest.Models` is
  Mimic-wrapped, so a bare local call would bind to the original module and
  bypass a test's stub.
  """
  @spec list_or_empty() :: [map()]
  def list_or_empty do
    __MODULE__.list()
  catch
    :exit, _reason -> []
  end

  @doc """
  Kicks off an HTTP scan to refresh the auto-discovered model list.
  Fire-and-forget. Returns `:ok` immediately.

  No-op when a scan is already in flight — the in-flight scan's
  completion broadcast covers any subscriber that was waiting.

  Subscribers (see moduledoc) receive one `{:models_updated, payload}`
  per scan, when it completes.
  """
  @spec refresh() :: :ok
  def refresh, do: GenServer.cast(__MODULE__, :refresh)

  @doc """
  Reload `~/.config/nest/config.toml` from disk, then start a scan
  if none is in flight. Returns the id of the scan that will cover
  this request (a fresh scan, or the in-flight scan it joined).

  Unlike `reload_static/0`, this never broadcasts a config-only
  payload; the next `{:models_updated, _}` comes from the scan this
  call started or joined. The authoritative "this rescan finished"
  signal is the
  scan's `{:models_scan_complete, %{scan_id: ^id, ...}}` broadcast,
  which is what the "rescan providers" button relies on so it stays
  disabled until every provider has actually answered.

  If a scan is already in flight, the config is still reloaded and
  the in-flight scan's subsequent broadcasts reflect it (the merge
  uses current state).
  """
  @spec rescan() :: pos_integer()
  def rescan, do: GenServer.call(__MODULE__, :rescan)

  @doc """
  Synchronously reload `~/.config/nest/config.toml` from disk and
  update the cached `static_config`. Fast (single file read), no
  HTTP. Independent of scan state — does not affect the in-flight
  scan if one is running.

  When no scan is in flight, broadcasts `{:models_updated, payload}`
  on the `"models"` PubSub topic. When a scan is in flight, its
  completion broadcast will reflect the new static_config (because
  the merge uses the current state, not the snapshot the scan
  captured at start).

  Errors during reload are logged but non-fatal — the previous
  `static_config` is preserved.
  """
  @spec reload_static() :: :ok
  def reload_static, do: GenServer.call(__MODULE__, :reload_static)

  @doc """
  Look up the cached context-limit source + value for a model.

  Returns `{source, limit}` when known, or `nil` when unknown.
  Sources are the provider shapes that `Nest.LLM.Discover`
  recognizes; see `t:Nest.LLM.Discover.source/0`.

  Reads the synchronous cache; never blocks on a network call.
  """
  @spec context_limit(provider :: String.t() | nil, model_id :: String.t() | nil) ::
          {source(), pos_integer()} | nil
  def context_limit(nil, _model_id), do: nil
  def context_limit(_provider, nil), do: nil

  def context_limit(provider, model_id) do
    case ContextLimits.lookup(provider, model_id) do
      {:ok, limit} -> limit
      :unavailable -> GenServer.call(__MODULE__, {:context_limit, provider, model_id})
    end
  end

  @doc """
  Returns `true` when a scan is currently in flight, `false` otherwise.
  """
  @spec loading?() :: boolean()
  def loading?, do: GenServer.call(__MODULE__, :loading?)

  # Server callbacks

  @impl true
  def init(_) do
    case DotConfig.load() do
      {:ok, config} ->
        # Deferred startup pattern — `send(self(), :startup_scan)` so
        # the supervisor's startup isn't blocked by HTTP. The first
        # scan will populate `auto_models` and `context_limits`.
        #
        # Never in tests: tests stub `Req` and drive scans explicitly
        # via `refresh/0` / `rescan/0`, and shouldn't spawn background
        # HTTP against the real config providers (mirroring
        # `Nest.EndpointCache.init/1`).
        if Mix.env() != :test do
          send(self(), :startup_scan)
        end

        ContextLimits.publish(%{})

        {:ok,
         %{
           static_config: config,
           auto_models: %{},
           context_limits: %{},
           scan: nil,
           last_scan_id: nil
         }}

      {:error, reason} ->
        Logger.error("Failed to load config: #{inspect(reason)}")

        ContextLimits.publish(%{})

        {:ok,
         %{
           static_config: %{models: %{}},
           auto_models: %{},
           context_limits: %{},
           scan: nil,
           last_scan_id: nil
         }}
    end
  end

  @impl true
  def handle_info(:startup_scan, state) do
    {:noreply, start_scan(state)}
  end

  def handle_info({:models_provider_result, name, models, limits}, state) do
    case state.scan do
      %{pending: pending} = scan ->
        if MapSet.member?(pending, name) do
          scan =
            scan
            |> drop_provider(name)
            |> Map.put(:pending, MapSet.delete(pending, name))
            |> Map.update!(:auto_models, &Map.merge(&1, models))
            |> Map.update!(:context_limits, &Map.merge(&1, limits))

          handle_provider_progress(state, scan)
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:models_provider_failed, name, reason}, state) do
    case state.scan do
      %{pending: pending} = scan ->
        if MapSet.member?(pending, name) do
          Logger.warning("Models scan: provider #{name} failed: #{inspect(reason)}")

          scan =
            scan
            |> drop_provider(name)
            |> Map.put(:pending, MapSet.delete(pending, name))

          handle_provider_progress(state, scan)
        else
          {:noreply, state}
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:models_scan_deadline, state) do
    case state.scan do
      nil ->
        {:noreply, state}

      %{deadline_fired: true} ->
        {:noreply, state}

      scan ->
        # The scan's deadline with providers still pending: broadcast
        # the list as it stands and announce this scan's one terminal
        # completion now. The scan stays alive so late answers still
        # produce `models_updated` (one, when the last of them lands),
        # but no second completion is emitted.
        state = %{state | scan: %{scan | deadline_fired: true, timer: nil}}
        {:noreply, announce_complete(state, scan.id)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast(:refresh, state) do
    {:noreply, start_scan(state)}
  end

  @impl true
  def handle_call(:rescan, _from, state) do
    # Reload config silently (no broadcast) so the next
    # `models_updated` subscribers see comes from this scan, not from
    # a config-only reload.
    state = state |> put_reloaded_static() |> start_scan()
    {:reply, current_scan_id(state), state}
  end

  def handle_call(:reload_static, _from, state) do
    state = put_reloaded_static(state)

    # If no scan is running, broadcast immediately so subscribers
    # see the new static config without waiting for a refresh.
    # If a scan is running, its completion broadcast reflects the new
    # static_config (the merge uses the *current* state, not the
    # snapshot the scan captured at start).
    if state.scan == nil do
      broadcast(state)
    end

    {:reply, :ok, state}
  end

  def handle_call(:list, _from, state) do
    {:reply, Catalog.build(state), state}
  end

  def handle_call({:context_limit, provider, model_id}, _from, state) do
    case get_in(state.context_limits, [provider, model_id]) do
      nil -> {:reply, nil, state}
      {source, limit} -> {:reply, {source, limit}, state}
    end
  end

  def handle_call(:loading?, _from, state) do
    {:reply, state.scan != nil, state}
  end

  # Private functions

  defp put_reloaded_static(state) do
    case DotConfig.load() do
      {:ok, config} ->
        %{state | static_config: config}

      {:error, reason} ->
        Logger.error("Failed to reload static config: #{inspect(reason)}")
        state
    end
  end

  # A provider's answer (or failure) has been folded into the scan.
  # Only the last pending provider ends the scan and broadcasts: the
  # intermediate answers are deliberately silent (#71). A broadcast per
  # provider meant P frames for one scan, and every lobby channel process
  # forwards each one to its own client, so a scan with P providers and C
  # joined clients cost P×C frames — and every client had to merge P
  # partial lists to reach the answer the last one already carried, since
  # the payload is the whole catalog either way.
  defp handle_provider_progress(state, scan) do
    state = %{state | scan: scan}

    if MapSet.size(scan.pending) == 0 do
      {:noreply, finalize_scan(state)}
    else
      {:noreply, state}
    end
  end

  # Remove a provider's entries from the scan accumulator. The
  # accumulator is seeded from the previous scan's completed maps, so
  # a provider must be cleared before merging its new answer —
  # otherwise models from a provider that disappeared (or now fails)
  # would linger forever.
  #
  # The key is `{provider, name}` (see `query_provider/1`), so this removes
  # exactly one provider's entries and leaves another provider's copy of a
  # same-named model alone.
  defp drop_provider(scan, name) do
    auto_models =
      Enum.reject(scan.auto_models, fn {{provider, _name}, _model} -> provider == name end)

    %{
      scan
      | auto_models: Map.new(auto_models),
        context_limits: Map.delete(scan.context_limits, name)
    }
  end

  # Start a scan unless one is already running and still within its
  # deadline. An in-flight scan covers the caller. A scan whose
  # deadline already fired is replaced so an explicit rescan is never
  # a permanent no-op.
  defp start_scan(%{scan: %{deadline_fired: false}} = state), do: state

  defp start_scan(%{scan: %{timer: timer}} = state) when is_reference(timer) do
    Process.cancel_timer(timer)
    do_start_scan(state)
  end

  defp start_scan(state), do: do_start_scan(state)

  defp do_start_scan(state) do
    providers = auto_providers(state.static_config)
    names = MapSet.new(providers, & &1.name)
    scan_id = System.unique_integer([:positive])
    deadline = scan_deadline(providers)

    # Seed the accumulator with the previous auto-discovered entries
    # for the providers this scan will query, so the scan's broadcast
    # keeps known models visible and never blanks the catalog. Entries
    # belonging to providers no longer configured are dropped.
    auto_models =
      state.auto_models
      |> Enum.filter(fn {{provider, _name}, _model} -> MapSet.member?(names, provider) end)
      |> Map.new()

    context_limits = Map.take(state.context_limits, MapSet.to_list(names))

    scan = %{
      id: scan_id,
      pending: names,
      auto_models: auto_models,
      context_limits: context_limits,
      timer: nil,
      deadline_fired: false
    }

    state = %{state | scan: scan, last_scan_id: scan_id}

    if MapSet.size(names) == 0 do
      # No auto-providers: finish on the same tick instead of leaving
      # `scan` live until the deadline (which would make every later
      # `start_scan` a no-op).
      finalize_scan(state)
    else
      parent = self()

      Task.Supervisor.start_child(Nest.Models.TaskSupervisor, fn ->
        run_scan(parent, providers, deadline)
      end)

      timer = Process.send_after(self(), :models_scan_deadline, scan_budget_ms(providers))

      %{state | scan: %{scan | timer: timer}}
    end
  end

  # How long this scan's models can still change. A scan that probes needs
  # room for the probes as well as for the `/models` fetch; a scan that does
  # not probe is bounded exactly as it always was.
  defp scan_budget_ms(providers) do
    if probes?(providers) do
      fetch_deadline_ms() + probe_budget_ms()
    else
      fetch_deadline_ms()
    end
  end

  # The instant the probes must be finished by: the scan's own deadline minus
  # the slack, so a probe that uses its whole budget still has its answer
  # delivered and merged before the deadline timer can announce completion.
  #
  # The slack is clamped to half the budget, so a deliberately small budget (a
  # test's few hundred milliseconds) cannot push the probe deadline back before
  # the scan even started.
  defp scan_deadline(providers) do
    now = System.monotonic_time(:millisecond)

    if probes?(providers) do
      now + fetch_deadline_ms() + probe_budget_ms() - slack_ms()
    else
      now + fetch_deadline_ms()
    end
  end

  defp probes?(providers), do: Enum.any?(providers, & &1.probe_multimodal)

  defp slack_ms, do: min(probe_slack_ms(), div(probe_budget_ms(), 2))

  # The budget constants are read through here so a test can shrink them to
  # milliseconds. `config :nest, :models_probe_budget_ms` and friends are unset
  # in production, where the module attributes apply; a test that sets them gets
  # a scan whose whole budget elapses in a few hundred milliseconds instead of
  # half a minute, with no sleep and no timing threshold.
  defp fetch_deadline_ms, do: config(:models_fetch_deadline_ms, @models_fetch_deadline_ms)
  defp probe_budget_ms, do: config(:models_probe_budget_ms, @probe_budget_ms)
  defp probe_slack_ms, do: config(:models_probe_slack_ms, @probe_deadline_slack_ms)

  defp config(key, default), do: Application.get_env(:nest, key, default)

  defp run_scan(parent, providers, deadline) do
    providers
    |> Enum.map(&run_provider_query(&1, parent, deadline))
    |> Enum.each(&Task.await(&1, :infinity))
  end

  defp run_provider_query(provider, parent, deadline) do
    Task.async(fn ->
      try do
        {models, limits} = query_provider(provider, deadline)
        send(parent, {:models_provider_result, provider.name, models, limits})
      rescue
        e -> send(parent, {:models_provider_failed, provider.name, e})
      catch
        kind, reason -> send(parent, {:models_provider_failed, provider.name, {kind, reason}})
      end
    end)
  end

  # Broadcast the catalog (the merged static + auto-discovered list). Called
  # when a scan completes, by `reload_static/0` when no scan is running, and
  # for the late answers a deadline-expired scan still folds in.
  defp broadcast(state) do
    broadcast_payload(Catalog.build(state))
  end

  defp broadcast_payload(payload) do
    Phoenix.PubSub.broadcast(Nest.PubSub, "models", {:models_updated, payload})
  end

  # Broadcast the current list and this scan's single terminal
  # completion event. Called when the last provider answers, when a
  # scan has no providers, or when the deadline fires.
  defp announce_complete(state, scan_id) do
    payload = Catalog.build(state)
    broadcast_payload(payload)

    Phoenix.PubSub.broadcast(
      Nest.PubSub,
      "models",
      {:models_scan_complete, %{scan_id: scan_id, models: payload}}
    )

    state
  end

  # Every provider has answered (or the scan had no providers): fold
  # the accumulator into the canonical cache, cancel the deadline
  # timer, and end the scan. Emits the completion event unless the
  # deadline already did. The deadline message becomes a no-op once
  # `scan` is nil.
  defp finalize_scan(%{scan: scan} = state) when scan != nil do
    if is_reference(scan.timer), do: Process.cancel_timer(scan.timer)

    state = %{
      state
      | scan: nil,
        auto_models: scan.auto_models,
        context_limits: scan.context_limits
    }

    ContextLimits.publish(scan.context_limits)

    if scan.deadline_fired do
      # The deadline already emitted this scan's completion; surface
      # the late final list only.
      broadcast(state)
      state
    else
      announce_complete(state, scan.id)
    end
  end

  defp finalize_scan(state), do: state

  # The id of the scan that will cover a caller right now: the
  # in-flight scan's id, or the most recently started scan's id once
  # a zero-provider scan has already finalized.
  defp current_scan_id(%{scan: %{id: id}}), do: id
  defp current_scan_id(%{last_scan_id: id}), do: id

  defp auto_providers(static_config) do
    static_config.providers
    |> Kernel.||(%{})
    |> Map.values()
    |> Enum.filter(& &1.auto_models)
  end

  # Query a single provider: **one** `/models` request, then at most one probe
  # per model whose modality that body left unknown.
  #
  # The discovery pass extracts the model names, their context-limit source +
  # value, and their multi-modal input support from that one body. Returns
  # `{models_map, limits_map}` where `models_map` is keyed by
  # `{provider_name, model_name}` — a model name alone is not an identity, and
  # two providers serving the same name must both survive the merge — and has
  # `%DotConfig.Model{}` values, and `limits_map` has
  # `%{provider_name => %{model_id => {source, limit}}}` shape.
  #
  # Empty maps on failure (`ChatModel.list_models_with_metadata/1` swallows
  # transport errors and returns `[]`).
  #
  # A model costs a probe only when the body published no modality *and* the
  # provider opted in with `probe-multimodal` (`MultiModal.probe_needed?/2`):
  # a definite metadata answer is free and is kept as-is. Probes run
  # concurrently (`@probe_max_concurrency`) because each one is network bound
  # and idle between its two requests, and every one of them shares the scan's
  # single absolute `deadline`, so this provider's probing as a whole stops at
  # the scan's budget rather than each probe getting a fresh allowance. That is
  # what lets the scan's completion event mean what it says: by the time it
  # fires, no probe for this scan is still outstanding.
  defp query_provider(provider, deadline) do
    entries = ChatModel.list_models_with_metadata(provider)

    limits =
      entries
      |> Enum.reject(&is_nil(&1.source))
      |> Map.new(fn entry -> {entry.name, {entry.source, entry.limit}} end)

    models =
      entries
      |> Task.async_stream(
        fn entry -> model_entry(provider, entry, deadline) end,
        max_concurrency: @probe_max_concurrency,
        # The budget is enforced inside `MultiModal.probe/3` (it kills the
        # probe task at the deadline), so a second timeout here would only
        # race it. `:kill_task` still covers a probe that wedges with no
        # deadline to honour.
        on_timeout: :kill_task,
        timeout: :infinity,
        ordered: false
      )
      |> Enum.flat_map(&model_entries/1)
      |> Map.new()

    {models, %{provider.name => limits}}
  end

  # One `{key, model}` pair, probing only when the body left the modality
  # unknown. A probe that settles on nothing maps to `nil` ("nothing declares
  # this"), never to a text-only claim.
  defp model_entry(provider, entry, deadline) do
    multi_modal =
      if MultiModal.probe_needed?(provider, entry) do
        provider
        |> MultiModal.probe(entry.name, deadline)
        |> MultiModal.vocabulary()
      else
        entry.multi_modal
      end

    {{provider.name, entry.name},
     %DotConfig.Model{
       name: entry.name,
       provider_name: provider.name,
       context_limit: nil,
       multi_modal: multi_modal,
       thinking_levels: entry.thinking_levels
     }}
  end

  # A probe that crashes or is killed must cost this provider one model's
  # modality, not its whole model list: the `/models` body already answered for
  # the name, the limit and the thinking levels. The failed entry therefore
  # contributes nothing to the map rather than a pair with a made-up key.
  #
  # Nothing is logged here: a probe that crashed has already been reported by
  # `MultiModal.bounded/2`, which is the only place that can tell a crash from
  # a probe that simply ran out of budget. Logging again here would report one
  # event twice and would also report the expected budget path as a failure.
  # This clause exists because `Task.async_stream/3` can still yield an exit
  # for a task it killed, and that must not take the provider's list with it.
  defp model_entries({:ok, pair}), do: [pair]
  defp model_entries({:exit, _reason}), do: []
end
