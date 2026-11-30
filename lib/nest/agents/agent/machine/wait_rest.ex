defmodule Nest.Agents.Agent.Machine.WaitRest do
  @moduledoc """
  The turn decision for a batch whose results carry a wait tool's
  `state: "waiting"` (issue #54), split out of `Machine.Transitions` for the
  credo file cap.

  The tool layer reports only the fact — the call registered a watch and its real
  result arrives later as a message — and the machine decides what that means,
  exactly as it owns every other action: rest in `:idle`, so the agent stops
  (with no further request) and a human can message it.

  Three details are load-bearing:

    * the synthetic assistant acknowledgement after the result. A `{:tool, _}`
      is a wire-`user` message, so resting on one would leave the idle agent
      on a user role — the shape `Repair.classify_load/2` and the compaction
      commit both heal — and the wake's own message would need the live
      bridge. The ack restores alternation *before* the idle, and
      `{:record_file_access}` runs ahead of it so it still reads the batch's
      own message (a mixed batch may carry a `file-read`).
    * the end of the turn is `{:finalize, :waiting}`, not `{:finalize, :clean}`
      (`Phase.finalize_tag/1`, which every site that ends a chat turn reads):
      the turn is over but nothing is complete, so the parent is *not* told the
      child finished. The agent reports when the message it is waiting for
      arrives and its own turn ends for real. The tag is emitted *before* the
      drain, so a drain that produces a follow event cannot skip it.
    * a queued message is not stranded, and is not delivered through a
      transient `:idle` either: with one waiting the machine stays where it is
      and the drain's `{:inbox_drain, …}` starts the delivered message's turn
      in place — the rule `Transitions.iterate/1` applies at every other turn
      boundary (issue #15). `force_finalize` keeps its "wrap this turn up now"
      meaning, exactly as it does there.

  ## The reply gate runs here too

  This is the one rest that is *not* the end of the agent's work: it registered a
  watch and the event will wake it. So `Machine.ReplyReminder` (issue #31 §1.5)
  is asked before the resting funnel gives anything up: an agent that owes a peer
  an answer is reminded and the turn continues. Without that the agent idled and
  the funnel discharged the debt with the turn, so a peer was told "did not
  reply" about an agent that was merely waiting for a background task — and the
  agent was never given the chance to answer before it went quiet.

  The gate's own budget bounds it: once the reminder is spent, this rest is the
  end of the turn and `Phase.rest/4` gives the debt up as it does at every other
  terminal site.

  A reminded turn ends *later*, but it is the same turn and the watch is still
  outstanding, so the `work.awaiting_watch` marker the batch sets rides it: its
  `{:finalize, _}` is `{:finalize, :waiting}` too (`Phase.finalize_tag/1`).
  Reporting completion there would make the answer the agent produces when the
  watch fires an `:already_terminal` no-op — the child finished, as far as its
  parent knew.
  """

  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Boundary
  alias Nest.Agents.Agent.Machine.Phase
  alias Nest.Agents.Agent.Machine.ReplyReminder
  alias Nest.Agents.Agent.Turn.ContextReminder
  alias Nest.Messages.MessageList
  alias Nest.Messages.ToolResult

  @doc """
  True when any result of the batch is one the tool layer marked as having no
  verdict yet.

  `BatchSizer` stamps `state: "waiting"` from its `:waiting` entry kind, which is
  what a wait tool's `{:waiting, content}` return becomes — so the machine tells a
  wait result from an ordinary one by the result itself, and a batch mixing a wait
  with ordinary tools ends the turn too.
  """
  @spec waiting?([term()]) :: boolean()
  def waiting?(results), do: Enum.any?(results, &match?(%ToolResult{state: "waiting"}, &1))

  @doc """
  Apply a wait batch's result to `machine`: continue the turn for a queued
  message, remind an agent that owes a reply, or rest.
  """
  @spec step(Machine.t(), term()) :: {:ok, [Machine.action()], Machine.t()}
  def step(machine, tool_msg) do
    # The turn registered a watch, so it is not finished however it ends: the
    # marker is what keeps its end from reporting completion to a tree parent
    # (`Phase.finalize_tag/1`). It is set on both branches — a queued message
    # continues the turn, and the watch is still outstanding.
    machine = %{machine | work: %{machine.work | awaiting_watch: true}}
    ack = MessageList.waiting_ack()
    actions = [{:append, tool_msg}, {:record_file_access}, {:append, ack}]

    if Boundary.inbox_count(machine.work.ctx) > 0 and not machine.work.force_finalize do
      # The turn continues with the queued message: the live working set is
      # left alone, exactly as it is at every other boundary that continues a
      # turn (`Transitions.iterate/1`), and the next dispatch resets it.
      {:ok, actions ++ [{:drain_inbox}], machine}
    else
      remind_or_rest(machine, actions, [tool_msg, ack])
    end
  end

  defp remind_or_rest(machine, actions, appended) do
    case ReplyReminder.decision(machine, machine.work.ctx.messages ++ appended) do
      {:remind, text, machine} ->
        # The reminder is a synthetic user message appended after the
        # acknowledgement, so the wire alternates; the phase is (re-)asserted as
        # `:generating`, as the gate's other sites do it, because entering
        # `:idle` would broadcast the transient idle #15 exists to prevent —
        # and an idle peer is by construction one with no debt. Re-asserting it
        # also keeps `step/2` from depending on `tool_results/2` having entered
        # the phase: `:iterate` is a no-op in `:idle`, so a caller that did not
        # would leave the reminder appended and the debt never discharged.
        reminder = ContextReminder.build_user_notice(text, machine.work.ctx.mode)
        machine = Phase.enter(machine, :chat, :generating, :http)
        {:ok, actions ++ [{:append, reminder}, :iterate], machine}

      :settle ->
        Phase.rest(
          machine,
          :chat,
          :waiting,
          actions ++ [Phase.finalize_tag(machine), {:drain_inbox}]
        )
    end
  end
end
