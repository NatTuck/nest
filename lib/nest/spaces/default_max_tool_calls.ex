defmodule Nest.Spaces.DefaultMaxToolCalls do
  @moduledoc """
  The space's default tool-call cap (`spaces.default_max_tool_calls`, #252),
  edited on its own like `Nest.Spaces.ContextWarnings`.

  The value is a **space** property that a new agent in the space starts with
  unless the agent sets its own `max_tool_calls` override. It is not part of the
  sandbox environment: nothing about it reaches a command, so it is not on
  `Nest.Sandbox.Mounts`, and a save stops nothing, releases nothing, and owes no
  notice — hence one column write, and no latch.

  `nil` is a legitimate value: it means "this space names no default", and
  resolution falls through to the configured `max-tool-iterations` (and then the
  hardcoded 99). A live agent keeps the cap it started with; a per-agent edit
  (`Nest.Agents.Agent.ModelHandler`) is what moves a running agent's cap.
  """

  alias Nest.Repo
  alias Nest.Spaces.Space

  @doc """
  Set `space`'s default tool-call cap, returning the row as it now stands.

  A value the row already holds writes nothing — `Ecto.Changeset.change/2`
  records no change for it, and `Repo.update/1` sends no query for an empty
  changeset. The caller validates the value is `nil` or a positive integer
  before this (the edit payload gate); the guard here keeps the contract total.
  """
  @spec set(Space.t(), pos_integer() | nil) :: {:ok, Space.t()} | {:error, Ecto.Changeset.t()}
  def set(%Space{} = space, value)
      when is_nil(value) or (is_integer(value) and value > 0) do
    space
    |> Ecto.Changeset.change(default_max_tool_calls: value)
    |> Repo.update()
  end
end
