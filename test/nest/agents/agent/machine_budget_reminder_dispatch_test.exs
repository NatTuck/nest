defmodule Nest.Agents.Agent.Machine.BudgetReminderDispatchTest do
  @moduledoc """
  The iteration-budget reminder is only computed once a turn has actually spent
  a tool round.

  On a turn's first request (`iteration == 0`) a small cap (1 or 2) would
  otherwise announce "Last tool call round" before the model has called
  anything — and a model reading the `Tool limit?` attention pair can echo it
  instead of answering the user. With the gate, a cap of 1 never warns (the
  model gets the forced-final request after its one round), a cap of 2 warns
  before round 2, and a cap of 5 warns after three rounds.
  """

  use ExUnit.Case, async: true

  import Nest.TestSupport.MachineTestHelpers

  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Phase

  # `:iterate` from a chat turn's generating phase reaches `do_dispatch_http`,
  # which is the one site that computes the reminder.
  defp dispatch(max_iterations, iteration) do
    base = state_at(:generating)

    m = %{base | work: %{base.work | max_iterations: max_iterations, iteration: iteration}}

    {:ok, actions, next} = Machine.step(m, :iterate)
    assert Enum.any?(actions, &match?({:spawn_http, _}, &1))
    next
  end

  test "a cap of 1 never warns: the first request has spent no round and the forced final has none left" do
    assert dispatch(1, 0).work.pending_notice == nil
    assert dispatch(1, 1).work.pending_notice == nil
  end

  test "a cap of 2 warns before the second round, not before the first" do
    assert dispatch(2, 0).work.pending_notice == nil
    assert dispatch(2, 1).work.pending_notice =~ "Last tool call round"
  end

  test "a new turn starts with no pending reminder, so a stopped turn cannot leak one" do
    # A turn that ends without a response dispatch (stop, jam, HTTP error) can
    # leave a reminder pending. `Phase.init_turn/2` is the turn boundary, so it
    # clears the slot: the next turn's first dispatch must not inherit the old
    # turn's notice.
    base = state_at(:generating)
    stale = %{base | work: %{base.work | pending_notice: "Last tool call round. Leaked."}}

    cleared = Phase.init_turn(stale, {:user_message, user()})
    assert cleared.work.pending_notice == nil
  end

  test "a new chat turn's dispatch does not inherit a reminder left by a stopped turn" do
    # The behavior-level half of the `Phase.init_turn/2` unit test: a machine
    # resting in `:idle` with a stale slot must start its next turn clean.
    stale = %{
      state_at(:idle)
      | work: %{state_at(:idle).work | pending_notice: "Last tool call round. Leaked."}
    }

    {:ok, _actions, generating} = Machine.step(stale, {:chat_request, {:user_message, user()}})
    {:ok, actions, next} = Machine.step(generating, :iterate)

    assert Enum.any?(actions, &match?({:spawn_http, _}, &1))
    assert next.work.pending_notice == nil
  end

  test "a cap of 5 warns with 2 rounds remaining after three rounds" do
    assert dispatch(5, 0).work.pending_notice == nil
    assert dispatch(5, 2).work.pending_notice == nil
    assert dispatch(5, 3).work.pending_notice =~ "2 tool call rounds remaining"
    assert dispatch(5, 4).work.pending_notice =~ "Last tool call round"
  end
end
