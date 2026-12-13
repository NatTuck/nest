defmodule Nest.Agents.AgentStreamErrorTest do
  @moduledoc """
  The provider-failure path (`LLMStreamHandler`'s `on_error`, issue #237).

  A model call that fails mid-stream is an *attempt*, not a response. The agent
  retries it — re-sending the identical request, because nothing was appended —
  and jams when it cannot retry any further. In neither case does the error text
  or the attempt's partial reach the transcript: an attempt that may be re-sent
  cannot persist its text without making the re-send a different request.

  What the user sees instead is the `chat:error` frame (carrying `turnError`),
  the `:retrying` / `:llm_failed` status, and `lastError` on the status payload,
  so a reload still renders the failure.
  """
  use Nest.DataCase, async: true

  import ExUnit.CaptureLog

  # The turn fence. `Agent.chat/5` is a `GenServer.cast`, so no call returns once
  # the turn is finished and the turn's outcome is decided by arrival. The idle
  # `chat_status` frame is emitted last: fencing on it proves the frames asserted
  # below are already in this process's mailbox.
  #
  # The fence is a failure bound, not an expected duration. The idle broadcast
  # inherits the whole turn's latency (stream consumed, usage merged, message
  # appended, plus the retries, which in this suite are zero-delay). Measured in
  # the full suite at `max_cases: 16`: ~1.1 s for an error-only turn, vs 76 ms in
  # isolation — the suite's documented scheduling-race cost
  # (`notes/sketchy-slow-tests.md` §2/§10). 2 s clears the measured spread with
  # headroom while a genuinely stuck turn still fails as a fence.
  @turn_fence_ms 2_000

  alias Nest.Agents.Agent
  alias Nest.LLM.MockClient
  alias Nest.Messages.Assistant
  alias Nest.Messages.Part

  setup do
    Process.put(:nest_test_agent_pid, self())
    MockClient.start_link()
    MockClient.clear()

    on_exit(fn -> Process.delete(:nest_test_agent_pid) end)

    :ok
  end

  import Nest.Agents.AgentTestHelpers

  # The active transcript, read once, after the turn's idle fence.
  defp messages(pid), do: Agent.get_messages(pid)

  describe "a retryable stream error" do
    test "is retried, and the failed attempt's partial is not persisted" do
      # Some text streamed, then the connection dropped: a retryable failure
      # (`Runner.retryable?/1`). The next attempt succeeds, so the turn ends
      # normally — and the transcript holds the *second* attempt's text only.
      MockClient.set_stream_events(
        [{:text, "Halfway through..."}, {:error, {:stream_incomplete, :no_terminator}}],
        auto_done: false
      )

      MockClient.set_response("Recovered")

      {pid, _agent_id} = start_agent(%{model: %{name: "qwen3.5-plus"}})

      # `Broadcasts.turn_error/4` logs the failure, and `Broadcasts.error` is not
      # used, so this capture asserts the line rather than merely silencing it.
      log =
        capture_log(fn ->
          :ok = Agent.chat(pid, "Hello")

          # The attempt failed and the agent is between attempts. The failure
          # rides the status payload, phase-gated, with the attempt count.
          assert_receive {:chat_status, %{status: "retrying"} = status}, @turn_fence_ms
          assert status.lastError.message =~ "stream ended unexpectedly"
          assert status.retryAttempt == 1
          assert status.retryMax == 3

          # The failure itself, on the turn-error frame: no index (nothing was
          # appended) and the marker that keeps it off the connection banner.
          assert_receive {:chat_error, %{index: nil, turnError: true, content: content}}
          assert content =~ "stream ended unexpectedly"

          # The retry re-sent the same request and this time it answered.
          assert_receive {:chat_status, %{status: "idle"}}, @turn_fence_ms

          assert_receive {:chat_message,
                          {:assistant, %Assistant{parts: [%Part.Text{text: "Recovered"}]}}}
        end)

      assert log =~ "chat:error"

      # One user row, one assistant row: the retry did not re-append the request,
      # and the first attempt's "Halfway through..." is gone with the attempt.
      assert [{:system, _}, {:user, _}, {:assistant, %{parts: [%Part.Text{text: "Recovered"}]}}] =
               messages(pid)
    end

    test "jams once the budget is spent, after exactly three retries" do
      # The budget is `config/test.exs`'s `llm_retry_delays_ms: [0, 0, 0]`: three
      # retries, so the fourth failure jams. Zero delays keep this a mailbox hop
      # rather than 21 seconds of wall clock — no sleep, no timing dependence.
      for _ <- 1..4 do
        MockClient.set_error({:stream_idle_timeout, {:first_byte, 900_000}})
      end

      {pid, _agent_id} = start_agent(%{model: %{name: "qwen3.5-plus"}})

      log =
        capture_log(fn ->
          :ok = Agent.chat(pid, "Hello")

          assert_receive {:chat_status, %{status: "llm_failed"} = status}, @turn_fence_ms
          # Four failed attempts: the first plus the three retries.
          assert status.retryAttempt == 4
          assert status.retryMax == 3
          assert status.lastError.message =~ "the provider sent nothing"
        end)

      assert log =~ "chat:error"

      # Nothing was appended for any of the four attempts: no error row, and no
      # partial either. The turn is open (the user's row is the tail), which is
      # what lets Retry be a true re-send.
      assert [{:system, _}, {:user, _}] = messages(pid)
    end
  end

  describe "a non-transient stream error" do
    test "jams immediately, appending nothing" do
      # A 400 will fail identically however many times it is sent, so the agent
      # does not spend a retry on it: `Runner.retryable?/1` fails closed.
      MockClient.set_stream_events(
        [{:text, "Halfway through..."}, {:error, {"bad_request", 400, "invalid params"}}],
        auto_done: false
      )

      {pid, _agent_id} = start_agent(%{model: %{name: "qwen3.5-plus"}})

      log =
        capture_log(fn ->
          :ok = Agent.chat(pid, "Hello")

          assert_receive {:chat_status, %{status: "llm_failed"} = status}, @turn_fence_ms
          assert status.retryAttempt == 1
          assert status.lastError.message =~ "400"
        end)

      assert log =~ "chat:error"

      # The streamed "Halfway through..." is abandoned with the attempt. This is
      # the issue's headline: no error text, and no partial dressed up as one.
      assert [{:system, _}, {:user, _}] = messages(pid)
    end
  end
end
