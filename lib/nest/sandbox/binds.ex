defmodule Nest.Sandbox.Binds do
  @moduledoc """
  The binds one sandbox call makes, as `{source, dest, mode}` triples.

  This is the one derivation of the bind set, shared by the two backends that
  bind anything, so the two cannot drift:

    * `Nest.Sandbox.Backend.Bwrap` renders each triple as
      `--bind`/`--ro-bind`/`--dev-bind` over the host.
    * The docker backend renders the same list twice, because the container and
      the sandbox inside it bind at different layers: `-v source:dest:mode` for
      the container, and a self-bind of `dest` for the bwrap inside it (see
      `Nest.Sandbox.Backend.Docker` for why the container's view is what the
      inner one rebinds).

  The set, in the order it must be applied:

    1. the workspace, at its own path, `rw` iff the mode writes `":workspace"`;
    2. every other `caps.fs.write` path, at its canonical path, `rw`;
    3. the scratch root at `#{Nest.Sandbox.Paths.sandbox_root()}` — the space
       scratch dir under bwrap, the container's own `/tmp` under docker — `rw`
       iff the mode writes `"/tmp"`;
    4. the `.nest` project mounts, `rw` (or `dev` for a `mode = "dev"` mount,
       which needs `--dev-bind`: a plain bind is mounted `nodev`);
    5. the read-only mask over `.nest` and `AGENTS.md`, `ro`.

  Order is load-bearing: 5 has to come after 1 so the mask wins, and the
  readable roots bwrap binds (`caps.fs.read`) come before all of them.

  `caps` must be a map: every caller has already resolved one
  (`Nest.Sandbox.default_caps/0` is the legacy profile), and a second definition
  of that default here would be a second source of truth.
  """

  alias Nest.FSPath
  alias Nest.ProjectConfig
  alias Nest.Sandbox.{Mounts, Paths}

  @typedoc """
  One bind: `source` is what is bound, `dest` where, and `mode` what kind of
  bind it is — `:rw`/`:ro` for writability, `:dev` for a device passthrough
  bind (`--dev-bind`, which is read-write).
  """
  @type spec :: {String.t(), String.t(), :rw | :ro | :dev}

  @doc """
  The binds for `caps` on `mounts`.
  """
  @spec specs(map(), Mounts.t()) :: [spec()]
  def specs(caps, mounts) do
    writes = write_list(caps)

    workspace_bind(Mounts.workspace(mounts), caps) ++
      extra_write_binds(caps, mounts) ++
      scratch_bind(mounts, writes) ++
      project_binds(caps) ++
      protected_specs(caps)
  end

  @doc """
  The mode the workspace is bound with: `:rw` when the mode writes the symbolic
  `":workspace"`, `:ro` otherwise.
  """
  @spec workspace_mode(map()) :: :rw | :ro
  def workspace_mode(caps), do: mode(":workspace" in write_list(caps))

  @doc """
  The binds a *container* makes for a whole space: the superset a space's modes
  can need, as host paths.

  A container's mounts are fixed when it is created, and one container serves
  every mode a space can run, so its binds cannot be the ones a single call's
  caps ask for. They are the binds of a mode that writes the workspace — which
  is exactly the set `.nest` project mounts are granted to
  (`Nest.ProjectConfig.effective_caps/2` gives them only to modes that write
  `":workspace"`; the `.nest`/`AGENTS.md` mask comes from the same call and is
  dropped again below) — and the sandbox inside the container tightens per call.
  A read-only mode therefore still cannot write the workspace or a project mount;
  it merely sees them, read-only, which is what it would see under bwrap too
  (through bwrap's own read-only root bind).

  The scratch bind is dropped here, and only here: a container binds *host*
  paths, and under a backend whose `/tmp` is the container's own there is
  nothing to bind. The entry exists so the sandbox inside can set `/tmp`'s mode
  with a self-bind, and a container that took it literally would replace its own
  `/tmp` with the host's.
  """
  @spec container_specs(Mounts.t()) :: [spec()]
  def container_specs(mounts) do
    caps = container_caps(mounts)

    # The `mode = "tmp"` project mounts are dropped here, at the *container*,
    # not at the call. A container's binds are host paths fixed at creation, and
    # this superset is derived from a synthetic caps that always writes
    # `":workspace"` — so it merges the project mounts for *every* space,
    # including one whose calling mode (`plan`) is granted none. Refusing them
    # per call would leave the container emitting `-v <host path>` anyway: the
    # daemon would create that directory as root, and because one container
    # serves the whole space, every agent in it would write into the first
    # agent's directory. Dropping the spec is what makes "no host path is ever
    # bound for a `mode = "tmp"` mount" true rather than merely claimed; the
    # per-call refusal (`Nest.Sandbox.Backend.Docker`) stays, because it is what
    # gives the agent a sentence it can act on.
    unbackable = MapSet.new(non_host_project_mounts(caps, mounts))
    protected = MapSet.new(protected_specs(caps))

    caps
    |> specs(mounts)
    |> Enum.reject(&dropped_at_container?(&1, unbackable, protected))
  end

  # Four kinds of spec are dropped at the *container*. Three are re-applied per
  # call by the inner bwrap instead:
  #
  #   * the scratch, because a container binds host paths and this backend's
  #     scratch is the container's own `/tmp`;
  #   * a `mode = "tmp"` project mount, because its source is a path inside the
  #     container (`non_host_project_mounts/2`);
  #   * `.nest` and `AGENTS.md`, because the sandbox inside binds *those* itself
  #     and the container's copy is not just redundant but wrong.
  #
  # The fourth is dropped outright, not re-applied: a `mode = "dev"` project
  # mount, because docker cannot bind a device node through `-v` (it would be
  # `nodev`). The docker backend refuses that mount by name per call
  # (`Nest.Sandbox.Backend.Docker.check_device_mounts/1`); dropping the spec
  # here keeps it out of the container's `-v` list and its layout, and is also
  # load-bearing because neither `Docker.mode_name/1` nor
  # `CommandLine.bind_flag/1` has a `:dev` clause.
  #
  # The inner bwrap does not bind a spec's source: the container has already put
  # the source at the dest, and the inner bind is a self-bind whose job is to set
  # the path's mode (`Nest.Sandbox.Backend.Docker.CommandLine`). So for these two files
  # the container's copy is what the sandbox inside would see — and it is a
  # `/dev/null` mask whenever the file is absent, which shadows the file a human
  # adds later. It also made the *layout* depend on whether the two files exist,
  # so an `AGENTS.md` appearing (the `/dev/null` mask materialises one on the
  # first command) replaced the whole container and took the space's `/tmp` with
  # it. Neither file is bound here; both are masked per call, exactly as under
  # bwrap.
  defp dropped_at_container?(spec, unbackable, protected) do
    container_scratch?(spec) or unbackable?(spec, unbackable) or
      MapSet.member?(protected, spec) or device_spec?(spec)
  end

  # A `mode = "dev"` mount cannot be a container bind: docker needs `--device`
  # for a device node, and a `-v` bind would be `nodev`. Dropping it here keeps
  # the container's layout from carrying a spec the backend refuses per call
  # (`Nest.Sandbox.Backend.Docker.check_device_mounts/1`).
  defp device_spec?({_source, _dest, :dev}), do: true
  defp device_spec?(_spec), do: false

  @doc """
  The `caps.fs.write` entries that name a path no bind step covers.

  A mode may write any path it likes. The two symbolic entries and the `.nest`
  mounts are the ones a bind step covers; every other path is bound at its own
  canonical path (`specs/2`), which a backend that binds the host can do and the
  docker backend cannot: its binds are the container's, and a path the container
  does not have is not a path it can bind. `Nest.Sandbox.Backend.Docker` refuses
  on exactly this list, by name.
  """
  @spec unbound_write_paths(map(), Mounts.t()) :: [String.t()]
  def unbound_write_paths(caps, mounts) do
    bound = already_bound(caps, mounts)

    caps
    |> write_list()
    |> Enum.reject(&(&1 in bound))
  end

  @doc """
  The `.nest` project mounts a backend whose scratch is not a host path cannot
  back.

  A `mode = "tmp"` mount is backed by a directory *Nest makes*, and its source is
  derived from the scratch root (`Nest.ProjectConfig.source_for/2`). Under a
  backend whose scratch is the container's own `/tmp`, that root names a path
  **inside the container**, so the source that comes out is a *host* path — which
  the daemon would create as root, and which is one agent's directory shared by
  every other agent in the space, because a container's binds are fixed at
  creation and serve the whole space. `mode = "rw"` binds a path the container
  already has, so it is unaffected.

  Returns the dests, for the backend to refuse by name and for
  `container_specs/1` to drop at the container — the drop is the half that
  actually prevents the host bind, because a container's binds are fixed when it
  is created and the per-call refusal only sees the calling mode's caps. Empty on
  a backend whose scratch is a host directory, where the derived source is
  exactly right.
  """
  @spec non_host_project_mounts(map(), Mounts.t()) :: [String.t()]
  def non_host_project_mounts(caps, mounts) do
    if Mounts.host_scratch?(mounts) do
      []
    else
      caps
      |> project_list()
      |> Enum.filter(&(&1["mode"] == "tmp"))
      |> Enum.map(& &1["dest"])
    end
  end

  @doc """
  The `.nest` project mounts declared `mode = "dev"`, as dests.

  A device mount is bound with `--dev-bind` on the bwrap backend; the docker
  backend cannot carry a device node through a `-v` bind (it is mounted
  `nodev`), so it refuses these by name instead of emitting a broken bind.
  """
  @spec device_project_mounts(map()) :: [String.t()]
  def device_project_mounts(caps) do
    caps
    |> project_list()
    |> Enum.filter(&(&1["mode"] == "dev"))
    |> Enum.map(& &1["dest"])
  end

  # The caps shape of a mode that writes the workspace and the scratch — what a
  # container has to be able to serve — with the `.nest` project mounts and mask
  # merged in by `Nest.ProjectConfig`, which is the only thing that knows how to
  # read them. A malformed `.nest` leaves the shape alone, exactly as
  # `ProjectConfig.resolve_caps/2` does everywhere else.
  #
  # The `"net" => false` here is a placeholder, not a decision: the container's
  # network comes from the *call's* caps (`layout/3`), because the network is the
  # space's and a container is created once for the space. Nothing reads this key.
  defp container_caps(mounts) do
    caps = %{"net" => false, "fs" => %{"read" => ["/"], "write" => [":workspace", "/tmp"]}}

    case ProjectConfig.effective_caps(caps, mounts) do
      {:ok, merged} -> merged
      {:error, _reason} -> caps
    end
  end

  defp container_scratch?({source, _dest, _mode}), do: source == Paths.sandbox_root()

  defp unbackable?({_source, dest, _mode}, unbackable), do: MapSet.member?(unbackable, dest)

  # The workspace is bound at its *canonical* path — symlinks resolved — so a
  # workspace reached through a symlink binds to its real target. The path the
  # caller named is not lost: `--chdir` still uses it, and under bwrap the
  # symlink itself is visible through the read-only root bind, so a path the
  # agent was given resolves through it to the writable bind. A backend with no
  # such root bind has to materialize that path instead
  # (`Nest.Sandbox.Backend.Docker`).
  defp workspace_bind(workspace, caps) when is_binary(workspace) do
    canonical = FSPath.canonical(workspace)

    [{canonical, canonical, workspace_mode(caps)}]
  end

  defp workspace_bind(_workspace, _caps), do: []

  defp scratch_bind(%Mounts{scratch: nil}, _writes), do: []

  defp scratch_bind(%Mounts{} = mounts, writes) do
    case Mounts.scratch_bind_source(mounts) do
      nil -> []
      source -> [{source, Paths.sandbox_root(), mode("/tmp" in writes)}]
    end
  end

  defp extra_write_binds(caps, mounts) do
    caps
    |> unbound_write_paths(mounts)
    |> Enum.map(&FSPath.canonical/1)
    |> Enum.uniq()
    |> Enum.map(&{&1, &1, :rw})
  end

  # The paths a dedicated step already binds.
  defp already_bound(caps, mounts) do
    workspace = Mounts.workspace(mounts)

    [":workspace", "/tmp"] ++
      if(is_binary(workspace), do: [workspace, FSPath.canonical(workspace)], else: []) ++
      Enum.map(project_list(caps), & &1["dest"]) ++
      Enum.map(protected_list(caps), & &1["path"])
  end

  defp project_binds(caps) do
    caps
    |> project_list()
    |> Enum.filter(&is_binary(&1["source"]))
    |> Enum.map(fn mount ->
      {mount["source"], mount["dest"], project_mode(mount)}
    end)
  end

  # A `mode = "dev"` mount is bound with `--dev-bind` so device nodes under it
  # can actually be opened; bwrap's `--bind` is mounted `nodev` and makes a
  # device node unusable (`EACCES`). Every other project mount stays `:rw`.
  defp project_mode(%{"mode" => "dev"}), do: :dev
  defp project_mode(_mount), do: :rw

  @doc """
  The `.nest` and `AGENTS.md` binds a call's caps ask for, as `{source, dest, :ro}`.

  Public because two places need to recognise them by identity rather than by
  path: `container_specs/1` drops them (see `container_specs/1`) and
  `Nest.Sandbox.Backend.Docker.CommandLine` masks them itself. A source of
  `"/dev/null"` means the file is absent.
  """
  @spec protected_specs(map()) :: [spec()]
  def protected_specs(caps) do
    caps
    |> protected_list()
    |> Enum.flat_map(fn %{"path" => path, "source" => source} -> [{source, path, :ro}] end)
  end

  defp mode(true), do: :rw
  defp mode(false), do: :ro

  defp write_list(caps), do: get_in(caps, ["fs", "write"]) || []
  defp project_list(caps), do: get_in(caps, ["fs", "project"]) || []
  defp protected_list(caps), do: get_in(caps, ["fs", "protected"]) || []
end
