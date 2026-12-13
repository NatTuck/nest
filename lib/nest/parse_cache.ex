defmodule Nest.ParseCache do
  @moduledoc """
  Memoizes the parse of a configuration file, keyed on the file's own bytes.

  A caller reads its file on every load — that read is how it learns whether
  anything changed — and then asks this cache for the parse of the bytes it
  read. The expensive half, decoding and validating the text, is done once per
  distinct revision instead of once per load. `Nest.DotConfig` (which parses
  `config.toml` and `local.toml`) and `Nest.ProjectConfig` (which parses a
  project's `.nest`) both work this way.

  Keying on the content is what makes the cache correct by construction. A file
  that changed at all is a different key, so there is no identity to compare, no
  clock to trust, and nothing that can collide: two revisions of a file can
  never share an entry, however alike their mtimes and lengths happen to be.
  Nothing here needs to know who wrote the file or when, which is why no writer
  has anything to invalidate, and why an edit made outside the application is
  seen for exactly the same reason as one the application made.

  One entry per path is kept: `put/3` replaces the path's entry, so a file
  rewritten repeatedly leaves one entry behind rather than one per revision.

  ## The process, and why it starts first

  The entries are this GenServer's state, read and written through calls.

  This server **never blocks for an unknown amount of time**: every handler is a
  `Map` operation over a small map of already-parsed config, with no I/O and no
  call back into this module.

  It is supervised **first**, ahead of anything that loads config: `Nest.Models`
  reads `config.toml` in its `init/1`, `Nest.EndpointCache` warms up from the
  same file, and every agent resolves a project root through
  `Nest.ProjectConfig`. Starting it first is what makes those first loads
  cacheable rather than parsed twice.

  ## The wart: no process, no cache

  `Nest.DotConfig.load/0` is usable outside a running application — a script, a
  Mix task, a test that never starts the tree — where there is no cache process,
  and a `GenServer.call` to an absent process would raise. So `fetch/2` checks
  `Process.whereis/1` first: with no cache it answers `:miss` and `put/3` drops
  the result, which is the caller's `:miss` arm parsing and caching nowhere. It
  is correct, just uncached.

  That is a deliberate exception to "read through the owner", and the only one
  here. The `:exit` clauses cover the other half of the same case: the process
  registered but gone (a supervisor restart between the check and the call), for
  which "no cache" is equally the right answer.
  """

  use GenServer

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  The result cached for `content` under `path`, or `:miss`.
  """
  @spec fetch(Path.t(), binary()) :: {:ok, term()} | :miss
  def fetch(path, content) do
    if running?() do
      GenServer.call(__MODULE__, {:fetch, path, content})
    else
      :miss
    end
  catch
    :exit, _reason -> :miss
  end

  @doc """
  Cache `result` as the parse of `content`, replacing whatever `path` had cached
  before.

  `result` may be a failure. A parse that failed for a given revision of a file
  is as cacheable as one that succeeded, and a caller whose contract is to
  report a failure once — by logging it, say — depends on that: it is the cache,
  not the caller, that remembers the failure for those bytes.
  """
  @spec put(Path.t(), binary(), term()) :: :ok
  def put(path, content, result) do
    if running?() do
      GenServer.call(__MODULE__, {:put, path, content, result})
    else
      :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp running?, do: Process.whereis(__MODULE__) != nil

  @impl true
  def init(entries) do
    {:ok, entries}
  end

  @impl true
  def handle_call({:fetch, path, content}, _from, state) do
    # Reads the map directly rather than calling `fetch/2`: a call to this module
    # from inside this process would queue behind itself and deadlock.
    case Map.fetch(state, path) do
      {:ok, {^content, result}} -> {:reply, {:ok, result}, state}
      _other -> {:reply, :miss, state}
    end
  end

  def handle_call({:put, path, content, result}, _from, state) do
    {:reply, :ok, Map.put(state, path, {content, result})}
  end
end
