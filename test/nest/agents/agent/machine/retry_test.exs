defmodule Nest.Agents.Agent.Machine.RetryTest do
  @moduledoc """
  Unit tests for the provider-failure funnel (`Machine.Retry`, issue #237).

  The funnel is the one place that decides a failure's fate, so these are the
  pure-level pins: which phase a retryable failure enters, which a permanent one
  jams into, that neither appends anything, and that the two triggers (the
  backoff timer and the operator's Retry) are the same re-send. The user-visible
  behaviour — the transcript, the frames, the buttons — is pinned end-to-end by
  `AgentStreamErrorTest` and `AgentChannelChatTest`.
  """

  use ExUnit.Case, async: true

  import Nest.TestSupport.MachineTestHelpers

  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.Machine.Retry

  describe "a retryable failure" do
    test "enters :retrying, arms the backoff, and appends nothing" do
      m = state_at(:generating)
      ref = m.work.worker_ref

      assert {:ok, actions, next} = Machine.step(m, {:llm_error, ref, "boom", true})

      # Busy, not blocked: the agent will still answer, so it gives up no reply.
      assert next.phase == :retrying
      assert Machine.status_for(next) == :retrying
      assert next.work.retry_attempt == 1
      assert next.failure == %{message: "boom", source: "Machine.Retry.error/3", timer: nil}

      # The attempt's stream is abandoned and the failure is broadcast; the test
      # config's delays are `[0, 0, 0]`, so the timer's delay is 0 — a mailbox
      # hop, never a sleep.
      assert {:abandon_stream} in actions

      assert {:broadcast, {:turn_error, "boom", "Machine.Retry.error/3"}, nil} in actions
      assert {:arm_timer, 0, :retry_timer} in actions

      # The issue itself: nothing is appended, so the request can be re-sent.
      refute Enum.any?(actions, &match?({:append, _}, &1))
      refute Enum.any?(actions, &match?({:append_many, _}, &1))
    end

    test "re-sends on the timer without spending a tool iteration" do
      # A retry is not tool work. `resend/1` backs `iteration` off by one and the
      # dispatch's own increment restores it, so `max_iterations` — which bounds
      # the *tool* loop — is untouched however many times the user retries.
      base = state_at(:retrying)
      m = %{base | work: %{base.work | iteration: 2}}

      assert {:ok, [:iterate], re_sending} = Machine.step(m, :retry_timer)
      assert re_sending.phase == :generating
      assert re_sending.work.worker_kind == :http
      assert re_sending.work.iteration == 1

      # The attempt counter survives the dispatch (`work`, not `failure`): the
      # budget is per turn. A counter that reset here would retry forever.
      assert re_sending.work.retry_attempt == 1

      assert {:ok, dispatch_actions, dispatched} = Machine.step(re_sending, :iterate)
      assert dispatched.work.iteration == 2
      assert Enum.any?(dispatch_actions, &match?({:spawn_http, _}, &1))
    end

    test "the budget is spent after the configured number of retries" do
      # `config/test.exs` pins `llm_retry_delays_ms: [0, 0, 0]`: three retries, so
      # the fourth failure jams. Driven purely here; the end-to-end twin is
      # `AgentStreamErrorTest`.
      m = state_at(:generating)

      after_three =
        Enum.reduce(1..3, m, fn attempt, machine ->
          assert {:ok, _actions, retrying} =
                   Machine.step(machine, {:llm_error, machine.work.worker_ref, "boom", true})

          assert retrying.phase == :retrying
          assert retrying.work.retry_attempt == attempt

          {:ok, [:iterate], re_sending} = Machine.step(retrying, :retry_timer)
          %{re_sending | work: %{re_sending.work | worker_ref: make_ref()}}
        end)

      assert {:ok, actions, jammed} =
               Machine.step(after_three, {:llm_error, after_three.work.worker_ref, "boom", true})

      assert jammed.phase == :llm_failed
      assert jammed.work.retry_attempt == 4
      refute Enum.any?(actions, &match?({:arm_timer, _, _}, &1))
    end
  end

  describe "a failure that cannot be retried" do
    test "jams immediately and gives up a reply it owed" do
      m = Machine.owe_replies(state_at(:generating), ["alice"])

      assert {:ok, actions, jammed} =
               Machine.step(m, {:llm_error, m.work.worker_ref, "no", false})

      assert jammed.phase == :llm_failed
      # Blocked, so the funnel's give-up fires: the agent will not answer until
      # an operator acts, and whoever is waiting must be told.
      assert Enum.any?(actions, &match?({:give_up_replies, :llm_failed}, &1))
      refute Enum.any?(actions, &match?({:arm_timer, _, _}, &1))
      refute Enum.any?(actions, &match?({:append, _}, &1))
    end
  end

  describe "the operator's two answers" do
    test "retry re-sends and resets the budget" do
      # `state_at/1`'s failure-phase fixture already carries one failed attempt.
      m = state_at(:llm_failed)
      assert m.work.retry_attempt == 1

      assert {:ok, [:iterate], re_sending} = Machine.step(m, :retry_llm)
      assert re_sending.phase == :generating
      # The user is allowed to insist: a fresh budget, so a fixed API key gets
      # the full three retries again.
      assert re_sending.work.retry_attempt == 0
    end

    test "dismiss closes the turn and returns to idle" do
      m = state_at(:llm_failed)

      assert {:ok, actions, idle} = Machine.step(m, {:unblocked})

      assert idle.phase == :idle
      assert Machine.status_for(idle) == :idle
      # The terminal heal: nothing was appended while the call was failing, so
      # the open tail is closed here (or not, when it is already an assistant).
      assert {:finalize, %{"error" => true}} in actions
      assert {:drain_inbox} in actions
      # The failure is no longer current, so the banner and `agents-status` clear.
      assert idle.failure == nil
      assert Machine.current_failure(idle) == nil
    end
  end

  describe "the timer and the wire" do
    test "the armed ref is kept so a Stop can cancel it" do
      m = state_at(:retrying)
      ref = make_ref()

      assert {:ok, [], armed} = Machine.step(m, {:timer_armed, :retry_timer, ref})
      assert armed.failure.timer == ref
    end

    test "a late timer is ignored outside :retrying" do
      # A Stop or a jam moves the phase on, and the timer that was armed for the
      # old window must not resurrect a request nobody is waiting for.
      for phase <- [:idle, :llm_failed, :generating] do
        assert {:ignore, _reason, _m} = Machine.step(state_at(phase), :retry_timer)
      end
    end

    test "the wire form drops the timer reference and keeps the story" do
      # A reference is not JSON-encodable: this is what keeps a jammed agent's
      # status broadcast (and its `init` payload) from raising.
      m = state_at(:retrying)

      assert Machine.current_failure_payload(m) == %{
               message: "boom",
               source: "Machine.Retry.error/3",
               attempt: 1
             }

      assert Machine.retry_attempt(m) == 1
      assert Machine.retry_max() == 3

      # Phase-gated: nothing to show once the agent is working again.
      assert Machine.current_failure(%{m | phase: :generating}) == nil
      assert Machine.current_failure_payload(%{m | phase: :idle}) == nil
      assert Machine.retry_attempt(%{m | phase: :idle}) == nil
    end
  end

  describe "the funnel is the only door" do
    test "error/3 records the failure before it decides the phase" do
      # Both outcomes carry the message, so the jam that follows an unretryable
      # failure shows the same text the retry path would have shown.
      for {retryable?, phase} <- [{true, :retrying}, {false, :llm_failed}] do
        m = state_at(:generating)

        assert {:ok, _actions, next} =
                 Retry.error(m, "gone", retryable?)

        assert next.phase == phase
        assert Machine.current_failure(next).message == "gone"
      end
    end
  end
end
