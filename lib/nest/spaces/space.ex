defmodule Nest.Spaces.Space do
  # The list and the default live in `Nest.Sandbox.Backend`, the module that
  # dispatches on them; this schema reads them rather than owning a second copy.
  # Declared as an attribute before the `@moduledoc` because the moduledoc
  # interpolates both.
  @sandbox_backends Nest.Sandbox.Backend.backends()
  @default_sandbox_backend Nest.Sandbox.Backend.default()

  @moduledoc """
  Ecto schema for the `spaces` table.

  A Space is a container for a group of collaborating agents
  and their shared environment. Every agent belongs to exactly
  one space.

  ## Identity

  * `id` — server-internal `bigserial`. FK target for `agents.space_id`.
  * `name` — human-readable space name. Globally unique.
  * `slug` — URL-safe identifier derived from `name`. Globally unique.

  ## Multi-user

  * `created_by_user_id` — FK to `users.id`. The user who created
    the space.

  ## Sandbox backend

  * `sandbox_backend` — how this space's agents are sandboxed:
    `#{inspect(@sandbox_backends)}` (see `Nest.Sandbox.Backend`).
    `create_changeset/2` sets it and `environment_changeset/2` moves it, with
    the workspace and the network, because the three are one decision: an edit to
    any of them releases the space's sandbox environment (a container's image,
    `--network` value and workspace binds are fixed when it is created).
    `changeset/2` — the rename path — deliberately cannot move it.
    `#{@default_sandbox_backend}` is the default, so every pre-existing row is a
    bwrap space.

    `"bwrap"` runs commands under bubblewrap and enforces the mode's
    caps. `"docker"` runs them in a container the space shares, which sees
    the workspace and the explicit `.nest` mounts and nothing else of the
    host. `"none"` runs the bare command on the host, so **caps cannot be
    enforced** for that space. See `Nest.Sandbox.Backend`.

  ## Network access

  * `network_access` — whether this space's agents may reach the network. It is
    a **space** property (not a vocation mode's), and it is **editable** with
    the other two (`Nest.Spaces.update_environment/2`): a space can be closed
    off, or opened up, without recreating it. The resolved caps carry it
    as `"net"`, injected at caps-resolution time
    (`Nest.Sandbox.with_network_access/2`), which is what
    `Nest.Sandbox.build/2` and both backends read. A `"none"` space cannot
    enforce it, like every other cap.

  ## Context warnings

  * `context_warnings` — whether the runtime appends its 25/50/75% context-usage
    notices to this space's agents (`Nest.Agents.Agent.Turn.ContextReminder`).
    Off by default: a notice that arrives before compaction can read as "stop
    now" (issue #176), so a space opts in. Also a **space** property, and
    **not** part of the sandbox environment: nothing about it reaches a command,
    so it is not on `Nest.Sandbox.Mounts` and an edit to it is written on its own
    (`Nest.Spaces.ContextWarnings`) rather than through
    `Nest.Spaces.update_environment/2`.

  ## Max tool calls

  * `default_max_tool_calls` — the tool-call cap a **new** agent in this space
    starts with (`Nest.Agents.Agent.Config.resolve_max_tool_calls/2`), unless the
    agent sets its own `max_tool_calls` override. `NULL` means "this space names
    no default", and resolution falls through to the configured
    `max-tool-iterations` and then the hardcoded 99. Like `context_warnings` it
    is not part of the sandbox environment — nothing about it reaches a command —
    so an edit is written on its own (`Nest.Spaces.DefaultMaxToolCalls`) and
    stops nothing. A live agent keeps the value it started with.

  ## Agent limit

  * `max_agents` — the cap on **non-archived** agents this space may hold
    (`Nest.Agents.StartGuard.within_agent_limit/2`), gating spawning only. It is
    a **space** property, **copied from the blueprint at creation**
    (`Nest.Spaces.CreationParams`) and owned independently thereafter: a later
    blueprint change does not move an existing space's cap. Like
    `context_warnings` it is not part of the sandbox environment — nothing about
    it reaches a command — so an edit is written on its own
    (`Nest.Spaces.MaxAgents`) and stops nothing. Default 5.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Nest.Agents.PersistedAgent
  alias Nest.Agents.StartGuard
  alias Nest.Slug

  # `Nest.Spaces` names a space's root agent `<slug>-root` (see
  # `Nest.Spaces.root_agent_name/2`), and an agent's name is also its
  # scratch-directory segment, so the slug has to satisfy
  # `PersistedAgent`'s filename-safe rule *with room for this suffix*.
  # Kept here, next to the changeset that enforces it, and exposed so the
  # name builder and the rule cannot drift apart.
  @root_agent_suffix "-root"

  @derive {Jason.Encoder,
           only: [
             :id,
             :name,
             :slug,
             :blueprint_id,
             :workspace_path,
             :sandbox_backend,
             :network_access,
             :context_warnings,
             :max_agents,
             :default_max_tool_calls,
             :created_by_user_id,
             :archived,
             :inserted_at,
             :updated_at
           ]}

  @primary_key {:id, :id, autogenerate: true}
  schema "spaces" do
    field :name, :string
    field :slug, :string
    field :blueprint_id, :integer
    field :workspace_path, :string
    field :sandbox_backend, :string, default: @default_sandbox_backend
    field :network_access, :boolean, default: true
    field :context_warnings, :boolean, default: false
    field :max_agents, :integer, default: StartGuard.default_max_agents()
    field :default_max_tool_calls, :integer
    field :created_by_user_id, :integer

    # Lifecycle. `archived` soft-hides the space from the main
    # space list (`Spaces.list_for_user/1`) and stops its agents.
    # The row and its agents are preserved so the owner can
    # inspect and unarchive it via the archived-spaces view.
    field :archived, :boolean, default: false

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Build the changeset for **updating** a space row (rename).

  Required: `:name`, `:created_by_user_id`. `:slug` is derived
  from `:name` if not provided. `:blueprint_id` and
  `:workspace_path` are optional — on this path only; a *new* space
  requires a workspace (`create_changeset/2`).

  `:sandbox_backend` is deliberately absent from *this* cast list: it moves only
  through `environment_changeset/2`, which owns the three environment properties
  together because an edit to any of them releases the space's sandbox
  environment. The two booleans *are* cast here, because `create_changeset/2`
  builds on this one: `:network_access`'s edit path is that same environment
  changeset, and `:context_warnings` is written on its own
  (`Nest.Spaces.ContextWarnings`). `:max_agents` is cast and validated positive
  here for the same reason — the creation snapshot is seeded through
  `create_changeset/2` — while its edit path is its own writer
  (`Nest.Spaces.MaxAgents`). This is the rename path, and its cast of them
  only keeps a rename from tripping over a value it did not name.

  `:slug` must be usable as the root agent's name (`<slug>-root`), so it
  is held to `PersistedAgent`'s filename-safe rule. A client-supplied
  slug that isn't would otherwise fail later, as an `invalid_agent_name`
  error about a field the client never sent — see
  `NestWeb.LobbyChannel.AgentErrors.create_payload/1`.
  """
  def changeset(source, params) do
    source
    |> cast(params, [
      :name,
      :slug,
      :blueprint_id,
      :workspace_path,
      :network_access,
      :context_warnings,
      :max_agents,
      :default_max_tool_calls,
      :created_by_user_id
    ])
    |> validate_required([:name])
    |> maybe_generate_slug()
    |> validate_required([:slug])
    |> validate_slug()
    |> validate_number(:max_agents, greater_than: 0)
    |> validate_number(:default_max_tool_calls, greater_than: 0)
    |> unique_constraint(:name)
    |> unique_constraint(:slug)
    |> foreign_key_constraint(:blueprint_id)
  end

  @doc """
  Build the changeset for editing a space's **environment**: the three properties
  every agent in the space inherits.

  One changeset for all three because they are one decision — an agent's mounts
  are built from them together, and `Nest.Spaces.update_environment/2` tells the
  space's agents about them together. `:sandbox_backend` is cast **only when the
  caller names one**, so an edit that changes the network does not silently reset
  the backend to the default.

  `:workspace_path` is required here as well as on insert: an edit may move a
  space's workspace, but it may not leave the space without one — every agent in
  it would then fail to start. The insert-only requirement still lives in
  `create_changeset/2`, so `rename_space/1` on a row a previous build left
  workspace-less keeps working.
  """
  @spec environment_changeset(Ecto.Schema.t() | Ecto.Changeset.t(), map()) ::
          Ecto.Changeset.t()
  def environment_changeset(source, params) do
    source
    |> cast(params, [:workspace_path, :network_access])
    |> cast_named_backend(params)
    |> validate_required([:workspace_path])
    |> validate_inclusion(:sandbox_backend, @sandbox_backends,
      message: "must be one of #{Enum.join(@sandbox_backends, ", ")}"
    )
  end

  defp cast_named_backend(changeset, params) do
    [:sandbox_backend, "sandbox_backend"]
    |> Enum.map(&Map.get(params, &1))
    |> Enum.find(&present?/1)
    |> case do
      nil -> changeset
      backend -> cast(changeset, %{sandbox_backend: backend}, [:sandbox_backend])
    end
  end

  @doc """
  Build the changeset for **inserting** a space row: `changeset/2` plus the
  `:sandbox_backend` cast (the environment edit moves it afterwards, through
  `environment_changeset/2`).

  An absent or blank backend takes `Nest.Sandbox.Backend.default/0`; anything
  outside `Nest.Sandbox.Backend.backends/0` is refused with an error on the
  field, so a client cannot introduce a backend this build does not implement.
  An absent or blank `:context_warnings` takes `false`, the column's default: the
  notices are opt-in (issue #176).

  `:workspace_path` is required **here and not in `changeset/2`**. Every space has
  a workspace — its agents inherit it, and the `act` mode writes it — so a space
  row without one is not a space this build can run, and no new row may be one.
  The update path stays permissive on purpose: `rename_space/1` must keep working
  on a row a previous build left without one, and a rename is not the place to
  refuse it. (Rows already in that state are backfilled with a deliberately fake
  path — see `Nest.Repo.Migrations.BackfillSpaceWorkspacePath`.)
  """
  def create_changeset(source, params) do
    params =
      params
      |> Map.put(:sandbox_backend, sandbox_backend_param(params))
      |> Map.put(:network_access, boolean_param(params, :network_access, true))
      |> Map.put(:context_warnings, boolean_param(params, :context_warnings, false))

    source
    |> changeset(params)
    |> validate_required([:workspace_path])
    |> cast(params, [:sandbox_backend])
    |> validate_required([:sandbox_backend])
    |> validate_inclusion(:sandbox_backend, @sandbox_backends,
      message: "must be one of #{Enum.join(@sandbox_backends, ", ")}"
    )
  end

  # The backend the caller asked for, from either key shape, falling back to
  # the default only when neither names one. A blank counts as absent: the New
  # Space form sends `nil` when the user leaves the picker alone, and `cast/4`
  # would otherwise write that `nil` through and fail `validate_required/2` on a
  # value the client never chose. An *unknown* value is passed through
  # unchanged, so `validate_inclusion/3` refuses it by name rather than the
  # default quietly replacing it.
  defp sandbox_backend_param(params) do
    [:sandbox_backend, "sandbox_backend"]
    |> Enum.map(&Map.get(params, &1))
    |> Enum.find(&present?/1)
    |> Kernel.||(@default_sandbox_backend)
  end

  defp present?(value), do: value not in [nil, ""]

  # A boolean value the caller asked for, from either key shape, falling back to
  # `default` when neither names one. `false` is a value, not an absence — which
  # is why this cannot be a `||` — and an unknown shape is passed through so
  # `cast/4` refuses it by name rather than the default quietly replacing it.
  #
  # `default` is passed rather than read from the column because the two columns
  # differ: a new space reaches the network unless told otherwise, and gets no
  # context-usage notices unless told otherwise (issue #176).
  defp boolean_param(params, field, default) do
    case Enum.find(
           [Map.get(params, field), Map.get(params, to_string(field))],
           &present?/1
         ) do
      nil -> default
      value -> value
    end
  end

  @doc """
  The suffix `Nest.Spaces` appends to a space's slug to name its root agent.
  """
  @spec root_agent_suffix() :: String.t()
  def root_agent_suffix, do: @root_agent_suffix

  # The slug becomes the root agent's name, so validate the *derived* name
  # rather than the slug: the rule (and the byte cap the suffix eats into)
  # belongs to the agent-name boundary, not to the slug's own shape.
  # `Slug.from_name/1` always produces a safe slug, so this only ever
  # rejects a client-supplied one.
  defp validate_slug(changeset) do
    validate_change(changeset, :slug, fn :slug, slug ->
      if PersistedAgent.valid_name?(slug <> @root_agent_suffix) do
        []
      else
        [slug: "must be usable as an agent name (lowercase letters, digits, `_` and `-`)"]
      end
    end)
  end

  # Generate a slug from `:name` when the caller didn't supply
  # one. Runs after `validate_required([:name])` so we always
  # have a name to slugify. We deliberately skip the
  # `valid?: true` guard here because the *next* step is
  # `validate_required([:slug])` — the slug we generate makes
  # that validation pass. The `valid?` flag stays false until
  # the trailing validations run.
  defp maybe_generate_slug(%Ecto.Changeset{} = changeset) do
    case fetch_change(changeset, :slug) do
      {:ok, slug} when is_binary(slug) and slug != "" ->
        changeset

      _ ->
        case fetch_change(changeset, :name) do
          {:ok, name} when is_binary(name) ->
            put_change(changeset, :slug, Slug.from_name(name))

          _ ->
            changeset
        end
    end
  end
end
