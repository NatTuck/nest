defmodule Nest.LLM.RunnerRetryableTest do
  @moduledoc """
  The agent-level retry classification (`Runner.retryable?/1`, issue #237).

  It decides whether a provider failure is worth another attempt, and it is
  deliberately not the same question Req's own retry policy asks: Req retries a
  request that never got a body, and this answers for the failures that reach the
  agent afterwards. The function is pure and total, so the whole table is one
  test.
  """

  use ExUnit.Case, async: true

  alias Nest.LLM.Runner

  test "transient shapes are retryable, permanent ones are not" do
    transient = [
      # Transport: the request never reached the provider.
      {"closed", :transport, "econnreset"},
      {"timeout", :transport, ""},
      # The provider went silent past one of its two bounds.
      {:stream_idle_timeout, {:first_byte, 900_000}},
      {:stream_idle_timeout, {:stream_idle, 60_000}},
      # The body ended without a terminator.
      {:stream_incomplete, :no_terminator},
      # Statuses a second attempt could survive.
      {"overloaded", 408, ""},
      {"conflict", 409, ""},
      {"too_early", 425, ""},
      {"rate_limited", 429, ""},
      {"server_error", 500, "boom"},
      {"bad_gateway", 502, ""},
      {"unavailable", 503, "try later"},
      {"gateway_timeout", 504, ""},
      # A provider that reports a failure inside an otherwise-successful stream.
      %{"type" => "server_error", "message" => "boom"},
      %{"type" => "overloaded_error", "message" => "busy"},
      %{"type" => "rate_limit_error", "message" => "slow down"}
    ]

    permanent = [
      # Permanent statuses: a second attempt fails identically.
      {"bad_request", 400, "invalid params"},
      {"unauthorized", 401, ""},
      {"forbidden", 403, ""},
      {"not_found", 404, ""},
      {"unprocessable", 422, ""},
      # ...and the in-stream shapes that mean the same thing.
      %{"type" => "invalid_request_error", "message" => "no"},
      %{"type" => "authentication_error", "message" => "no"},
      # Unrecognised shapes fail closed: a Retry button the user can press beats
      # an automatic loop on a permanent error.
      %{"message" => "no type at all"},
      :some_unknown_shape,
      nil
    ]

    for shape <- transient do
      assert Runner.retryable?(shape), "expected retryable: #{inspect(shape)}"
    end

    for shape <- permanent do
      refute Runner.retryable?(shape), "expected permanent: #{inspect(shape)}"
    end
  end
end
