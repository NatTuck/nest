defmodule NestWeb.AgentChannel.InitPayload do
  @moduledoc """
  The agent channel's payload builders: the join `init` frame, and the two value
  shapes it shares with the `chat:sync` reply (`partial` and
  `contextLimitSource`).

  Split out of `NestWeb.AgentChannel` for the same reason `Join`, `Replies`,
  `Pane`, `History` and `Sync` are — that module is at the source-file cap — and
  because every key in one frame is a wire contract the client reads by name, so
  they belong in one place rather than spread across the channel's handlers.
  """

  alias Nest.Messages.Streaming
  alias Nest.Sandbox.ShellJobs

  def build(agent) do
    %{
      "name" => agent.name,
      "space_id" => agent.space_id,
      "model" => agent.model,
      "vocation" => agent.vocation,
      "workspace_path" => agent.workspace_path,
      "messageCount" => length(agent.messages),
      "lastCompactionIndex" => agent.last_compaction_index,
      "compactionCount" => agent.compaction_count,
      "status" => to_string(agent.status),
      "sequenceViolations" => agent.sequence_violations,
      "repairCommand" => agent.repair_command,
      "partial" => partial(agent.partial),
      "modes" => agent.modes,
      "defaultMode" => agent.default_mode,
      "currentMode" => agent.current_mode,
      "contextLimit" => agent.context_limit,
      "contextLimitSource" => source_to_string(agent.context_limit_source),
      "maxToolCalls" => agent.max_tool_calls,
      "maxToolCallsEffective" => agent.max_tool_calls_effective,
      "usage" => agent.usage,
      "inbox" => agent.pending_messages,
      "pendingMessageCount" => agent.pending_message_count,
      # The queue's delta-stream position (issue #27): `inbox` above is the full
      # list as of this sequence, so a client that stores both is in sync with
      # every `chat:inbox` delta that follows. Read from the same snapshot as
      # the list, never recomputed.
      "inboxSeq" => agent.inbox_seq,
      # The reply debt (issue #31 §1.8): always present, `[]` when nothing is owed.
      "owedReplies" => agent.owed_replies,
      # The provider failure the agent is showing, if any (issue #237): the same
      # phase-gated value the status payload carries, so a client that joins
      # while the agent is jammed — or between retries — renders the banner and
      # its Retry/Dismiss buttons without waiting for a frame.
      "lastError" => agent.last_error,
      "retryAttempt" => agent.retry_attempt,
      "retryMax" => agent.retry_max,
      "shellJobs" => ShellJobs.list({agent.space_id, agent.name})
    }
  end

  def partial(nil), do: nil

  def partial(%Streaming.AssistantAccumulator{} = acc) do
    Streaming.to_json_safe(acc)
  end

  # `agent.partial` arrives here already JSON-serialized from
  # `Nest.Agents.Agent.IntrospectionHandler.build_public_info/1`
  # (which runs `Streaming.to_json_safe/1` before returning the
  # info map). Pass through unchanged — running it through
  # `to_json_safe/1` again would error because the `defimpl
  # Jason.Encoder` is only defined for `%AssistantAccumulator{}`,
  # not for plain maps.
  def partial(%{} = payload), do: payload

  # The context_limit_source is an internal atom (`:config`, `:vllm`,
  # etc.) that survives the JSON wire trip as a string. Convert
  # up-front so the test assertions and the frontend payload agree
  # on shape.
  def source_to_string(nil), do: nil
  def source_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  def source_to_string(other), do: other
end
