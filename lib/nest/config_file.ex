defmodule Nest.ConfigFile do
  @moduledoc """
  The two protected config files — `.nest` and `AGENTS.md` — and the one decision
  about their state.

  Both are **human-authored project config**, and an agent that can rewrite either
  drifts its own constraints: `.nest` grants host access, `AGENTS.md` states the
  project's policy. The runtime reads both on the **host** (`Nest.ProjectConfig`
  for one, `Nest.Agents.Agent.SystemPrompt` for the other) and hands them to the
  sandbox as read-only binds rather than letting it discover them, so a regular
  file at either path is the host's file by construction.

  A path that is *not* a regular file cannot be masked, and *omitting* the mask
  is not protection either — with no mount point over the path an `act` agent can
  delete a symlink and write a regular `.nest` declaring `[[mount]] path =
  "/home"`, which the next caps resolution honours. So `error/1` **refuses the
  workspace**, and it is called from every funnel: `Nest.Sandbox.workspace_error/1`
  (the choose-time path and `Sandbox.build/4`'s final gate),
  `Supervisor.start_under_supervisor/2` (the restart route, which never reaches
  `Sandbox.build/4`) and `Nest.Tools.ShellCmd` (the one place all three backends
  pass through for a command).

  The refusal is **unconditional on every backend**, `"none"` included. It is a
  property of the workspace rather than of the backend, so it answers the same
  question everywhere and cannot be sidestepped by changing the answer where
  enforcement is weaker.
  """

  require Logger

  @nest_name ".nest"
  @agents_md_name "AGENTS.md"

  @typedoc """
  What is at a config path: a regular file, nothing, or something Nest cannot
  protect (`:symlink`, `:directory`, `:hardlink`, `:unreadable`, or any other
  type).
  """
  @type state :: :regular | :absent | {:not_regular, atom()}

  @doc "The project's sandbox config file name."
  @spec nest_name() :: String.t()
  def nest_name, do: @nest_name

  @doc """
  The protected instruction file's name. One spelling, here, so nothing else has
  to carry a copy of the string.
  """
  @spec agents_md_name() :: String.t()
  def agents_md_name, do: @agents_md_name

  @doc """
  Which of the three states a config path is in.

  `{:not_regular, type}` is a path that exists but is not a regular file. Reading
  it would follow a symlink; masking it would either be a no-op (the mount lands
  on the target, leaving the link replaceable in the read-write workspace bind) or
  wedge every command in the workspace (`bwrap` cannot create the mount point when
  the target is outside it). So it is neither read nor masked, and `error/1`
  refuses the workspace.

  This function is pure. The warning lives in `error/1`, which is the gate.
  """
  @spec state(String.t()) :: state()
  def state(path) do
    case File.lstat(path) do
      # A hardlink is a regular file whose bytes another name also reaches, so a
      # mask over *this* path protects nothing: an agent that writes the other
      # name rewrites the bytes the host read picks up, which is the same
      # escalation as a symlink. `lstat` answers it on the host — `links` is the
      # inode's link count — so this is a refusal, not a residual. (An agent
      # cannot *create* one: `ln` across the workspace bind is `EXDEV`, and `mv`
      # over the mount point is `EBUSY`.)
      {:ok, %File.Stat{type: :regular, links: links}} when links > 1 ->
        {:not_regular, :hardlink}

      {:ok, %File.Stat{type: :regular}} ->
        :regular

      {:ok, %File.Stat{type: type}} ->
        {:not_regular, type}

      {:error, :enoent} ->
        :absent

      # Anything else is a path we could not inspect — `:eacces` on a directory in
      # the way, `:eloop` on a symlink cycle. The safe default is the refusal, not
      # the mask: masking `/dev/null` over a path we could not look at would bind
      # over something we do not understand.
      {:error, _reason} ->
        {:not_regular, :unreadable}
    end
  end

  @doc """
  Read a config file: `{:ok, content}`, `:absent`, `{:not_regular, type}`, or
  `{:error, reason}` for a regular file the OS will not let us read.

  The type decision is `state/1`; this only adds the bytes.
  """
  @spec read(String.t()) :: {:ok, binary()} | {:error, term()} | :absent | {:not_regular, atom()}
  def read(path) do
    case state(path) do
      :regular ->
        case File.read(path) do
          {:ok, content} -> {:ok, content}
          {:error, reason} -> {:error, reason}
        end

      other ->
        other
    end
  end

  @doc """
  Whether either protected config file in `workspace` is a path Nest cannot
  protect: `:ok`, or `{:error, {:config_file_not_regular, path, type}}`.

  Warns **once per path per BEAM**, in `:persistent_term`. `ProjectConfig.load/1`
  runs on every prompt composition *and* every caps resolution, so a per-call log
  would flood the output. `:persistent_term` rather than an ETS table, or any
  other store with an owner: such a store has a lifetime, so "once per BEAM" was
  really "once per store lifetime", which made a test flake. A concurrent first
  call can log twice; that is benign.

  The keys are never removed, and every `put` costs the VM a scan of all
  processes — so this stays what it is, one write per refused path per BEAM, and
  never becomes a per-call memo.
  """
  @spec error(String.t() | nil) ::
          :ok | {:error, {:config_file_not_regular, String.t(), atom()}}
  def error(workspace) when is_binary(workspace) do
    Enum.find_value([@nest_name, @agents_md_name], :ok, fn name ->
      path = Path.join(workspace, name)

      case state(path) do
        {:not_regular, type} -> refuse(path, type)
        _regular_or_absent -> nil
      end
    end)
  end

  def error(_no_workspace), do: :ok

  @doc """
  The refusal as a sentence, for a `{:config_file_not_regular, path, type}` reason.

  One spelling, because three backends' worth of reply paths hand it to a user
  and a model: `Nest.Sandbox.build/4`'s final gate, the channel's
  `NestWeb.ErrorPayload`, and `Nest.Tools.ShellCmd`'s tool error.

  `:hardlink` gets its own wording because it is the one type where "is not a
  regular file" is false — a hardlink **is** a regular file — and where the
  generic remedy does not work: `cp` over a file with two names leaves the link
  count at two, so only removing the other name (or deleting and re-creating)
  gives the file one name again.
  """
  @spec error_message({:config_file_not_regular, String.t(), atom()}) :: String.t()
  def error_message({:config_file_not_regular, path, :hardlink}) do
    "#{path} has more than one name on disk (a hardlink), so a mask over this path " <>
      "protects nothing: writing the other name rewrites it. Remove the other name — " <>
      "or delete this file and copy it back — and try again."
  end

  def error_message({:config_file_not_regular, path, _type}) do
    "#{path} is not a regular file, so the sandbox cannot protect it from being " <>
      "rewritten. Replace it with a regular file."
  end

  defp refuse(path, type) do
    key = {:nest_config_file_not_regular, path}

    if :persistent_term.get(key, :unset) == :unset do
      :persistent_term.put(key, true)

      Logger.warning(
        "#{path} is #{describe(type)}, so Nest cannot protect it from being " <>
          "rewritten. This workspace is refused until it is a regular file."
      )
    end

    {:error, {:config_file_not_regular, path, type}}
  end

  defp describe(:symlink), do: "a symlink"
  defp describe(:directory), do: "a directory"
  defp describe(:unreadable), do: "unreadable"
  defp describe(:hardlink), do: "a hardlink to another name"
  defp describe(_other), do: "not a regular file"
end
