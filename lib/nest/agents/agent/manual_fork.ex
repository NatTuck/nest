defmodule Nest.Agents.Agent.ManualFork do
  @moduledoc """
  The sequence boundary of a manual clone: "copy this agent as it was at message
  `index`".

  A manual clone is the parent's sequence **truncated at the fork point**, so
  that cloning from `A` at `K` produces the same agent whether or not `A` has
  compacted since. Every fact about the fork is therefore derived from `A`'s rows
  at or below `K`, never from `A`'s current compaction pointer:

  | field | value |
  | --- | --- |
  | `last_compaction_index` | the highest compaction marker at or below `K` |
  | `compaction_count` | the markers at or below `K` |
  | `preloaded_messages` | the live rows in `(boundary, K]` |
  | `fork_message_index` | `K + 1` |
  | `next_message_index` | `K + 1` |

  and the clone owns no rows of its own — the message it forked from is its last
  message, so `PreSpawn`'s clone path persists nothing (every preloaded index is
  below the fork).

  This is deliberately *not* `MessageList.build_clone_fork/4`. That appends the
  synthetic `agents-spawn` result/ack trio, which answers a real trailing tool
  call — a property of the *tool* clone path (`agents-spawn` with
  `clone_context: true`), not of a human forking a conversation at a message.

  ## Where the rows come from

  `K` is live when it is above the parent's boundary: those rows are in the
  parent's `chat_state.messages`, and no read is needed. Behind the boundary the
  parent does not hold them — `ChatState` never holds the archive — so they are
  read, capped at `K`, with the boundary and the marker count from the same
  read's marker rows. Compaction does not delete rows, so a fork point behind a
  *later* marker reads exactly what it did before that marker existed, which is
  the invariant in one sentence.

  ## The archived prefix

  The clone inherits the rows at or below its boundary from the parent, so the
  facts about them (`archived_summary/2`) are the parent's at that boundary —
  read as the projection `Nest.Persistence.Messages.archived_summary/3` exposes,
  not decoded. That is what lets `Nest.Agents.Agent.Init` see the inherited
  system row and leave a clone whose boundary is above index 0 unrenumbered.
  """

  alias Nest.Agents.Agent
  alias Nest.Persistence.Messages

  @typedoc """
  The fork's contribution to a clone's attrs — the keys `PreSpawn` merges over
  the inherited ones.
  """
  @type fork :: %{
          fork_message_index: pos_integer(),
          next_message_index: pos_integer(),
          preloaded_messages: [term()],
          last_compaction_index: integer(),
          compaction_count: non_neg_integer(),
          archived_summary: map()
        }

  @doc """
  The fork for a clone of `parent_state` at message `index`.

  `index` is an index the parent's sequence actually reaches: `0` (its system
  row) through one below its `next_message_index`. Anything else is
  `{:error, :index_not_found}` — a client asking to fork past the end of a
  conversation, which is a stale page rather than a bug to raise on.
  """
  @spec fork(Agent.t(), integer()) :: {:ok, fork()} | {:error, :index_not_found}
  def fork(%Agent{} = parent_state, index) when is_integer(index) do
    # `next_message_index` is the first index the parent has not written, so
    # everything below it is a fork point the parent's sequence reaches. This is
    # a read: the guard that keeps the live sequence single-writer
    # (`Nest.Agents.Agent.TurnStructureTest`) matches a `chat_state` *update*, so
    # reading it through the struct — or matching it in the head — is fine.
    next = parent_state.chat_state.next_message_index

    if index >= 0 and index < next do
      {:ok, derive(parent_state, index)}
    else
      {:error, :index_not_found}
    end
  end

  @doc """
  The facts about a clone's archived prefix: the parent's rows at or below
  `boundary`, as `Nest.Persistence.Messages.archived_summary/3` reports them.

  Public because the *tool* clone path needs it too: a clone that inherits a
  compacted parent's prefix inherits its system row with it, and a caller that
  passes `nil` instead makes `Init` renumber a clone whose boundary is above
  index 0.
  """
  @spec archived_summary(Agent.t(), integer()) :: map()
  def archived_summary(parent_state, boundary) do
    Messages.archived_summary(parent_state.space_id, parent_state.name, boundary)
  end

  defp derive(parent_state, index) do
    boundary = parent_state.chat_state.last_compaction_index

    {boundary, count, preloaded} =
      if index > boundary do
        live_prefix(parent_state, index)
      else
        stored_prefix(parent_state, index)
      end

    %{
      fork_message_index: index + 1,
      next_message_index: index + 1,
      preloaded_messages: preloaded,
      last_compaction_index: boundary,
      compaction_count: count,
      archived_summary: archived_summary(parent_state, boundary)
    }
  end

  # The fork point is above the parent's boundary, so the prefix is a slice of
  # what the parent is running. The filter is bounded on both sides on purpose:
  # `ChatState.messages` holds exactly the rows above the boundary and never a
  # compaction marker (a marker *is* the new boundary, so it lands on the
  # archived side — `MessageAppender.append_marker/2`), but saying so here makes
  # the slice self-consistent rather than dependent on that invariant holding.
  defp live_prefix(parent_state, index) do
    chat = parent_state.chat_state
    boundary = chat.last_compaction_index

    {boundary, chat.compaction_count,
     Enum.filter(chat.messages, fn {_role, %{index: at}} ->
       at > boundary and at <= index
     end)}
  end

  # The fork point is at or below the parent's boundary, so the parent no longer
  # holds those rows: two capped reads over its logical sequence — the marker rows
  # (which decide the boundary and the count) and then the live rows above that
  # boundary. The second read is bounded below by the boundary the first one
  # found, so a fork behind a much later marker still reads only the window it
  # needs.
  defp stored_prefix(parent_state, index) do
    markers = read(parent_state, cap: index, roles: ["compaction"])
    boundary = markers |> Enum.map(&index_of/1) |> Enum.max(fn -> -1 end)
    live = read(parent_state, cap: index, floor: boundary)

    {boundary, length(markers), live}
  end

  defp read(parent_state, opts) do
    Messages.load_slice(parent_state.space_id, parent_state.name, [limit: :all] ++ opts)
  end

  defp index_of({_role, %{index: at}}), do: at
end
