defmodule Nest.ChatModel do
  @moduledoc """
  Resolves a model name (or provider, or tag) to an
  `Nest.LLM.ClientConfig` that the agent can drive.
  """

  require Logger

  alias Nest.DotConfig
  alias Nest.EndpointCache
  alias Nest.EndpointProbe
  alias Nest.LLM.AnthropicClient
  alias Nest.LLM.ClientConfig
  alias Nest.LLM.Discover
  alias Nest.LLM.OpenAIClient
  alias Nest.Models

  defmodule ModelNotFoundError do
    defexception [:message]
  end

  defmodule ProviderNotFoundError do
    defexception [:message]
  end

  # The provider-shape atoms `Discover.extract_limit_from_model/1` reports.
  # Re-exported rather than re-listed so the union keeps one definition; see
  # `t:Nest.LLM.Discover.source/0`.
  @type source :: Discover.source()

  @doc """
  The model name a persisted or hand-built model map carries, or `nil`.

  The map is the shape the UI sends and the `agents.model` jsonb column stores —
  `%{name, provider, thinking_level}` — and it reaches the runtime in two
  spellings: atom keys from the channel and from `:sys`-built attrs, string keys
  from a row read back through Ecto's `:map` column. It is `nil` for `nil`
  (a row written before a model was required), which is why every caller gets to
  decide what an absent name means for it.
  """
  @spec model_name(map() | nil) :: String.t() | nil
  def model_name(nil), do: nil
  def model_name(model) when is_map(model), do: model[:name] || model["name"]

  @doc """
  The provider a persisted or hand-built model map carries, or `nil`.

  The other half of a model's identity: `{provider, name}` is what a model
  *is*, because two providers may serve the same name and only the pair says
  which endpoint — and which capability claim — an agent means. Same two
  spellings as `model_name/1`, and `nil` when the map names no provider.
  """
  @spec model_provider(map() | nil) :: String.t() | nil
  def model_provider(nil), do: nil
  def model_provider(model) when is_map(model), do: model[:provider] || model["provider"]

  @doc """
  The provider `new/1` resolves for a model map, or `nil`.

  This is the *one* rule for "which endpoint is this model on", and it answers
  with the provider `new/1` would choose: the provider the map names, or — when
  it names none — the single provider the catalog serves that name from. Several
  providers is `nil`, because a silent pick is exactly what the `{provider,
  name}` identity exists to remove. (It answers the *choice*; whether that
  provider is still configured, and still serves the model, is `new/1`'s
  refusal to make.)

  The prompt is composed before the client config exists (it is built in the
  caller, for the index-0 system row), so it cannot read
  `ClientConfig.provider`. Asking this instead keeps the two in agreement: both
  read the same catalog, and a model that does not resolve here does not resolve
  there either, which starts the agent in `:model_missing` with no prompt to
  disagree about.

  One residual, for a row persisted before the provider was part of the model's
  identity: such a row resolves here on every read, so a scan that later adds a
  *second* provider for its name turns this answer to `nil` while the running
  agent keeps the provider its client config was built with. The prompt then
  describes the pair the catalog cannot name. Re-picking the model clears it; a
  restart of the same row resolves the ambiguity exactly as this function does,
  so it starts in `:model_missing` rather than with a prompt that disagrees with
  its client config. Backfilling the row's provider on start is the durable fix
  and is not part of this change.
  """
  @spec resolve_provider(map() | nil) :: String.t() | nil
  def resolve_provider(model) do
    name = model_name(model)

    cond do
      is_nil(name) -> nil
      provider = model_provider(model) -> provider
      true -> sole_provider(Models.list_or_empty(), name)
    end
  end

  defp sole_provider(all_models, name) do
    case matching_models(all_models, name, nil) do
      [entry] -> entry["provider"]
      _none_or_several -> nil
    end
  end

  @doc """
  Creates a client config for the given model specification.

  Options:
    - :model - Model name. With `:provider`, that provider's model — never
      another provider's copy of the same name. Without it, the model is
      resolved only when exactly one provider serves the name; several is a
      `ModelNotFoundError` naming them, because picking one silently is how an
      agent pinned to one endpoint ends up on another.
    - :provider - Provider name (uses auto-discovery or first model)
    - :tag - Provider tag (searches providers by tag, uses first match)

  Returns `{:ok, %ClientConfig{}}` for any provider that has a
  Nest-native client (OpenAI-compatible and Anthropic). The
  `:protocol` field on the provider selects the client.

  Examples:
    new(model: "gpt-4o")
    new(provider: "pegasus")
    new(provider: "model-studio", model: "qwen3-plus")
    new(tag: "local")
  """
  def new(opts \\ []) do
    all_models = Models.list()
    config = DotConfig.load!()

    result =
      cond do
        model_name = opts[:model] ->
          find_by_model(all_models, config, model_name, opts[:provider])

        provider_name = opts[:provider] ->
          find_by_provider(config, provider_name)

        tag = opts[:tag] ->
          find_by_tag(config, tag)

        true ->
          {:error, %ArgumentError{message: "Must specify :model, :provider, or :tag"}}
      end

    case result do
      {:ok, config} -> {:ok, config}
      {:error, _} = err -> err
    end
  end

  @doc """
  Like `new/1` but raises on error. Useful for tests and eager
  initialization.
  """
  def new!(opts \\ []) do
    case new(opts) do
      {:ok, config} -> config
      {:error, %ModelNotFoundError{} = err} -> raise err
      {:error, %ProviderNotFoundError{} = err} -> raise err
      {:error, %ArgumentError{} = err} -> raise err
      {:error, reason} -> raise "ChatModel.new! failed: #{inspect(reason)}"
    end
  end

  @doc """
  Creates a client config from explicit provider and model info.
  """
  def from_provider(provider_name, model_name \\ nil) do
    config = DotConfig.load!()
    provider = DotConfig.get_provider(config, provider_name)

    unless provider do
      raise ProviderNotFoundError, "Provider not found: #{provider_name}"
    end

    actual_model =
      if model_name do
        model_name
      else
        if provider.models != [] do
          List.first(provider.models).name
        else
          nil
        end
      end

    build_client_config(provider, actual_model)
  end

  @doc """
  Build a client config from a provider struct and a model name.

  When the provider's endpoints have been probed (`Nest.EndpointCache`)
  the resolved protocol and chat base URL are used; otherwise it falls
  back to the provider's configured `protocol` and `base_url`, which is
  exactly the pre-probe behaviour.
  """
  def build_client_config(%DotConfig.Provider{} = provider, model_name) do
    structure = EndpointCache.get(provider) || EndpointProbe.naive_structure(provider)

    case structure.protocol do
      :anthropic -> build_anthropic_config(provider, model_name, structure)
      _ -> build_openai_config(provider, model_name, structure)
    end
  end

  defp build_openai_config(provider, model_name, structure) do
    api_key = resolve_api_key(provider)
    actual = ensure_model_name(provider, model_name)

    %ClientConfig{
      client: OpenAIClient,
      base_url: structure.chat_base_url,
      api_key: api_key,
      model: actual,
      provider: provider.name,
      first_byte_timeout: first_byte_timeout_ms(provider),
      stream_idle_timeout: stream_idle_timeout_ms(provider),
      probe_base_url: provider.probe_base_url
    }
    |> wrap_ok()
  end

  defp build_anthropic_config(provider, model_name, structure) do
    api_key = resolve_api_key(provider)
    actual = ensure_model_name(provider, model_name)

    %ClientConfig{
      client: AnthropicClient,
      base_url: structure.chat_base_url,
      api_key: api_key,
      model: actual,
      provider: provider.name,
      first_byte_timeout: first_byte_timeout_ms(provider),
      stream_idle_timeout: stream_idle_timeout_ms(provider),
      probe_base_url: provider.probe_base_url
    }
    |> wrap_ok()
  end

  defp ensure_model_name(provider, model_name) do
    if model_name do
      model_name
    else
      if provider.auto_models, do: discover_model(provider), else: nil
    end
  end

  defp wrap_ok(value), do: {:ok, value}

  # Private functions

  defp find_by_model(all_models, config, model_name, provider_name) do
    with :ok <- check_provider(config, provider_name) do
      case matching_models(all_models, model_name, provider_name) do
        [model] -> build_matched(config, model, model_name)
        [] -> {:error, ModelNotFoundError.exception(not_found_message(model_name, provider_name))}
        several -> {:error, ModelNotFoundError.exception(ambiguous_message(model_name, several))}
      end
    end
  end

  # A named provider that the config does not define is its own refusal: the
  # model may well exist, so answering "model not found" would send the caller
  # looking in the wrong place.
  defp check_provider(_config, nil), do: :ok

  defp check_provider(config, provider_name) do
    case DotConfig.get_provider(config, provider_name) do
      nil -> {:error, ProviderNotFoundError.exception("Provider not found: #{provider_name}")}
      _provider -> :ok
    end
  end

  # The catalog can outlive a config edit until the next scan (a deleted
  # provider's discovered models linger), so the matched entry's provider is
  # checked too rather than assumed present.
  defp build_matched(config, model, model_name) do
    case DotConfig.get_provider(config, model["provider"]) do
      nil ->
        {:error, ProviderNotFoundError.exception("Provider not found: #{model["provider"]}")}

      provider ->
        build_client_config(provider, model_name)
    end
  end

  defp not_found_message(model_name, provider_name),
    do: "Model not found: #{model_ref(model_name, provider_name)}"

  defp ambiguous_message(model_name, several) do
    "Model #{inspect(model_name)} is served by several providers " <>
      "(#{Enum.map_join(several, ", ", & &1["provider"])}); " <>
      "specify one as \"provider/#{model_name}\""
  end

  # A model's identity is `{provider, name}`. A caller that names a provider gets
  # exactly that provider's model — never another provider's copy of the same
  # name, which is how an agent pinned to one endpoint used to end up on a
  # different one. A caller that names only a name is answered only when exactly
  # one provider serves it; several is a refusal, not a silent pick.
  defp matching_models(all_models, model_name, nil),
    do: Enum.filter(all_models, &(&1["name"] == model_name))

  defp matching_models(all_models, model_name, provider_name) do
    Enum.filter(all_models, &(&1["name"] == model_name and &1["provider"] == provider_name))
  end

  defp model_ref(model_name, nil), do: model_name
  defp model_ref(model_name, provider_name), do: "#{provider_name}/#{model_name}"

  defp find_by_provider(config, provider_name) do
    provider = DotConfig.get_provider(config, provider_name)

    if provider do
      model_name =
        if provider.models != [] do
          List.first(provider.models).name
        else
          nil
        end

      build_client_config(provider, model_name)
    else
      {:error, ProviderNotFoundError.exception("Provider not found: #{provider_name}")}
    end
  end

  defp find_by_tag(config, tag) do
    providers = DotConfig.get_providers_by_tag(config, tag)

    case providers do
      [] ->
        {:error, ProviderNotFoundError.exception("No provider found with tag: #{tag}")}

      [provider | _] ->
        model_name =
          if provider.models != [] do
            List.first(provider.models).name
          else
            nil
          end

        build_client_config(provider, model_name)
    end
  end

  @doc """
  Lists all available models from a provider by querying the /models endpoint.
  """
  def list_models(%DotConfig.Provider{} = provider) do
    case fetch_models_body(provider) do
      {:ok, body} ->
        extract_all_models(body)

      :error ->
        []
    end
  end

  def list_models(provider_name) when is_binary(provider_name) do
    config = DotConfig.load!()
    provider = DotConfig.get_provider(config, provider_name)

    if provider do
      list_models(provider)
    else
      Logger.warning("Provider not found: #{provider_name}")
      []
    end
  end

  @doc """
  Like `list_models/1`, but returns one entry per model carrying
  **every** field the discovery pass could extract from the body:

      %{name: String.t(), source: source() | nil,
        limit: pos_integer() | nil, multi_modal: map() | nil}

  `source`/`limit` come from `Discover.extract_limit_from_model/1`
  and `multi_modal` from `Discover.extract_multi_modal_from_model/1`.
  Each of the three is **independently nullable**, and an entry is
  emitted for every model with a usable id — a model that reports
  image input but no context limit still gets an entry, because
  filtering this pass by "has a limit" would silently drop the
  capability.

  This is the single `/models` fetch `Nest.Models` builds both of its
  per-model caches from. Entries with no usable id are dropped; a
  failure to fetch any models returns `[]` so the caller can populate
  only the models it found — `list_models_with_metadata_result/1` is the
  same fetch with the failure kept, for a caller that must tell "no
  models" from "no answer".
  """
  @spec list_models_with_metadata(DotConfig.Provider.t()) :: [map()]
  def list_models_with_metadata(%DotConfig.Provider{} = provider) do
    case list_models_with_metadata_result(provider) do
      {:ok, entries} -> entries
      {:error, _reason} -> []
    end
  end

  @doc """
  `list_models_with_metadata/1` with the fetch's outcome kept:
  `{:ok, entries}` when the `/models` body came back, `{:error, reason}`
  when it did not.

  That distinction is the point. The `[]` above cannot say whether a
  provider answered with no models or did not answer at all, and a caller
  that maintains a catalog has to know: the first is a fact about the
  provider, the second is a gap where a fact should be. A provider that is
  down would otherwise look exactly like one with an empty list — its
  models quietly dropped from the catalog, with a log line as the only
  trace.
  """
  @spec list_models_with_metadata_result(DotConfig.Provider.t()) ::
          {:ok, [map()]} | {:error, term()}
  def list_models_with_metadata_result(%DotConfig.Provider{} = provider) do
    case fetch_models_body(provider) do
      {:ok, body} -> {:ok, model_entries_from_body(body)}
      :error -> {:error, :models_fetch_failed}
    end
  end

  @doc """
  Like `list_models_with_metadata/1`, but returns only the entries
  that carry a recognized context-limit source + value.

  Each entry has shape:

      %{name: String.t(), source: source(), limit: pos_integer()}

  Missing / unparseable entries are silently dropped; a
  failure to fetch any models returns `[]` so the caller
  can populate only the names it found.

  Retained as a public projection for callers that want only the
  limits (the `scripts/minimax-test.exs` diagnostic does). Note that
  it **fetches the `/models` body itself**: a caller that also needs
  the names or the multi-modal capability must call
  `list_models_with_metadata/1` once instead, or the provider pays a
  second request (issue #48's duplicate GET).
  """
  @spec list_models_with_limits(DotConfig.Provider.t()) :: [map()]
  def list_models_with_limits(%DotConfig.Provider{} = provider) do
    provider
    |> list_models_with_metadata()
    |> Enum.reject(&is_nil(&1.source))
    |> Enum.map(&Map.take(&1, [:name, :source, :limit]))
  end

  defp fetch_models_body(provider) do
    # The discovery URL comes from the endpoint cache when probed,
    # otherwise from config (`probe-base-url` when set, else
    # `base-url`) with `/models` appended. Providers whose chat and
    # listing endpoints live at different paths (e.g. Olla-style
    # discovery vs. an OpenAI-compatible `/olla/proxy/v1/chat/
    # completions`) benefit from the probed path.
    structure = EndpointCache.get(provider) || EndpointProbe.naive_structure(provider)
    url = discovery_url(structure)
    headers = auth_headers(provider)

    case Req.get(url, headers: headers) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      # A previously-working discovery path now 404s — the provider's
      # structure likely changed. Invalidate, re-probe, and retry once.
      {:ok, %{status: 404}} when provider.auto_probe ->
        probe_and_retry(provider, headers)

      {:ok, %{status: status}} ->
        log_list_status(provider, status)
        :error

      {:error, reason} ->
        log_list_error(provider, reason)
        :error
    end
  end

  defp probe_and_retry(provider, headers) do
    case EndpointCache.probe_and_cache(provider) do
      {:ok, structure} ->
        case Req.get(discovery_url(structure), headers: headers) do
          {:ok, %{status: 200, body: body}} ->
            {:ok, body}

          {:ok, %{status: status}} ->
            log_list_status(provider, status)
            :error

          {:error, reason} ->
            log_list_error(provider, reason)
            :error
        end

      _ ->
        log_list_status(provider, 404)
        :error
    end
  end

  # A provider's `api-key` may be a `${ENV_VAR}` or `file:...` reference
  # that cannot be resolved right now (the variable is unset, the file is
  # gone). `DotConfig.load/0` rejects that at startup, but the key can go
  # bad *after* load, and neither a chat turn nor a model scan may crash
  # over it: no credential means the request goes out with no auth header
  # and the provider's own `401` is the failure — an ordinary
  # per-provider error every caller here already handles.
  defp resolve_api_key(provider) do
    DotConfig.resolve_api_key(provider.api_key)
  rescue
    _unresolvable -> nil
  end

  # Discovery without a credential is legitimate (local servers usually
  # need none). Same shape as `Nest.LLM.Discover.build_headers/1`.
  defp auth_headers(provider) do
    case resolve_api_key(provider) do
      key when is_binary(key) and key != "" -> [{"Authorization", "Bearer #{key}"}]
      _ -> []
    end
  end

  defp discovery_url(%EndpointProbe.EndpointStructure{} = structure) do
    structure.discovery_base_url <> structure.models_path
  end

  # One entry per model, with every field the discovery pass could
  # extract — `source`, `limit` and `multi_modal` are each
  # independently nullable. Entries whose id is missing (or is not a
  # string) are dropped.
  #
  # Deliberately *not* filtered by "has a recognized limit": a model
  # that reports image input but no context limit must survive, or the
  # capability is lost. `list_models_with_limits/1` applies that filter
  # for its own callers.
  defp model_entries_from_body(body) do
    body
    |> extract_model_entries()
    |> Enum.flat_map(fn entry ->
      case Discover.model_id(entry) do
        name when is_binary(name) ->
          {source, limit} = limit_parts(entry)

          [
            %{
              name: name,
              source: source,
              limit: limit,
              multi_modal: Discover.extract_multi_modal_from_model(entry),
              thinking_levels: Discover.extract_thinking_levels_from_model(entry)
            }
          ]

        _ ->
          []
      end
    end)
  end

  # `{source, limit}` when the body names a recognized limit field,
  # `{nil, nil}` otherwise — `extract_limit_from_model/1` reports the
  # miss as a bare `nil`.
  defp limit_parts(entry) do
    case Discover.extract_limit_from_model(entry) do
      {source, limit} -> {source, limit}
      nil -> {nil, nil}
    end
  end

  defp log_list_status(provider, status) do
    Logger.warning("Provider returned status #{status} when listing models from #{provider.name}")
  end

  defp log_list_error(provider, reason) do
    Logger.warning("Failed to list models from #{provider.name}: #{inspect(reason)}")
  end

  # Walk a /models response body and return one normalized
  # entry per model. Tolerant of OpenAI-shaped (`{"data": [...]}`)
  # and Ollama-shaped (`{"models": [...]}`) bodies, plus a bare
  # list. Each entry is the raw map that `extract_limit_from_model`
  # will inspect.
  #
  # Aliases are dropped here, at the single funnel both per-model caches are
  # built from, so a `"alias": true` entry cannot reach the catalog or spend a
  # probe. See `Nest.LLM.Discover.alias?/1`.
  defp extract_model_entries(body) do
    case body do
      %{"data" => data} when is_list(data) -> data
      %{"models" => models} when is_list(models) -> models
      list when is_list(list) -> list
      _ -> []
    end
    |> Enum.reject(&Discover.alias?/1)
  end

  # Extract model names from a /models response using the same
  # shape + field tolerance as `Discover.model_id/1`. Routes
  # OpenAI `{"data": [...]}`, Ollama `{"models": [...]}`,
  # and bare-list bodies through `extract_model_entries/1`
  # (which yields raw entries) and then resolves each entry's
  # id via `id` or `name`.
  defp extract_all_models(body) do
    body
    |> extract_model_entries()
    |> Enum.map(&Discover.model_id/1)
    |> Enum.reject(&is_nil/1)
  end

  defp discover_model(provider) do
    case list_models(provider) do
      [first_model | _] -> first_model
      [] -> nil
    end
  end

  defp first_byte_timeout_ms(provider) do
    default = DotConfig.default_first_byte_timeout_seconds()
    (provider.first_byte_timeout_seconds || default) * 1000
  end

  defp stream_idle_timeout_ms(provider) do
    default = DotConfig.default_stream_idle_timeout_seconds()
    (provider.stream_idle_timeout_seconds || default) * 1000
  end
end
