defmodule Nest.Agents.Agent.Inbox.ModelNotice do
  @moduledoc """
  The queued model-change notice (issue #254), split out of
  `Nest.Agents.Agent.Inbox` to keep that module under the credo line cap.

  When an edit lands while the agent is not idle, the notice is queued as one
  `:runtime` inbox entry and the ordinary drain delivers it at the next
  boundary (a turn boundary, a compaction resume, or an unblock). The entry
  holds the notice **body only** — the drain's `Inbox.Render.entry_parts/2`
  adds `[From nest runtime | mode: M]` at render time, exactly as for any other
  queued entry.

  **Coalescing**: a still-queued model notice is replaced rather than followed,
  so the queue carries the latest facts and not two notices. The replacement is
  the delta protocol's ordinary pair — a remove frame for the old id, then an
  append frame for the new entry — so a client that applied both is exactly
  consistent.

  The entry carries an internal `notice: :model` marker that `Inbox.serialize/1`
  does not emit, so the wire shape is unchanged; it is what a later edit looks
  for to find the entry to supersede.
  """

  alias Nest.Agents.Agent
  alias Nest.Agents.Agent.Broadcasts
  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Inbox.Delivery
  alias Nest.Agents.Agent.Timeline

  @doc """
  Queue a model-change notice as one `:runtime` entry (issue #254).

  `body` is the notice text without the runtime header. A still-queued model
  notice is replaced so the queue carries the latest facts, not two notices.
  """
  @spec enqueue(Agent.t(), String.t()) :: Agent.t()
  def enqueue(state, body) do
    state = drop_queued(state)

    entry = %{
      id: Delivery.new_id(),
      from: nil,
      content: body,
      timestamp: DateTime.utc_now(),
      kind: :runtime,
      mode: nil,
      source: false,
      fulfilled_ids: [],
      parts: nil,
      notice: :model
    }

    state = %{state | live: %{state.live | inbox: state.live.inbox ++ [entry]}}
    state = Broadcasts.inbox_append(state, Inbox.serialize([entry]))

    Timeline.inbox(state, :enqueued,
      from: nil,
      kind: :runtime,
      content: body,
      count: length(state.live.inbox),
      disposition: :queued
    )

    state
  end

  # The entry a later edit supersedes, if one is still queued: drop it from the
  # queue and tell the wire, so the replace is a remove then an append rather
  # than a silent edit of an entry a client already holds.
  defp drop_queued(state) do
    case Enum.find(state.live.inbox, &(Map.get(&1, :notice) == :model)) do
      nil ->
        state

      entry ->
        state = %{state | live: %{state.live | inbox: List.delete(state.live.inbox, entry)}}
        Broadcasts.inbox_remove(state, [entry.id])
    end
  end
end
