defmodule Nest.Models.ThinkingEffort do
  @moduledoc """
  The reasoning-effort levels a model accepts, as the union of three sources.

  Reasoning-effort support is **additive, never narrowing**. A model is offered
  every level in the baseline list, plus whatever its provider metadata
  advertises, and free text is always permitted on top:

    * **baseline** — `Nest.DotConfig.thinking_levels/0`. The operator's rule is
      that the configured models support these; they are offered for every
      model so the picker is never empty.
    * **advertised** — levels read from the provider's `/models` body
      (`Nest.LLM.Discover.extract_thinking_levels_from_model/1`) or from a probe
      (`Nest.LLM.ThinkingProbe`). These are *additions*: a model that publishes
      `["low", "high", "max"]` gets those on top of the baseline, so a level the
      metadata forgot to mention is still selectable.
    * **free text** — the UI always offers a text field, and
      `Nest.DotConfig.parse_thinking_effort/1` passes any non-empty string
      through, so a provider that invents `"adaptive"` is reachable without a
      code change.

  A level a model actually rejects is *not* filtered out here. The rejection is
  the model's own error response, which the UI shows; silently hiding a level
  would make a capability look absent when it is merely unverified. That is the
  same reasoning as `Nest.Models.MultiModal`'s three-valued vocabulary, applied
  to a set that can only grow.

  ## Numbers

  A numeric level is an integer, not a string, and goes on the wire as a JSON
  number — measured against V4.1-Flash, which accepts `50` and rejects `"50"`.
  `Nest.DotConfig.thinking_effort/0` is therefore `integer() | String.t()`.
  The level lists here are strings, because that is what metadata publishes;
  numeric levels are entered as free text and parsed by
  `Nest.DotConfig.parse_thinking_effort/1`.
  """

  alias Nest.DotConfig

  @doc """
  The levels to offer for a merged catalog entry: the baseline list plus
  whatever was discovered for this `{provider, name}` pair.

  The pair is the key because a model's identity is `{provider, name}` — two
  providers may serve the same name and disagree about what it accepts, so a
  level advertised for one is not evidence about the other.

  The result is deduplicated and keeps the baseline's order first, so the
  picker is stable across scans (an order that shuffles between refreshes is a
  bug, not a detail).
  """
  @spec effective(map(), map()) :: [String.t()]
  def effective(model, auto) do
    advertised =
      case Map.get(auto, {model.provider_name, model.name}) do
        %{thinking_levels: levels} when is_list(levels) -> levels
        _unknown -> []
      end

    (DotConfig.thinking_levels() ++ advertised)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @doc """
  The levels a provider's `/models` body advertised for one model, or `[]`.

  A thin read over the discovered entry so callers that already hold the scan's
  accumulator do not have to know its shape.
  """
  @spec advertised(map() | nil) :: [String.t()]
  def advertised(nil), do: []

  def advertised(%{thinking_levels: levels}) when is_list(levels), do: levels

  def advertised(_entry), do: []
end
