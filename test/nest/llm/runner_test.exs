defmodule Nest.LLM.RunnerTest do
  use ExUnit.Case, async: true

  alias Nest.LLM.Runner
  alias Nest.LLM.RunResponse
  alias Nest.LLM.Tool

  defp text_callbacks do
    %{
      on_text: fn _text, sent -> sent end,
      on_thinking: fn _text, sent -> sent end,
      should_stop: fn _ -> false end
    }
  end

  describe "format_error/1" do
    test "renders an integer-status http_error with a body on its own line" do
      assert Runner.format_error({"http_error", 429, "rate limited"}) ==
               "Error: HTTP 429: http_error\nrate limited"
    end

    test "renders an integer-status http_error with empty body as a single line" do
      assert Runner.format_error({"http_error", 500, ""}) ==
               "Error: HTTP 500: http_error"
    end

    test "renders a transport failure (status :transport) with the body as the cause" do
      # Regression for the typhon `request_failed` case: the SSE
      # chunk used to surface as the bare literal `"request_failed"`
      # because `error_event_from_map/1` discarded the body. The
      # canonical event now carries the body, and `format_error/1`
      # renders it so the user sees the real failure reason.
      assert Runner.format_error(
               {"request_failed", :transport,
                "%Finch.TransportError{reason: :econnrefused, source: %Mint.TransportError{reason: :econnrefused}}"}
             ) ==
               "Error: request_failed\n%Finch.TransportError{reason: :econnrefused, source: %Mint.TransportError{reason: :econnrefused}}"
    end

    test "renders a transport failure with a nil/empty body as a single line" do
      assert Runner.format_error({"request_failed", :transport, nil}) ==
               "Error: request_failed"

      assert Runner.format_error({"request_failed", :transport, ""}) ==
               "Error: request_failed"
    end

    test "truncates a very long transport-level body" do
      long_body = String.duplicate("a", 800)

      message = Runner.format_error({"request_failed", :transport, long_body})

      assert String.starts_with?(message, "Error: request_failed\n")
      assert String.contains?(message, "...(truncated)")
    end

    test "falls back to inspect for unrecognized error shapes" do
      assert Runner.format_error(:something_else) ==
               "Error: :something_else"
    end

    test "renders a provider error reported inside a successful stream" do
      # Measured: typhon:8002 rejects an unsupported reasoning_effort with HTTP
      # 200 and a single `{"error": {...}}` frame, then `[DONE]`. The frame
      # carries no status, so it used to reach the catch-all and print as an
      # inspected map — visible but unreadable, and this is the exact path a
      # rejected effort takes.
      assert Runner.format_error(%{
               "message" =>
                 "request admission failed: reasoning_effort must be an integer in 1..100",
               "type" => "server_error"
             }) ==
               "Error: request admission failed: reasoning_effort must be an integer in 1..100 (server_error)"

      # A message with no type is still rendered, without a dangling suffix.
      assert Runner.format_error(%{"message" => "upstream unavailable"}) ==
               "Error: upstream unavailable"
    end

    test "names which silence bound fired, and for how long" do
      # The provider has two bounds now, and they mean opposite things: a
      # first-byte timeout is a prefill that ran too long (raise the bound),
      # a stream idle timeout is a connection that died mid-stream (retry).
      # A bare duration would not say which, so the text does.
      assert Runner.format_error({:stream_idle_timeout, {:first_byte, 900_000}}) ==
               "Error: the provider sent nothing for 900000ms (first-byte timeout)"

      assert Runner.format_error({:stream_idle_timeout, {:stream_idle, 120_000}}) ==
               "Error: the provider sent nothing for 120000ms (stream idle timeout)"
    end

    test "a timeout event with no bound name still says the provider was silent" do
      assert Runner.format_error({:stream_idle_timeout, :something_else}) ==
               "Error: the provider sent nothing; request aborted"
    end
  end

  describe "consume/2 forwards tool-call hooks" do
    # Regression: `Runner.build_stream_consumer/1` used to drop
    # `on_tool_call_start` / `on_tool_call_delta` from the
    # `StreamConsumer` struct, so the HTTP worker's hooks that
    # forward `:delta_received` to the Agent mailbox were
    # silently inert. Without the forwarding, the JS never
    # saw `chat:delta` events with `partType: "tool_use_*"`
    # and tool calls only appeared once the assistant message
    # finalized.
    test "invokes on_tool_call_start and on_tool_call_delta for each event" do
      test_pid = self()

      events = [
        {:tool_call_start, %{id: "call_abc", name: "shell-cmd", index: 0}},
        {:tool_call_delta, %{id: "call_abc", index: 0, arguments_delta: "{\"command\":"}},
        {:tool_call_delta, %{id: "call_abc", index: 0, arguments_delta: "\"ls\"}"}},
        {:finish_reason, "tool_calls"},
        {:done, nil}
      ]

      callbacks = %{
        on_tool_call_start: fn event, sent ->
          send(test_pid, {:tool_call_start_fwd, event})
          sent
        end,
        on_tool_call_delta: fn event, sent ->
          send(test_pid, {:tool_call_delta_fwd, event})
          sent
        end,
        should_stop: fn _ -> false end
      }

      assert {:ok, _} = Runner.consume(events, callbacks)

      assert_received {:tool_call_start_fwd, %{id: "call_abc", name: "shell-cmd"}}
      assert_received {:tool_call_delta_fwd, %{arguments_delta: "{\"command\":"}}
      assert_received {:tool_call_delta_fwd, %{arguments_delta: "\"ls\"}"}}
    end

    test "compactor-style consumer (no tool hooks) still works" do
      # When the callbacks map omits tool-call hooks, the
      # consumer's default `nil` path takes over — no forward,
      # no crash. The compactor uses this shape.
      events = [
        {:tool_call_start, %{id: "call_x", name: "noop"}},
        {:finish_reason, "stop"},
        {:done, nil}
      ]

      callbacks = %{
        on_text: fn _text, sent -> sent end,
        on_thinking: fn _text, sent -> sent end,
        should_stop: fn _ -> false end
      }

      assert {:ok, _} = Runner.consume(events, callbacks)
    end
  end

  describe "consume/2 preserves the stop reason" do
    test "the accumulator's stop_reason wins over an empty done response" do
      events = [
        {:text, "partial"},
        {:finish_reason, "max_tokens"},
        {:done, %{response: %RunResponse{}}}
      ]

      assert {:ok, response} = Runner.consume(events, text_callbacks())
      assert response.stop_reason == "max_tokens"
      assert response.text == "partial"
    end

    test "falls back to the done response's stop_reason when the accumulator has none" do
      events = [{:done, %{response: %RunResponse{stop_reason: "stop"}}}]

      assert {:ok, response} = Runner.consume(events, text_callbacks())
      assert response.stop_reason == "stop"
    end
  end

  describe "build_request/1" do
    test "threads the client_config thinking effort into the RunRequest" do
      cc = %Nest.LLM.ClientConfig{model: "qwen3.5-plus", thinking_effort: "off"}
      ctx = %{client_config: cc, messages: [], tools: [], tool_choice: :auto}

      assert Runner.build_request(ctx).thinking_effort == "off"
    end

    test "spreads ctx.max_tokens into the RunRequest" do
      cc = %Nest.LLM.ClientConfig{model: "qwen3.5-plus"}
      ctx = %{client_config: cc, messages: [], tools: [], tool_choice: :auto, max_tokens: 4_321}

      assert Runner.build_request(ctx).max_tokens == 4_321
    end

    test "forces tool_choice :none when there are no tools" do
      ctx = %{
        client_config: %Nest.LLM.ClientConfig{model: "qwen3.5-plus"},
        messages: [],
        tools: [],
        tool_choice: :auto
      }

      assert Runner.build_request(ctx).tool_choice == :none
    end

    test "honors the caller's tool_choice when tools are present" do
      tool = %Tool{name: "shell-cmd", description: "run", parameters_schema: %{}}

      ctx = %{
        client_config: %Nest.LLM.ClientConfig{model: "qwen3.5-plus"},
        messages: [],
        tools: [tool],
        tool_choice: :auto
      }

      assert Runner.build_request(ctx).tool_choice == :auto
    end
  end
end
