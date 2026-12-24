defmodule Nest.Models.Catalog do
  @moduledoc """
  Builds the merged model-list payload (`Nest.Models.list/0`'s shape)
  from a `Nest.Models` state map.

  Pure: it reads the state's `static_config`, `auto_models`,
  `context_limits`, and `scan` fields and returns the JSON-safe list of
  model maps. Extracted from `Nest.Models` to keep that module under
  the source-file line cap; the GenServer still owns the state and
  calls this to answer `list/0` and to build every PubSub payload.
  """

  alias Nest.DotConfig
  alias Nest.DotConfig.ModelIndex
  alias Nest.Models.MultiModal
  alias Nest.Models.ThinkingEffort

  @doc """
  The merged model list for `state`. Static config wins over auto-discovery
  for the same `{provider, model}` pair. The `context_limit` returned per
  entry is the *effective* value resolved across the three layers in
  priority order:

    1. Per-model static `context-limit` (already on the merged
       `DotConfig.Model` struct when present in TOML)
    2. Auto-discovery cache (per-{provider, model_id})
    3. Provider-level `default-context-limit`

  Computed at read time so a `reload_static/0` takes effect
  immediately on the next read without forcing a refresh.

  ## One entry per {provider, model}

  The merged maps are keyed by `{provider_name, name}`, so two providers
  serving the same model name are two entries, each carrying its own provider,
  context limit and capability claim. Static config still beats discovery for
  the *same* pair (a hand-written `context-limit` outranks the scan's answer),
  but it never hides another provider's copy of the name.

  The list is sorted by `{provider, name}`: map iteration order is unspecified,
  and a dropdown that reorders itself between scans is a bug, not a detail.
  """
  @spec build(map()) :: [map()]
  def build(state) do
    {auto, cache} = scan_view(state)
    providers = (state.static_config && state.static_config.providers) || %{}
    static = static_models(state)

    Map.merge(auto, static)
    |> Enum.sort_by(fn {{provider, name}, _model} -> {provider, name} end)
    |> Enum.map(fn {_key, model} ->
      %{
        "name" => model.name,
        "provider" => model.provider_name,
        "context_limit" => effective_context_limit(model, cache, providers),
        "multi_modal" => effective_multi_modal(model, auto),
        # The reasoning-effort levels to offer. Three sources, per the
        # operator's rule: the *listed* levels always work, whatever the model
        # *advertises* is added on top, and free text is always permitted — a
        # union, never a narrowing, so a level the model turns out to reject
        # surfaces as the provider's own error rather than being pre-emptively
        # hidden here. Keyed by `{provider, name}` because two providers may
        # serve the same name and disagree about what it accepts.
        "thinking_levels" => ThinkingEffort.effective(model, auto),
        # The resolved default reasoning-effort level when an agent's model map
        # states none (#252): per-model config -> provider default -> global
        # config default -> hardcoded fallback. The UI's `default` option shows
        # the actual value this resolves to, so the picker states what will be
        # sent rather than an opaque "default".
        "default_thinking_effort" =>
          default_thinking_effort(state.static_config, providers, model.provider_name, model.name)
      }
    end)
  end

  # The default reasoning-effort level for one model when the agent states none.
  # Mirrors `Nest.Agents.Agent.Config.resolve_thinking_effort/1`'s chain, minus
  # the per-agent explicit value: per-model `thinking-effort`, then the
  # provider's `default-thinking-effort`, then the global default, then the
  # hardcoded fallback. Reads the in-memory static config, never the file.
  defp default_thinking_effort(static_config, providers, provider_name, model_name) do
    model_effort(static_config, provider_name, model_name) ||
      provider_effort(providers, provider_name) ||
      global_effort(static_config) ||
      DotConfig.default_thinking_effort()
  end

  defp model_effort(nil, _provider_name, _model_name), do: nil

  defp model_effort(static_config, provider_name, model_name) do
    case ModelIndex.get(static_config, provider_name, model_name) do
      nil -> nil
      model -> model.thinking_effort
    end
  end

  defp provider_effort(providers, provider_name) do
    case Map.get(providers, provider_name) do
      %{default_thinking_effort: effort} when not is_nil(effort) -> effort
      _provider -> nil
    end
  end

  defp global_effort(%{default_thinking_effort: effort}) when not is_nil(effort), do: effort
  defp global_effort(_static_config), do: nil

  # While a scan is active, `state.auto_models`/`state.context_limits`
  # still hold the previous scan's completed values. Read from the
  # in-flight accumulator so partial results are visible; fall back
  # to the canonical fields when idle.
  defp scan_view(%{scan: %{auto_models: auto, context_limits: limits}}), do: {auto, limits}
  defp scan_view(state), do: {state.auto_models, state.context_limits}

  defp static_models(%{static_config: %{models: static}}) when is_map(static), do: static
  defp static_models(_state), do: %{}

  defp effective_context_limit(model, cache, providers) do
    cond do
      is_integer(model.context_limit) ->
        model.context_limit

      limit = get_in(cache, [model.provider_name, model.name]) ->
        case limit do
          {_source, n} when is_integer(n) -> n
          _ -> provider_default(providers, model.provider_name)
        end

      true ->
        provider_default(providers, model.provider_name)
    end
  end

  # The multi-modal input vocabulary for a merged model entry. An
  # explicit static `multi-modal` is authoritative and is never
  # overwritten by a differing discovery answer; detection is a
  # fill-in for when static config sets nothing. See
  # `Nest.Models.MultiModal.effective/2` for the {provider, name}
  # matching rule.
  defp effective_multi_modal(model, auto), do: MultiModal.effective(model, auto)

  defp provider_default(providers, provider_name) do
    case Map.get(providers, provider_name) do
      %{default_context_limit: limit} when is_integer(limit) -> limit
      _ -> nil
    end
  end
end
