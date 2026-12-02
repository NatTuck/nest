defmodule Nest.DotConfig.ModelIndex do
  @moduledoc """
  The flat `config.models` map: how it is derived from the merged provider list,
  and how a model is looked up in it.

  It is keyed by `{provider_name, model_name}`, because a model name alone is not
  an identity. Two providers may serve the same name with different limits,
  capabilities and endpoints, and keying by name alone let one provider's entry
  silently stand in for the other's — which is how an agent pinned to one
  endpoint ended up running on another.

  It lives here rather than in `Nest.DotConfig` because that module is at its
  file-length cap (issue #80), and because the key shape and the lookups that
  depend on it belong in one place.
  """

  alias Nest.DotConfig.Model

  @typedoc "A model's identity: the provider that serves it and its name there."
  @type key :: {String.t(), String.t()}

  @doc """
  The flat models map, derived from the merged provider list so a provider that
  appears or disappears takes its models with it.
  """
  @spec derive(map()) :: %{key() => Model.t()}
  def derive(providers) do
    providers
    |> Map.values()
    |> Enum.flat_map(fn provider ->
      (provider.models || []) |> Enum.map(&%{&1 | provider_name: provider.name})
    end)
    |> Map.new(fn model -> {{model.provider_name, model.name}, model} end)
  end

  @doc """
  The provider's model, addressed by the `{provider, name}` pair that is its
  identity.

  A caller that holds only a name asks `named/2` and decides what several answers
  mean; it must not pick one silently.
  """
  @spec get(map(), String.t() | nil, String.t() | nil) :: Model.t() | nil
  def get(config, provider_name, model_name) do
    Map.get(config.models, {provider_name, model_name})
  end

  @doc """
  Every configured model named `model_name`, across providers, sorted by
  provider name.

  Returned as a list rather than a single model because the answer can be more
  than one, and choosing one silently is the defect the pair key exists to
  remove.
  """
  @spec named(map(), String.t() | nil) :: [Model.t()]
  def named(_config, nil), do: []

  def named(config, model_name) do
    config.models
    |> Enum.filter(fn {{_provider, name}, _model} -> name == model_name end)
    |> Enum.map(fn {_key, model} -> model end)
    |> Enum.sort_by(& &1.provider_name)
  end
end
