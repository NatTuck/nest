defmodule Nest.Agents.Agent.Inbox.Loss do
  @moduledoc """
  The reply-obligation loss log of `Nest.Agents.Agent.Inbox`, split out to keep
  that module under the credo line cap.

  Two kinds of loss, both in-process state that goes away with the process:

    * a **debt** (`Machine.owed_replies`) — a query that was delivered, so the
      requester is owed an answer and its `agents-wait` simply times out;
    * a **queued `:query` entry** — a query that was never delivered, so it set
      no debt at all (issue #31 §1.3: the obligation is incurred at delivery)
      and no give-up will ever fire for it. The requester waits for an answer
      that cannot come, and this warning is the only trace of it.

  A stop — an archive, a reload, a crash, a supervisor shutdown — is the
  accepted disposition for a process that is going away (issue #31 decision
  12), but the server log must show what went with it.
  """

  require Logger

  alias Nest.Agents.Agent
  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Machine

  @doc """
  Log the reply obligations this agent loses with its process.
  """
  @spec log_lost_replies(Agent.t()) :: :ok
  def log_lost_replies(state) do
    warn_unpaid_replies(state, Machine.owed_senders(state.live.machine))
    warn_queued_queries(state, queued_query_senders(state))
  end

  defp warn_unpaid_replies(_state, []), do: :ok

  defp warn_unpaid_replies(state, senders) do
    Logger.warning(
      "[agent:#{state.name}] stopping with unpaid replies to #{inspect(senders)}: " <>
        "the obligation is in-process state and is lost"
    )
  end

  defp warn_queued_queries(_state, []), do: :ok

  defp warn_queued_queries(state, senders) do
    Logger.warning(
      "[agent:#{state.name}] stopping with undelivered queued queries from " <>
        "#{inspect(senders)}: the queue is in-process state and is lost"
    )
  end

  # One name per requester with a query still queued (a sender that queued two
  # has one loss), sorted so the line is stable.
  defp queued_query_senders(state) do
    state.live.inbox |> Inbox.query_senders() |> Enum.uniq() |> Enum.sort()
  end
end
