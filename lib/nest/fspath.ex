defmodule Nest.FSPath do
  @moduledoc """
  Pure filesystem-path helpers shared by the sandbox.

  These are the single source of truth for path canonicalization and
  containment.

  ## Canonicalization

  `canonical/1` resolves symlinks. `realpath` is needed only for that, so it is
  forked only when the path actually needs resolving: it contains a symlink, or
  it carries a spelling `Path.expand/1` rewrites (`..`, a leading `~`), so that
  the expansion is not the physical path. A path whose components all exist and
  none of which is a symlink is already canonical once `Path.expand/1` has
  normalized it, and every component is `File.lstat`ed to decide. That is a
  handful of syscalls instead of an OS process on a path that is reached per
  turn, per sandbox construction and per read-cap entry.

  When the path cannot be resolved — a component missing, a symlink loop, or
  `realpath` failing — `canonical/1` returns the **input** path unchanged, not
  the expanded one. Falling back to the literal path is deliberate: a write to a
  path whose parent doesn't exist must fail in the sandbox rather than be
  silently bound-and-created, and non-existent `fs.write` entries surface as
  bwrap "source not found" failures. Containment depends on seeing the literal
  path too.

  One shape is *not* the old fallback: GNU `realpath` canonicalizes a path whose
  **last** component is missing while its parents exist, so for a missing leaf
  the fork returned the expanded path and the scan returns the input. The two are
  the same string for an absolute, already-normalized spelling — which is why
  this is nearly invisible — and differ for a relative, `//` or trailing-slash
  one. The input is the safer of the two: it resolves nothing. And a missing leaf
  is refused either way by every caller that gates on it — a write cap binds a
  path bwrap cannot find, and a workspace is refused as `:workspace_missing`.

  ## Containment

  `under?/2` is the directory-boundary containment check used to reject a
  workspace at or under the scratch mount (`/tmp`) and to resolve tool paths
  against the workspace root.

  These helpers touch the filesystem only to canonicalize: one `lstat` per path
  component, and the `realpath` call when a symlink makes one necessary.
  """

  @doc """
  The canonical form of `path`: symlinks resolved, otherwise `Path.expand/1`.

  Returns `path` unchanged when it cannot be resolved (a missing component, a
  symlink loop, or `realpath` unavailable), which is what containment and the
  `.nest`/`AGENTS.md` masking rely on.
  """
  @spec canonical(String.t()) :: String.t()
  def canonical(path) when is_binary(path) do
    expanded = Path.expand(path)

    case scan(path, expanded) do
      :clean -> expanded
      :symlink -> realpath(path)
      :missing -> path
    end
  end

  # The empty string is a third spelling `Path.expand/1` rewrites — it expands to
  # the cwd — while `realpath("")` fails, so it is not a spelling of the cwd and
  # takes the same input-unchanged fallback the fork gives it. Without this, a
  # cap entry or workspace that is `""` would canonicalize to the cwd: a write
  # cap would bind the whole project directory read-write where the fork bound
  # nothing and failed loudly.
  defp scan("", _expanded), do: :missing

  # Whether `expanded` is already canonical: `:clean` when every component
  # exists and none is a symlink, `:symlink` when the fork is needed, and
  # `:missing` when the path cannot be resolved at all.
  defp scan(path, expanded) do
    if rewritten?(path) do
      :symlink
    else
      expanded |> Path.split() |> scan_components("")
    end
  end

  # `Path.expand/1` resolves a `..` lexically and expands a leading `~`; the
  # kernel resolves `..` *after* following whatever symlink precedes it, and
  # `realpath` knows nothing about `~`. A path either rewrite touches is
  # therefore not already canonical, so it takes the fork.
  defp rewritten?(path) do
    String.starts_with?(path, "~") or Enum.any?(Path.split(path), &(&1 == ".."))
  end

  defp scan_components([], _prefix), do: :clean

  # An expanded path is absolute, so its first component is the root and becomes
  # the prefix to walk from. It is not `Path.join`ed: `Path.join("", "/")` drops
  # the `/` instead of anchoring it.
  defp scan_components(["/" | rest], _prefix), do: scan_component(rest, "/")

  defp scan_components([part | rest], prefix),
    do: scan_component(rest, Path.join(prefix, part))

  defp scan_component(rest, full) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :symlink}} -> :symlink
      {:ok, %File.Stat{type: :directory}} -> scan_components(rest, full)
      # A non-directory is only a problem before the last component: `realpath`
      # fails there too, so the input-unchanged fallback is right.
      {:ok, _not_a_directory} when rest == [] -> :clean
      {:ok, _not_a_directory} -> :missing
      {:error, _reason} -> :missing
    end
  end

  # The fork, unchanged: the resolved path, or `path` when `realpath` fails.
  defp realpath(path) do
    case System.cmd("realpath", [path], stderr_to_stdout: true) do
      {output, 0} when output != "" -> String.trim_trailing(output)
      _ -> path
    end
  end

  @doc """
  True when `path` is `root` or lies beneath `root` (a directory
  boundary). `/` contains everything.
  """
  @spec under?(String.t(), String.t()) :: boolean()
  def under?(root, path) do
    root == "/" or path == root or String.starts_with?(path, root <> "/")
  end

  @doc """
  Resolve a tool path against the workspace root, mirroring the
  policy used across the file tools: absolute paths are used as-is,
  relative paths are joined onto `workspace`. Returns
  `{:ok, full_path}` or `{:error, message}` when a relative path has
  no workspace to resolve against.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def resolve(path, workspace) do
    cond do
      Path.type(path) == :absolute -> {:ok, path}
      is_nil(workspace) -> {:error, "No workspace configured for this agent"}
      true -> {:ok, Path.join(workspace, path)}
    end
  end
end
