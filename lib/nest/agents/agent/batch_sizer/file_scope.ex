defmodule Nest.Agents.Agent.BatchSizer.FileScope do
  @moduledoc """
  Restricts the team lead vocation to `*.md` files across all four file tools.

  A team lead's job is to delegate, not to read code or make code changes
  itself (issue #256). Its vocation grants the `file` group so it can keep
  planning notes in Markdown, and this pre-call gate refuses `file-read`,
  `file-write`, `file-edit` and `file-inspect` on anything that is not a
  Markdown file. Every other vocation passes through untouched.

  ## Why this lives here

  The check runs in `Nest.Agents.Agent.BatchSizer.execute_one/2` *before*
  `LLMTools.execute_one/3` runs the tool closure — the same pre-call seam the
  read-before-write gate uses (`BatchSizer.FilePolicy`), so the refusal is a
  structured `ToolResult{is_error: true, content: <reason>}` the model can act
  on. The agent's vocation is already on the turn context (`Turn.build_ctx/2`
  puts `:vocation` there), so no GenServer round-trip is needed.

  ## Matching

  The extension is checked on the resolved path when `Mounts.resolve/2`
  succeeds (otherwise on the raw argument) and matched case-insensitively, so
  `NOTES.MD` is allowed alongside `notes.md`. A path with no extension or a
  hidden file named `.md` (whose `Path.extname/1` is `""`) is refused.

  The resolved path is canonicalized with `Nest.FSPath.canonical/1` before the
  extension check, so a symlink named `notes.md` pointing at `lib/foo.ex` is
  refused on the target's extension (the gate reads the path the sandbox will
  actually open). A path whose components do not exist canonicalizes to the
  input path unchanged (`FSPath`'s fallback), so a not-yet-created `notes.md`
  is still allowed.

  The gate is an extension check only — it does not stat the target. A
  *directory* named `dir.md` passes this gate; the file tool itself refuses it
  (`EISDIR`), which is the right place for that error.
  """

  alias Nest.FSPath
  alias Nest.Messages.ToolCall
  alias Nest.Sandbox.Mounts

  @file_tools ~w(file-read file-write file-edit file-inspect)
  @restricted_vocation "team-lead"

  @doc """
  Pre-call hook for the four file tools. Returns `:ok` when the call may
  proceed, or `{:error, {:team_lead_md_only, path}}` when the team lead is
  trying to touch a non-Markdown path.
  """
  @spec check(ToolCall.t(), map()) :: :ok | {:error, {:team_lead_md_only, String.t()}}
  def check(%ToolCall{name: name} = tc, ctx) when name in @file_tools do
    if team_lead?(ctx), do: check_path(path_of(tc), ctx), else: :ok
  end

  def check(_tc, _ctx), do: :ok

  @doc """
  Translate the policy decision into the user-facing error string the LLM
  will see in its tool result.
  """
  @spec error_message(:ok | {:error, {:team_lead_md_only, String.t()}}) ::
          :ok | String.t()
  def error_message(:ok), do: :ok

  def error_message({:error, {:team_lead_md_only, path}}) do
    "The team lead may only use *.md files (got #{inspect(path)}). " <>
      "Only Markdown planning/notes files may be read or written by the team " <>
      "lead; delegate code reading and changes to a programmer minion."
  end

  defp team_lead?(%{vocation: %{slug: @restricted_vocation}}), do: true
  defp team_lead?(_ctx), do: false

  # A malformed call with no binary path is left to `LLMTools.validate_args/2`,
  # which is the authoritative gate for missing required fields.
  defp check_path(path, _ctx) when not is_binary(path), do: :ok

  defp check_path(path, ctx) do
    if markdown?(FSPath.canonical(resolved(path, ctx))),
      do: :ok,
      else: {:error, {:team_lead_md_only, path}}
  end

  defp path_of(%ToolCall{arguments: %{"path" => path}}), do: path
  defp path_of(_tc), do: nil

  defp resolved(path, ctx) do
    case Map.get(ctx, :mounts) do
      %Mounts{} = mounts ->
        case Mounts.resolve(path, mounts) do
          {:ok, full_path} -> full_path
          {:error, _} -> path
        end

      _ ->
        path
    end
  end

  defp markdown?(path), do: String.downcase(Path.extname(path)) == ".md"
end
