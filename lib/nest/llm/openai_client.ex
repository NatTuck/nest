defmodule Nest.LLM.OpenAIClient do
  @moduledoc """
  OpenAI-compatible LLM client.

  Speaks the wire format of any provider that exposes a
  `/v1/chat/completions` endpoint with SSE streaming, including
  OpenAI, OpenRouter, DashScope (Qwen), DeepSeek, vLLM, and
  llama.cpp's server. Extends the OpenAI shape with the
  `reasoning_content` delta field emitted by reasoning models
  (Qwen QwQ, DeepSeek R1, llama.cpp with `--reasoning`).

  ## Model-name defaults

  `format_request_payload/2` fills in model-specific `top_p` /
  `max_tokens` from `Nest.LLM.GenerationDefaults` when the caller
  didn't set a value. The defaults are shared with the Anthropic
  client so a model gets the same treatment whichever protocol its
  provider is probed as.
  """

  @behaviour Nest.LLM.Client

  alias Nest.LLM.Client
  alias Nest.LLM.GenerationDefaults
  alias Nest.LLM.HttpWorker
  alias Nest.LLM.RunRequest
  alias Nest.LLM.RunResponse
  alias Nest.LLM.SSE.Parser
  alias Nest.Messages.Assistant
  alias Nest.Messages.Part
  alias Nest.Messages.System
  alias Nest.Messages.Tool
  alias Nest.Messages.User

  @impl Nest.LLM.Client
  def run(%RunRequest{} = request, opts) do
    url = normalize_endpoint(opts[:base_url], "/chat/completions")
    api_key = Keyword.fetch!(opts, :api_key)
    first_byte_timeout = Client.first_byte_timeout(opts)
    parent = self()

    worker =
      spawn_link(fn -> http_worker(parent, url, api_key, request, opts, first_byte_timeout) end)

    {:ok,
     consume_sse_from_mailbox(
       worker: worker,
       first_byte_timeout: first_byte_timeout,
       stream_idle_timeout: Client.stream_idle_timeout(opts)
     )}
  end

  # The HTTP call and the body iteration both run in the worker
  # process. `%Req.Response.Async{}` is process-bound to whoever
  # called `Req.post` — iterating from a child process raises
  # `expected to read body chunk in the process which made the
  # request`. The worker is its own `Req.post` caller, so it can
  # drain the body. All non-200 / error paths are surfaced as
  # synthetic SSE chunks so the consumer always sees a single,
  # uniform event stream. The dispatch logic lives in
  # `Nest.LLM.HttpWorker.handle_response/4`; this function only
  # owns the OpenAI-specific Req options.
  defp http_worker(parent, url, api_key, request, opts, first_byte_timeout) do
    ctx = HttpWorker.context(url, request.model, request.messages, opts)

    result =
      Req.post(
        url,
        [
          json: build_payload(request, opts),
          receive_timeout: first_byte_timeout,
          into: :self,
          http_errors: :return
        ] ++ Client.bearer_auth_opts(api_key) ++ HttpWorker.retry_opts(opts)
      )

    HttpWorker.handle_response(result, parent, "OpenAIClient", &format_error_chunk/3, ctx)
  end

  defp format_error_chunk(kind, status, body) do
    "data: " <> Jason.encode!(%{error: kind, status: status, body: body}) <> "\n\n"
  end

  @impl Nest.LLM.Client
  def format_request_payload(%RunRequest{} = request, _opts) do
    payload = %{
      "model" => request.model,
      "messages" => build_wire_messages(request.messages),
      "stream" => true,
      "stream_options" => %{"include_usage" => true}
    }

    payload
    |> Client.maybe_put("temperature", request.temperature)
    |> Client.maybe_put(
      "max_tokens",
      request.max_tokens || GenerationDefaults.default_max_tokens(request.model)
    )
    |> Client.maybe_put("top_p", request.top_p || GenerationDefaults.default_top_p(request.model))
    |> Client.maybe_put("tools", build_wire_tools(request.tools))
    |> Client.maybe_put("tool_choice", normalize_tool_choice(request.tool_choice))
    |> maybe_put_thinking(request.thinking_effort)
  end

  # Thinking (reasoning effort) is normalized across providers. For
  # OpenAI-compatible servers the value goes out as `reasoning_effort`, and the
  # JSON *type* matters: measured against V4.1-Flash, `50` is accepted and
  # `"50"` is rejected with "must be an integer in 1..100". So a numeric level
  # is sent as a number and a named or free-text level as a string — the
  # distinction is carried by the value's type, which is why
  # `t:Nest.DotConfig.thinking_effort/0` is `integer() | String.t()` rather than
  # an atom.
  #
  # `"off"` and `"none"` disable thinking via `chat_template_kwargs.enable_thinking`
  # (the mechanism reasoning models on vLLM/Olla/etc. expect) rather than
  # `reasoning_effort`, which has no "off" value everywhere.
  defp maybe_put_thinking(payload, nil), do: payload

  defp maybe_put_thinking(payload, level) when level in ["off", "none"] do
    Map.put(payload, "chat_template_kwargs", %{"enable_thinking" => false})
  end

  # Every value goes out untouched — a named level, a level a provider invented,
  # or a number. Rewriting one would mean the agent asked for something and the
  # provider was told something else, with nothing said about the difference;
  # the model's own error is the authority on what it accepts, and it is visible.
  #
  # `"xhigh"` used to be rewritten to `"high"` on the theory that
  # OpenAI-compatible servers would reject it. That was a guess, and it made the
  # level unusable everywhere rather than only where it is unsupported: a server
  # that understands it never received it. It is offered in the baseline list,
  # so it is sent as itself.
  defp maybe_put_thinking(payload, level) do
    Map.put(payload, "reasoning_effort", level)
  end

  defp build_payload(request, opts) do
    format_request_payload(request, opts)
  end

  # System messages (the initial at position 0 and any late
  # reminders at later positions) stay in `request.messages`; the
  # `message_to_wire/1` clause for `{:system, _}` maps them to
  # `{"role": "system", ...}` at their position in the array.
  defp build_wire_messages(messages) do
    Enum.flat_map(messages, &message_to_wire/1)
  end

  defp message_to_wire({:system, %System{parts: parts}}) do
    [%{"role" => "system", "content" => wire_content(Client.text_from_parts(parts))}]
  end

  # A user message carrying media needs the content-array form; without media
  # the plain string form is kept, so every existing request stays
  # byte-identical.
  defp message_to_wire({:user, %User{parts: parts}}) do
    parts = parts || []

    case Enum.filter(parts, &Part.media?/1) do
      [] ->
        [%{"role" => "user", "content" => wire_content(Client.text_from_parts(parts))}]

      media ->
        # Text blocks for the message's text, then the media. An empty text
        # block is omitted rather than emitted: the array form does not need
        # the `" "` placeholder the string form uses, and an empty text part
        # is not valid.
        text = Client.text_from_parts(parts)

        text_blocks =
          if text == "" do
            []
          else
            [%{"type" => "text", "text" => text}]
          end

        [%{"role" => "user", "content" => text_blocks ++ Enum.map(media, &media_part_to_wire/1)}]
    end
  end

  defp message_to_wire({:assistant, %Assistant{parts: parts}}) do
    base = %{"role" => "assistant", "content" => wire_content(Client.text_from_parts(parts))}

    case Client.tool_calls_from_parts(parts) do
      [] -> [base]
      calls -> [Map.put(base, "tool_calls", Enum.map(calls, &tool_call_to_wire/1))]
    end
  end

  # OpenAI's `role: "tool"` message accepts TEXT content parts only — the
  # OpenAPI spec says so outright for `ChatCompletionRequestToolMessage`
  # ("For tool messages, only type `text` is supported") — so a media part
  # answering a tool call cannot ride beside its result. It is hoisted into a
  # trailing user message instead.
  #
  # This is a wire-only translation: the stored message keeps the media as a
  # sibling of its `tool_result`.
  #
  # ASSUMPTION, not a verified fact: that the API accepts
  # `assistant(tool_calls) -> tool(results) -> user(images)` as a sequence is
  # read off the spec's per-message content union, and no test here can settle
  # it — that needs a live call. If a real request is ever rejected for its
  # message order, this is the first place to look.
  #
  # The comprehension filters to `ToolResult` parts, which is deliberate: a
  # media part is a sibling and must not become a tool message of its own. It
  # does mean any *other* stray part kind is dropped here where the old
  # `Enum.map` would have raised — `Media` is the only kind expected to land in
  # this list, so that trade is the one the media sibling requires.
  defp message_to_wire({:tool, %Tool{parts: parts}}) do
    parts = parts || []

    results =
      for %Part.ToolResult{tool_call_id: id, content: content} <- parts do
        %{"role" => "tool", "tool_call_id" => id, "content" => wire_content(content)}
      end

    results ++ media_user_message(Enum.filter(parts, &Part.media?/1))
  end

  defp media_user_message([]), do: []

  # Every media part rides in ONE trailing user message, ungrouped. That is
  # deliberate rather than an oversight: an `image_url` part carries no
  # `tool_call_id`, so this wire has no way to express which result each image
  # answers — unlike Anthropic, where the image sits inside its own
  # `tool_result` block and the association is structural. The pairing survives
  # in the stored part, and in the result-then-media order `BatchSizer` emits.
  defp media_user_message(media) do
    [%{"role" => "user", "content" => Enum.map(media, &media_part_to_wire/1)}]
  end

  # The image content part, per the spec's
  # `ChatCompletionRequestMessageContentPartImage`. `detail` is omitted, which
  # the API reads as `"auto"`.
  defp media_part_to_wire(%Part.Media{modality: :image, media_type: media_type, data: data})
       when is_binary(media_type) and is_binary(data) do
    %{"type" => "image_url", "image_url" => %{"url" => "data:#{media_type};base64,#{data}"}}
  end

  # A restored part this build cannot send: an unknown modality, or one with no
  # usable type or payload. It is still shown in the panel, so it cannot simply
  # vanish from the request either — the model is told in text that something it
  # cannot receive is part of the history.
  defp media_part_to_wire(%Part.Media{} = media) do
    %{"type" => "text", "text" => Client.media_omitted_note(media)}
  end

  # The provider requires every message to carry a non-empty
  # `content` field ("all messages must have non-empty content").
  # A single space is the neutral placeholder: it satisfies the
  # invariant without injecting semantic text the model might treat
  # as real output (e.g. an empty assistant finalized after a stop).
  defp wire_content(nil), do: " "
  defp wire_content(""), do: " "
  defp wire_content(content), do: content

  defp tool_call_to_wire(%Part.ToolUse{id: id, name: name, arguments: args}) do
    %{
      "id" => id,
      "type" => "function",
      "function" => %{
        "name" => name,
        "arguments" => encode_arguments(args)
      }
    }
  end

  defp encode_arguments(nil), do: "{}"
  defp encode_arguments(args) when is_map(args), do: Jason.encode!(args)
  defp encode_arguments(args) when is_binary(args), do: args

  defp build_wire_tools(nil), do: nil
  defp build_wire_tools([]), do: nil

  defp build_wire_tools(tools) do
    Enum.map(tools, fn t ->
      %{
        "type" => "function",
        "function" => %{
          "name" => t.name,
          "description" => t.description,
          "parameters" => t.parameters_schema || %{"type" => "object", "properties" => %{}}
        }
      }
    end)
  end

  defp normalize_tool_choice(nil), do: nil
  defp normalize_tool_choice(:auto), do: "auto"
  defp normalize_tool_choice(:none), do: "none"
  defp normalize_tool_choice(:required), do: "required"

  defp normalize_tool_choice({:tool, name}) do
    %{"type" => "function", "function" => %{"name" => name}}
  end

  # The stream is a receive loop on the parent's mailbox. The
  # `http_worker` is responsible for calling `Req.post` and
  # draining the `%Req.Response.Async{}` body (it must do both
  # in the same process — see comment on `http_worker/6`). It
  # forwards each chunk as `{:req_chunk, _}` (and `:req_done`
  # at the end) to the parent. The reducer below runs in the
  # consumer's process and pulls from that mailbox, so the
  # consumer can stop early (e.g. via `Stream.take/2` or the
  # agent's iteration loop) by simply halting this resource.
  #
  # Options: `:worker` (the socket-reading pid to kill on a stall),
  # `:first_byte_timeout` (ms of allowed silence before the first chunk) and
  # `:stream_idle_timeout` (ms of allowed silence between chunks). Both default
  # to `:infinity`, which disables the watchdog.
  @spec consume_sse_from_mailbox(keyword()) :: Enumerable.t()
  def consume_sse_from_mailbox(opts \\ []) do
    build_event_stream(opts)
  end

  # The resource state tracks, across chunks: whether a `{:done, _}`
  # event has been emitted (the `[DONE]` frame can arrive in a chunk that
  # `handle_req_chunk_openai/2` already processed), whether a
  # `finish_reason` was seen (some providers close without `[DONE]`), and
  # whether an error was already emitted (so we never synthesize a clean
  # `:done` on top of a failure). `worker` lets the idle-timeout branch kill
  # the socket read when the upstream goes silent; `had_chunk` decides which
  # of the two silence bounds that branch is measuring (see
  # `Nest.LLM.HttpWorker.watchdog_ms/1`).
  defp build_event_stream(opts) do
    state = %{
      parser: Parser.new(),
      halted: false,
      had_done: false,
      finish_seen: false,
      error_seen: false,
      had_chunk: false,
      worker: Keyword.get(opts, :worker),
      first_byte_timeout: Keyword.get(opts, :first_byte_timeout, :infinity),
      stream_idle_timeout: Keyword.get(opts, :stream_idle_timeout, :infinity)
    }

    Stream.resource(
      fn -> state end,
      fn
        %{halted: true} ->
          {:halt, nil}

        state ->
          receive_chunk_or_done_openai(state)
      end,
      fn _ -> :ok end
    )
  end

  defp receive_chunk_or_done_openai(state) do
    receive do
      {:req_chunk, chunk} ->
        handle_req_chunk_openai(state, chunk)

      :req_done ->
        handle_req_done_openai(state)

      # The agent may interrupt the chat task mid-stream (user
      # clicked Stop). Halt the stream so `Enum.reduce` exits
      # and the chat task can finalize the partial accumulator.
      {:stop_chat, from} ->
        handle_stop_chat_openai(state, from)
    after
      HttpWorker.watchdog_ms(state) -> idle_timeout_openai(state)
    end
  end

  # The upstream went silent past whichever bound applies: the first-byte
  # bound if no chunk has arrived yet (a prefill that ran too long), the
  # stream idle bound once streaming. Abandon the socket (kill the worker)
  # and surface a concrete error so the agent can finalize.
  defp idle_timeout_openai(state) do
    HttpWorker.kill_worker(state.worker)
    event = {:error, HttpWorker.timeout_event(state)}
    {[event], %{state | halted: true, error_seen: true}}
  end

  defp handle_req_chunk_openai(state, chunk) do
    {frames, parser} = Parser.feed(state.parser, chunk)
    events = Enum.flat_map(frames, &frame_to_canonical_event/1)

    state = %{
      state
      | parser: parser,
        had_chunk: true,
        had_done: state.had_done or Enum.any?(events, &match?({:done, _}, &1)),
        finish_seen: state.finish_seen or Enum.any?(events, &match?({:finish_reason, _}, &1)),
        error_seen: state.error_seen or Enum.any?(events, &match?({:error, _}, &1))
    }

    {events, state}
  end

  # The body ended. If the upstream never sent `data: [DONE]` but did
  # report a `finish_reason`, synthesize the `:done` so the turn finalizes
  # normally instead of looking like a user stop. If there is no
  # terminator at all, the connection was dropped mid-response: surface
  # `{:stream_incomplete, :no_terminator}` (the partial accumulator is
  # kept downstream) rather than accepting a truncated reply as complete.
  #
  # We must check `had_done`/`finish_seen` from earlier chunks AND the
  # events from this final flush — a `[DONE]` frame could have been
  # delivered in the last chunk and already emitted its `{:done, _}`.
  # A prior `{:error, _}` suppresses the synthesized `:done` entirely.
  #
  # The carried `%RunResponse{}` is empty so that `normalize_response/2`'s
  # second clause (`%RunResponse{} = response, acc`) merges in text,
  # thinking, tool_calls, thinking_signature, and usage from the
  # accumulator. `stop_reason` is whatever was captured by any
  # `{:finish_reason, _}` event that arrived before the connection closed.
  defp handle_req_done_openai(state) do
    {frames, _} = Parser.flush(state.parser)
    events = Enum.flat_map(frames, &frame_to_canonical_event/1)

    done_here? = Enum.any?(events, &match?({:done, _}, &1))

    state = %{
      state
      | halted: true,
        error_seen: state.error_seen or Enum.any?(events, &match?({:error, _}, &1)),
        finish_seen: state.finish_seen or Enum.any?(events, &match?({:finish_reason, _}, &1))
    }

    events =
      cond do
        state.error_seen -> events
        state.had_done or done_here? -> events
        state.finish_seen -> events ++ [{:done, %{response: %RunResponse{}}}]
        true -> events ++ [{:error, {:stream_incomplete, :no_terminator}}]
      end

    {events, state}
  end

  defp handle_stop_chat_openai(state, from) do
    send(from, :stopped)
    HttpWorker.kill_worker(state.worker)
    {:halt, %{state | halted: true}}
  end

  defp frame_to_canonical_event({:event, _name, "[DONE]"}) do
    [{:done, %{response: %RunResponse{stop_reason: "stop"}}}]
  end

  defp frame_to_canonical_event({:event, _name, data}) do
    case Jason.decode(data) do
      {:ok, %{"choices" => choices} = chunk} when is_list(choices) ->
        events_from_choices(choices) ++ events_from_metadata(chunk)

      {:ok, error_map} when is_map_key(error_map, "error") ->
        error_event_from_map(error_map)

      {:ok, _other} ->
        []

      {:error, %Jason.DecodeError{} = err} ->
        [{:error, {:invalid_json, err, data}}]
    end
  end

  defp frame_to_canonical_event(_other), do: []

  defp error_event_from_map(%{"error" => error_type, "status" => status, "body" => body})
       when is_integer(status) do
    [{:error, {error_type, status, body}}]
  end

  # Transport-level failures emit an error chunk with `status: nil`
  # and the inspected `Req` reason in `body` (e.g.
  # `%Finch.TransportError{reason: :econnrefused}`). The previous
  # implementation dropped the body here, leaving the
  # `Runner.format_error/1` output stuck at the bare literal
  # `"request_failed"` with no hint of the actual cause. Match the
  # shape alongside the integer-status clause so the canonical
  # error event carries the reason all the way to the UI.
  defp error_event_from_map(%{"error" => error_type, "status" => nil, "body" => body}) do
    [{:error, {error_type, :transport, body}}]
  end

  defp error_event_from_map(%{"error" => error}) do
    [{:error, error}]
  end

  defp error_event_from_map(_), do: []

  defp events_from_choices(choices) do
    Enum.flat_map(choices, &events_from_choice/1)
  end

  defp events_from_choice(%{"delta" => delta} = choice) do
    delta_events(delta) ++ finish_event(choice)
  end

  defp events_from_choice(_other), do: []

  # Walk every present delta field and emit one event per
  # non-empty value. The OpenAI protocol itself only emits one
  # field per frame, but several OpenAI-compatible providers
  # combine them (notably MiniMax-M3 emits `content` and
  # `tool_calls` in the same frame, and DeepSeek R1-style
  # reasoning models can emit `reasoning_content` alongside
  # `content`). The walk covers all 16 combinations of
  # {content, reasoning_content, refusal, tool_calls} (minus
  # the all-empty case), so no field is silently dropped.
  #
  # The order is fixed: text, thinking, refusal, tool_calls.
  # Downstream consumers don't care about the cross-field
  # order (each is its own canonical event), but pinning the
  # order keeps the test assertions stable.
  @delta_field_extractors [
    {"content", :text},
    {"reasoning_content", :thinking},
    {"refusal", :refusal},
    {"tool_calls", :tool_calls}
  ]

  defp delta_events(delta) do
    Enum.flat_map(@delta_field_extractors, fn {key, kind} ->
      case Map.get(delta, key) do
        text when is_binary(text) and text != "" and kind != :tool_calls ->
          [{kind, text}]

        calls when is_list(calls) and kind == :tool_calls ->
          Enum.flat_map(calls, &tool_call_delta_events/1)

        _ ->
          []
      end
    end)
  end

  # OpenAI's first tool-call delta for a given index carries the
  # `id` and `function.name`; subsequent deltas only carry the
  # `index` and the `function.arguments` fragment. Emit
  # `tool_call_start` only on the seeding delta; emit
  # `tool_call_delta` on every delta (including the seed, with an
  # empty arguments fragment) so the consumer can track partial
  # arguments from the very first delta.
  defp tool_call_delta_events(%{
         "index" => idx,
         "id" => id,
         "function" => %{"name" => name, "arguments" => args}
       })
       when is_binary(id) and is_binary(name) and is_binary(args) do
    [
      {:tool_call_start, %{id: id, name: name, index: idx}},
      {:tool_call_delta, %{id: id, index: idx, arguments_delta: args}}
    ]
  end

  # vLLM emits the seed frame without an `arguments` field on
  # `function` — only `name` (and a top-level `id`/`index`).
  # Without this clause the seed matches no pattern above and the
  # whole tool call is silently dropped (the follow-up deltas
  # carry `id: :by_index` and have nowhere to land in the
  # accumulator's lazy `tool_index_map`).
  defp tool_call_delta_events(%{
         "index" => idx,
         "id" => id,
         "function" => %{"name" => name}
       })
       when is_binary(id) and is_binary(name) do
    [{:tool_call_start, %{id: id, name: name, index: idx}}]
  end

  defp tool_call_delta_events(%{"index" => idx, "function" => %{"arguments" => args}})
       when is_binary(args) do
    [{:tool_call_delta, %{id: :by_index, index: idx, arguments_delta: args}}]
  end

  defp tool_call_delta_events(_), do: []

  defp finish_event(%{"finish_reason" => nil}), do: []
  defp finish_event(%{"finish_reason" => reason}), do: [{:finish_reason, reason}]

  # OpenAI-compatible providers (e.g. MiniMax reasoning, DeepSeek
  # R1's interim frames) sometimes send delta frames whose choice
  # has no `finish_reason` key at all. Treat the absence the same
  # as `finish_reason: nil` — the `:finish_reason` event will
  # arrive on the dedicated final frame (the one that carries
  # `stop_reason` in `RunResponse`).
  defp finish_event(_), do: []

  defp events_from_metadata(%{"usage" => usage}) when is_map(usage) do
    [{:usage, parse_usage(usage)}]
  end

  defp events_from_metadata(_), do: []

  defp parse_usage(usage) do
    total_input = Map.get(usage, "prompt_tokens", 0)
    output = Map.get(usage, "completion_tokens", 0)
    # OpenAI's `prompt_tokens_details.cached_tokens` is a subset of
    # `prompt_tokens` served from cache. We split it out so the
    # downstream cost estimation can discount it (the way it does
    # for Anthropic's `cache_read_input_tokens`). The remaining
    # `input_tokens` is the new (non-cached) portion, matching the
    # wire-format semantics of the Anthropic client.
    cached = get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0
    input = max(total_input - cached, 0)
    # `completion_tokens_details.reasoning_tokens` is a subset of
    # `completion_tokens` charged at the same rate as regular
    # output; the cost module treats `output_tokens` as the
    # total billable output (reasoning included).
    reasoning = get_in(usage, ["completion_tokens_details", "reasoning_tokens"]) || 0

    %{
      input_tokens: input,
      output_tokens: output,
      cache_read_input_tokens: cached,
      cache_creation_input_tokens: 0,
      reasoning_tokens: reasoning,
      total_tokens: Map.get(usage, "total_tokens", input + output)
    }
  end

  # Normalizes a base URL by stripping trailing slashes and any
  # suffix that already matches the target endpoint, then appends
  # the correct endpoint path. Prevents doubled segments like
  # `/v1/v1/messages` or `/chat/completions/chat/completions`.
  @doc false
  def normalize_endpoint(base_url, endpoint) do
    base_url
    |> String.trim_trailing("/")
    |> Client.strip_api_version_if_needed(endpoint)
    |> String.trim_trailing(endpoint)
    |> then(&(&1 <> endpoint))
  end
end
