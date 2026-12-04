defmodule Nest.DotConfig.ThinkingEffort do
  @moduledoc """
  The reasoning-effort vocabulary, and how a config value becomes a wire value.

  This lives apart from `Nest.DotConfig` for the same reason
  `Nest.DotConfig.FieldValidation` and `Nest.DotConfig.ModelIndex` do: that
  module is at its file-length cap (issue #80), and this is a self-contained
  concern with its own rules.

  ## Three kinds of value

  A model may accept a level we know by name, a level nobody has taught us, or a
  number. All three are legal, and refusing one would make that model
  unreachable:

    * `nil` — not stated; the caller's configured default applies.
    * a positive **integer** — a numeric level. It is sent to the provider as a
      JSON *number*. Measured against DeepSeek-V4.1-Flash, which takes `1..100`
      and rejects the string `"50"` with "must be an integer in 1..100".
    * a non-empty **string** — a named level from `levels/0`, or **free text**
      for a level this system has never heard of (`"adaptive"`). It is passed
      through unchanged and sent as a JSON string.

  A string that is entirely digits is a number the user typed as text, so it
  becomes an integer: `"50"` and `50` must not mean different things. Text is
  trimmed of surrounding whitespace before it is classified or stored, so a
  pasted `" low "` is the level `"low"`.

  This is deliberately **not** a closed vocabulary and does **not** validate
  against any model's supported set. Which levels a given model accepts is a
  per-model question answered by `Nest.Models.ThinkingEffort`, and a level a
  model rejects is reported by the model's own error rather than refused here —
  otherwise a capability would look absent when it is merely unverified.
  """

  # The named levels, in ascending effort order. `"off"` and `"none"` are the
  # same request spelled two ways and are both kept because both are in the
  # wild. `"xhigh"` and `"max"` are the two spellings different providers use
  # for their top level.
  @levels ["off", "none", "minimal", "low", "medium", "high", "xhigh", "max"]

  @default "low"

  # A level is stored and re-sent, so it needs *a* bound; 64 bytes is far more
  # than any level name and small enough that a pasted document cannot become
  # one. It applies to every string, not only free text — see `parse_text/1`.
  @max_free_text_bytes 64

  @typedoc """
  A reasoning-effort setting that has been *stated*: an integer for a numeric
  level, or a string for a named level or free text.

  "Not stated" is `nil`, which `parse/1` returns and which is deliberately not a
  member of this type — a stated level is a value, and `nil` is the absence of
  one. Callers that accept both spell it `t:t/0 | nil`.
  """
  @type t :: integer() | String.t()

  @doc """
  The reasoning-effort levels this system knows by name, in ascending effort
  order.

  This is the vocabulary a UI can offer without asking a model first, and the
  set `parse/1` recognizes without treating the value as free text. It is not
  the set any given model accepts — see `Nest.Models.ThinkingEffort`.
  """
  @spec levels() :: [String.t()]
  def levels, do: @levels

  @doc """
  The hardcoded fallback level, used when neither the agent's model map nor any
  config file states one.
  """
  @spec default() :: t()
  def default, do: @default

  @doc """
  Normalize a reasoning-effort config value to what goes on the wire.

  See the module doc for the three kinds of value. Raises on a value that is not
  a level at all — a blank string, a non-positive or non-integer number, or a
  non-string/non-integer — because those are config mistakes that should surface
  when the config is read rather than on the first LLM call.
  """
  @spec parse(term()) :: t() | nil
  def parse(nil), do: nil
  def parse(value) when is_integer(value) and value > 0, do: value

  def parse(value) when is_binary(value) do
    case String.trim(value) do
      "" -> invalid!(value)
      trimmed -> parse_text(trimmed)
    end
  end

  def parse(value), do: invalid!(value)

  defp parse_text(trimmed) do
    cond do
      trimmed in @levels ->
        trimmed

      # Checked before the numeric conversion: an all-digit string converts to
      # an arbitrary-precision integer, so a pasted 5000-digit "level" would
      # otherwise sail past the free-text bound and become a huge JSON number.
      byte_size(trimmed) > @max_free_text_bytes ->
        too_long!(trimmed)

      numeric?(trimmed) ->
        String.to_integer(trimmed)

      true ->
        trimmed
    end
  end

  # Only a run of digits counts: a leading `-` is not a numeric level, matching
  # `parse/1`'s refusal of a negative integer, so the two spellings agree.
  defp numeric?(trimmed), do: String.match?(trimmed, ~r/\A\d+\z/)

  defp too_long!(trimmed) do
    raise "Invalid thinking-effort: a free-text level is limited to " <>
            "#{@max_free_text_bytes} bytes, got #{byte_size(trimmed)} " <>
            "(#{inspect(String.slice(trimmed, 0, 40))}...)"
  end

  defp invalid!(value) do
    raise "Invalid thinking-effort #{inspect(value)}: must be a positive integer, " <>
            "a non-empty string, or one of " <>
            Enum.map_join(@levels, "/", &inspect/1)
  end
end
