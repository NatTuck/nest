defmodule Nest.LLM.Runner do
  @moduledoc """
  Stateless HTTP client for the LLM call chain. Takes a
  `RunRequest` and a `RunContext`, makes the HTTP call,
  consumes the streaming response, and emits canonical
  events to a callback module.

  The runner is the "I/O half" of the chat turn: it knows
  how to talk to the provider, but it knows nothing about
  iteration, tool execution, message bookkeeping, or budget
  enforcement. The iteration state machine lives in the
  chat turn coordinator (a GenServer in PR 3; for now, a
  Task spawned by `ChatPipeline`).

  ## Streaming callbacks

  The consumer module implements:

    * `c.on_text(text, sent, ctx)` — invoked for each text
      delta. Should broadcast the delta and return the
      updated `sent` map.
    * `c.on_thinking(text, sent, ctx)` — invoked for each
      thinking delta. Same contract as `on_text`.
    * `c.on_signature(signature, ctx)` — invoked for the
      extended-thinking signature (Anthropic only).
    * `c.on_error(error, ctx)` — invoked on a stream-level
      error. The runner has already broadcast the error and
      the chat turn should finalize the partial and stop.
    * `c.on_response(response, ctx)` — invoked once with the
      final `RunResponse` after the stream ends cleanly.
    * `c.should_stop?(ctx)` — non-blocking mailbox check
      returning `true` if the chat turn should halt the
      stream (e.g. the user clicked Stop).

  The ctx is an opaque term the runner passes through to
  every callback; the consumer module is free to use it for
  whatever state it needs (e.g. the agent pid, the message
  index for delta broadcasts, the streaming accumulator).
  """

  alias Nest.LLM.Client
  alias Nest.LLM.ClientConfig
  alias Nest.LLM.RunRequest
  alias Nest.LLM.RunResponse
  alias Nest.LLM.StreamConsumer

  require Logger

  @type ctx :: term()
  @type consumer :: module()

  @doc """
  Build a `RunRequest` from a `RunContext`. The
  `RunContext` is the orchestration-side view; the
  `RunRequest` is the provider-facing view. Kept as a
  separate function so the wire format can diverge from the
  orchestration schema without rewiring callers.
  """
  @spec build_request(map()) :: RunRequest.t()
  def build_request(ctx) do
    %RunRequest{
      # System messages (initial at position 0, late reminders at
      # later positions) stay in the messages array. Each client
      # shapes them for its wire protocol.
      messages: ctx.messages,
      tools: ctx.tools,
      tool_choice: tool_choice_for(ctx.tools, ctx.tool_choice),
      model: ctx.client_config.model,
      thinking_effort: ctx.client_config.thinking_effort,
      max_tokens: Map.get(ctx, :max_tokens),
      metadata: %{}
    }
  end

  # A request with no tools must not carry `tool_choice: :auto`: some
  # models read that as "you may still generate tool-call syntax" and
  # emit raw tool-call XML even though no tools were defined (see the
  # max-iterations fix in `notes/fix-real-api-calls.md`). Force `:none`
  # whenever the tool list is empty, matching the compactor and
  # max-iteration calls; otherwise honor the caller's choice.
  defp tool_choice_for(tools, _choice) when tools in [nil, []], do: :none
  defp tool_choice_for(_tools, choice), do: choice

  @doc """
  Build the opts list passed to the provider client. The
  `agent_pid` is threaded through so a test's per-agent
  mock client (e.g. `Nest.LLM.MockClient`) can find the
  queue scoped to this agent pid. The real OpenAI /
  Anthropic clients ignore unknown keys.
  """
  @spec build_opts(map()) :: keyword()
  def build_opts(ctx) do
    [
      base_url: ctx.client_config.base_url,
      api_key: ctx.client_config.api_key,
      first_byte_timeout: ctx.client_config.first_byte_timeout,
      stream_idle_timeout: ctx.client_config.stream_idle_timeout,
      agent_pid: ctx.agent_pid
    ]
  end

  @doc """
  Run a single streaming completion. Consumes the
  provider's event stream, dispatches canonical events to
  the supplied callbacks, and returns `{:ok, response}`
  on a clean stream or `{:error, term}` on a stream-level
  error.

  Callbacks is a map (see the `callbacks` type). The
  `should_stop/0` callback is consulted between events;
  when it returns `true` the stream halts and
  `request/2` returns `{:ok, nil}`.

  On a connection-level error (the client returns
  `{:error, reason}` rather than a stream), `on_error/1`
  is invoked and `request/2` returns `{:error, reason}`.
  """
  @spec request(map(), callbacks()) ::
          {:ok, RunResponse.t() | nil} | {:error, term()}
  def request(ctx, callbacks) do
    request = build_request(ctx)
    opts = build_opts(ctx)

    case ctx.client_config.client.run(request, opts) do
      {:ok, stream} ->
        consume(stream, callbacks)

      {:error, reason} ->
        if on_error = callbacks[:on_error], do: on_error.(reason)
        {:error, reason}
    end
  end

  @doc """
  Consume the streaming event envelope, dispatching to the
  consumer's callbacks. The `callbacks` is a map of
  2-arity (text/thinking + sent) and 1-arity functions;
  see `request/3` for the full callback list.

  Returns `{:ok, response}` on a clean stream (the consumer
  has been notified via `on_response/1`); `{:ok, nil}` if
  the stream halted cooperatively (no response to report);
  or `{:error, reason}` on a stream-level error (the
  consumer has been notified via `on_error/1`).

  The accumulator is the source of truth for parsed tool
  calls and usage. The `{:done, _}` event's
  `response.tool_calls` (when set) carries whatever the
  client decided to put there, which may be plain maps
  (mock) or `Nest.LLM.Tool` structs. We replace it with
  the accumulator's normalized `Nest.Messages.ToolCall`
  list so downstream consumers can pattern-match on the
  struct. `usage` is propagated from the accumulator too,
  since some clients (and the test mock) emit
  `{:usage, _}` events without echoing the value back into
  the `:done` response payload.
  """
  @type callbacks :: %{
          on_text: (String.t(), map() -> map()),
          on_thinking: (String.t(), map() -> map()),
          on_signature: (String.t() -> any()),
          on_response: (RunResponse.t() -> any()),
          on_error: (term() -> any()),
          should_stop: (-> boolean())
        }

  @spec consume(Enumerable.t(), callbacks()) ::
          {:ok, RunResponse.t() | nil} | {:error, term()}
  def consume(stream, callbacks) do
    stream_consumer = build_stream_consumer(callbacks)
    StreamConsumer.reduce(stream, stream_consumer) |> dispatch_reducer_result(callbacks)
  end

  defp build_stream_consumer(callbacks) do
    %StreamConsumer{
      on_text: callbacks[:on_text] || (& &1),
      on_thinking: callbacks[:on_thinking] || (& &1),
      on_signature: callbacks[:on_signature] || (& &1),
      # Pass tool-call hooks through with no default so callers
      # that don't supply them (e.g. the compactor) get the
      # default-nil no-op path in `StreamConsumer.dispatch/3`.
      # The HTTP worker supplies both hooks so its Agent can
      # forward the canonical `:tool_call_start` /
      # `:tool_call_delta` events to the JS streaming partial.
      on_tool_call_start: callbacks[:on_tool_call_start],
      on_tool_call_delta: callbacks[:on_tool_call_delta],
      should_stop: callbacks[:should_stop] || fn -> false end
    }
  end

  defp dispatch_reducer_result({acc, %RunResponse{} = response, nil, _sent}, callbacks) do
    normalized = normalize_response(response, acc)
    if on_response = callbacks[:on_response], do: on_response.(normalized)
    {:ok, normalized}
  end

  # Stream halted cooperatively (user clicked Stop). No
  # final response to report.
  defp dispatch_reducer_result({_acc, nil, nil, _sent}, _callbacks), do: {:ok, nil}

  defp dispatch_reducer_result({_acc, _response, error, _sent}, callbacks)
       when not is_nil(error) do
    if on_error = callbacks[:on_error], do: on_error.(error)
    {:error, error}
  end

  # Merge the accumulator's parsed tool calls and usage
  # into the final response. The accumulator is the
  # canonical source for these fields because some clients
  # (and the test mock) emit `{:usage, _}` and
  # `{:tool_call_start, _}` / `{:tool_call_delta, _}`
  # events without echoing the parsed values back into
  # the `{:done, _}` response payload.
  defp normalize_response(%RunResponse{} = response, acc) do
    finalized = Client.finalize(acc, response.model)

    %{
      response
      | tool_calls: finalized.tool_calls,
        text: response.text || finalized.text,
        thinking: response.thinking || finalized.thinking,
        thinking_signature: response.thinking_signature || finalized.thinking_signature,
        usage: response.usage || finalized.usage,
        stop_reason: finalized.stop_reason || response.stop_reason
    }
  end

  @doc """
  Format an HTTP error tuple as a user-facing error string.
  Centralized here so the runner's error path produces the
  same `[Source: ...]` tag as the Agent's other error
  sites.
  """
  @spec format_error(term()) :: String.t()
  def format_error({type, status, ""}) when is_integer(status),
    do: "Error: HTTP #{status}: #{type}"

  def format_error({type, status, body}) when is_integer(status),
    do: "Error: HTTP #{status}: #{type}\n#{truncate_body(body)}"

  # A provider that reports a failure *inside* an otherwise-successful stream.
  # Measured on typhon:8002, which rejects an unsupported `reasoning_effort` with
  # HTTP **200** and then these frames:
  #
  #     data: {"error":{"message":"request admission failed: ValueError: V4.1
  #            reasoning_effort must be low, high, max, or an integer in 1..100",
  #            "type":"server_error"}}
  #     data: [DONE]
  #
  # There is no status and no body to render, so this map used to reach the
  # catch-all below and print as `Error: %{"message" => ..., "type" => ...}` —
  # visible, but unreadable, and it is the exact path a rejected effort takes.
  # The provider's own message is the useful part, so it leads.
  def format_error(%{"message" => message} = error) when is_binary(message) do
    body = truncate_body(message)

    case error["type"] do
      type when is_binary(type) and type != "" -> "Error: #{body} (#{type})"
      _unstated -> "Error: #{body}"
    end
  end

  # Transport-level failure (connection refused, socket reset,
  # Finch timeout, etc.). `OpenAIClient.error_event_from_map/1`
  # tags transport failures with `status: :transport` and puts
  # the inspected `Req` reason in `body`. Render it on its own
  # line so the user sees the actual cause instead of the bare
  # `"request_failed"` literal the SSE chunk is tagged with.
  def format_error({type, :transport, body}) do
    formatted_body =
      case body do
        "" -> ""
        nil -> ""
        binary -> "\n#{truncate_body(binary)}"
      end

    "Error: #{type}#{formatted_body}"
  end

  # The upstream went silent past one of the provider's two silence bounds.
  # Lead with the duration *and* name the bound, so the reader knows whether a
  # slow prefill ran out (first-byte) or a live stream died (stream idle) —
  # they mean opposite things and the fix differs.
  def format_error({:stream_idle_timeout, {bound, ms}}) when is_integer(ms) do
    "Error: the provider sent nothing for #{ms}ms (#{timeout_bound(bound)} timeout)"
  end

  def format_error({:stream_idle_timeout, _other}) do
    "Error: the provider sent nothing; request aborted"
  end

  # The body ended without a terminator (`[DONE]` / `message_stop` /
  # `finish_reason`): the connection dropped mid-response. Any partial
  # text that arrived is preserved alongside this message.
  def format_error({:stream_incomplete, _reason}) do
    "Error: the model's response stream ended unexpectedly " <>
      "(connection dropped before the response completed)"
  end

  def format_error(error), do: "Error: #{inspect(error)}"

  @doc """
  Whether `error` is worth retrying at the **agent** level: a failure that
  another attempt could plausibly survive.

  This is the classification the retry funnel (`Nest.Agents.Agent.Machine.Retry`)
  keys on, and it is deliberately *not* the same question Req's retry policy
  asks. Req retries a request that never got a body; this answers for the
  failures that reach the agent, which Req has already done everything it could
  about — a stream that died after it started, a silence watchdog, or a request
  that failed after Req's own two attempts.

  Fail closed: an unrecognised shape is **not** retryable, so a permanent error
  shows its message immediately instead of after 21 seconds of backoff. The
  user can still press Retry — a human who fixed their key deserves the button
  — but the runtime does not loop on its own.
  """
  @spec retryable?(term()) :: boolean()
  def retryable?({_type, status, _body}) when is_integer(status),
    do: status in [408, 409, 425, 429] or status >= 500

  # Transport: the request never reached the provider (connection refused,
  # socket reset, a Finch timeout).
  def retryable?({_type, :transport, _body}), do: true

  # The provider went silent past one of its two bounds — a slow prefill or a
  # dead stream. Both are worth another attempt.
  def retryable?({:stream_idle_timeout, _}), do: true

  # The body ended without a terminator: the connection dropped mid-response.
  def retryable?({:stream_incomplete, _}), do: true

  # A provider that reports a failure *inside* an otherwise-successful stream
  # (HTTP 200, then an error frame). Its `type` is the only signal there is.
  def retryable?(%{"type" => type})
      when type in ["server_error", "overloaded_error", "rate_limit_error"],
      do: true

  def retryable?(%{"type" => type}) when is_binary(type), do: false
  def retryable?(_other), do: false

  defp timeout_bound(:first_byte), do: "first-byte"
  defp timeout_bound(:stream_idle), do: "stream idle"
  defp timeout_bound(_other), do: "unspecified"

  @body_truncate_bytes 500

  defp truncate_body(""), do: ""
  defp truncate_body(nil), do: ""

  defp truncate_body(body) when is_binary(body) do
    if String.length(body) > @body_truncate_bytes,
      do: String.slice(body, 0, @body_truncate_bytes) <> "\n...(truncated)",
      else: body
  end

  defp truncate_body(other), do: inspect(other)

  # Render a request's wire-format payload for the api_log
  # stream. Kept here (next to `build_request/1`) so the
  # wire format and the request shape evolve together.
  @doc false
  @spec format_request_payload(ClientConfig.t(), RunRequest.t(), keyword()) :: map()
  def format_request_payload(%ClientConfig{client: client} = _cc, request, opts) do
    client.format_request_payload(request, opts)
  end
end
