defmodule Nest.Agents.Agent.Config do
  @moduledoc """
  Config-derived helpers for the agent. Extracted from
  `Nest.Agents.Agent` to keep the GenServer module under
  the credo line limit.

  Owns three concerns:

    * `create_client_config/1` — build a `ClientConfig` from
      the user's model attribute.
    * `configured_context_limit/2` — read the optional
      `context-limit` value for a `{provider, model}` pair from DotConfig.
    * `configured_max_tool_iterations/0` — read the optional
      `max-tool-iterations` value from DotConfig.

  All three are pure functions (or pure reads of DotConfig
  on disk). None of them mutate Agent state.
  """

  alias Nest.ChatModel
  alias Nest.DotConfig
  alias Nest.DotConfig.ModelIndex
  alias Nest.LLM.AnthropicClient
  alias Nest.LLM.ClientConfig

  @doc """
  Build a `ClientConfig` from the user's model attribute.
  Returns `{:error, :no_model_name}` if the attribute is
  missing the required `:name` (or `"name"`) key.

  The provider travels with the name: a model is identified by
  `{provider, name}`, and passing only the name would let the catalog's other
  provider serving the same name stand in for this one.
  """
  @spec create_client_config(map()) ::
          {:ok, ClientConfig.t()} | {:error, :no_model_name | Exception.t()}
  def create_client_config(model) do
    case ChatModel.model_name(model) do
      nil -> {:error, :no_model_name}
      model_name -> build_client_config(model_name, model)
    end
  end

  defp build_client_config(model_name, model) do
    # The *named* provider, not the resolved one: `new/1` applies the full rule
    # itself (including refusing a name several providers serve), so resolving
    # here would be the same answer computed twice.
    with {:ok, client_config} <-
           ChatModel.new(model: model_name, provider: ChatModel.model_provider(model)),
         effort = resolve_thinking_effort(model),
         :ok <- check_effort_protocol(client_config, effort) do
      {:ok, %{client_config | thinking_effort: effort}}
    end
  end

  # A numeric level has no spelling on the Anthropic protocol, whose knob is a
  # token *budget* (`budget_tokens`), not a level. Sending one would mean
  # inventing a conversion from "50" to a budget, and the measurement does not
  # support one (the middle of the 1..100 range is not established as
  # monotonic), so the level is refused at selection time instead of being
  # dropped silently — a dropped level would leave the agent thinking it had
  # asked for something it never sent.
  #
  # Only an *explicitly chosen* numeric level can reach this: every configured
  # default is a named level, and an unnamed level resolves to `"low"`.
  defp check_effort_protocol(%ClientConfig{client: AnthropicClient}, effort)
       when is_integer(effort) do
    {:error,
     ArgumentError.exception(
       "reasoning effort #{effort} is numeric, and the Anthropic protocol has no " <>
         "numeric effort (its `budget_tokens` is a token count). Choose a named " <>
         "level for this model, or a model on an OpenAI-compatible provider."
     )}
  end

  defp check_effort_protocol(_client_config, _effort), do: :ok

  @doc """
  Resolve the effective reasoning-effort level for an agent, from the
  model map and config defaults. Precedence:

    1. The explicit per-agent `thinking_level` in the model map
       (what the user picked in the UI).
    2. The per-model `thinking-effort` in config.toml.
    3. The provider's `default-thinking-effort`.
    4. The global `default-thinking-effort`.
    5. The hardcoded fallback `"low"`.

  The value is an integer or a string (see `t:Nest.DotConfig.thinking_effort/0`),
  never an atom: a numeric level must reach the provider as a JSON number, and a
  provider may accept a free-text level this system has never heard of.

  This answers "what did the user and the config ask for". It does **not**
  reconcile that against what the model actually accepts — that is
  `Nest.Models.ThinkingEffort.coerce/2`, applied by `create_client_config/1`
  so every caller (start, model change, compaction, restore) gets the same
  answer.
  """
  @spec resolve_thinking_effort(map()) :: Nest.DotConfig.thinking_effort() | nil
  def resolve_thinking_effort(model) do
    explicit = model[:thinking_level] || model["thinking_level"]

    if explicit != nil do
      Nest.DotConfig.parse_thinking_effort(explicit)
    else
      case DotConfig.load() do
        {:ok, config} ->
          provider = ChatModel.resolve_provider(model)

          model_effort(config, provider, ChatModel.model_name(model)) ||
            provider_effort(config, provider) ||
            DotConfig.default_thinking_effort(config) ||
            DotConfig.default_thinking_effort()

        _ ->
          DotConfig.default_thinking_effort()
      end
    end
  end

  defp model_effort(_config, _provider, nil), do: nil

  defp model_effort(config, provider, model_name) do
    case ModelIndex.get(config, provider, model_name) do
      nil -> nil
      model -> model.thinking_effort
    end
  end

  defp provider_effort(_config, nil), do: nil

  defp provider_effort(config, provider_name) do
    case DotConfig.get_provider(config, provider_name) do
      nil -> nil
      provider -> provider.default_thinking_effort
    end
  end

  @doc """
  Look up the per-model `thinking-effort` in DotConfig. Returns
  `nil` when absent.

  Addressed by `{provider, name}`, like every other model lookup: the same name
  on another provider is a different model with its own config.
  """
  @spec configured_thinking_effort(String.t() | nil, String.t() | nil) ::
          Nest.DotConfig.thinking_effort() | nil
  def configured_thinking_effort(nil, _model_name), do: nil

  def configured_thinking_effort(provider, model_name)
      when is_binary(provider) and is_binary(model_name) do
    case DotConfig.load() do
      {:ok, config} ->
        case ModelIndex.get(config, provider, model_name) do
          nil -> nil
          model -> model.thinking_effort
        end

      _ ->
        nil
    end
  end

  def configured_thinking_effort(_provider, _model_name), do: nil

  @doc """
  Look up the provider-wide `default-thinking-effort` in DotConfig.
  Returns `nil` when absent.
  """
  @spec configured_provider_default_thinking_effort(String.t() | nil) ::
          Nest.DotConfig.thinking_effort() | nil
  def configured_provider_default_thinking_effort(nil), do: nil

  def configured_provider_default_thinking_effort(provider_name) when is_binary(provider_name) do
    case DotConfig.load() do
      {:ok, config} ->
        case DotConfig.get_provider(config, provider_name) do
          nil -> nil
          provider -> provider.default_thinking_effort
        end

      _ ->
        nil
    end
  end

  @doc """
  Look up the top-level `default-thinking-effort` in DotConfig.
  Returns `nil` when absent.
  """
  @spec configured_global_default_thinking_effort() :: Nest.DotConfig.thinking_effort() | nil
  def configured_global_default_thinking_effort do
    case DotConfig.load() do
      {:ok, config} -> DotConfig.default_thinking_effort(config)
      _ -> nil
    end
  end

  @doc """
  Look up the user-configured `context-limit` for this model
  in DotConfig. Returns `nil` when absent so the caller can
  decide whether to fall through to the probe.

  Addressed by `{provider, name}`: the same model name on another provider may
  be configured with a different context window, and resolving it by name alone
  is how an agent ends up sized for an endpoint it is not talking to.
  """
  @spec configured_context_limit(String.t() | nil, String.t() | nil) :: non_neg_integer() | nil
  def configured_context_limit(nil, _model_name), do: nil

  def configured_context_limit(provider, model_name)
      when is_binary(provider) and is_binary(model_name) do
    case DotConfig.load() do
      {:ok, config} ->
        case ModelIndex.get(config, provider, model_name) do
          nil -> nil
          model -> model.context_limit
        end

      _ ->
        nil
    end
  end

  def configured_context_limit(_provider, _model_name), do: nil

  @doc """
  Look up the provider-wide `default-context-limit` for this
  provider in DotConfig. Returns `nil` when absent so the caller
  can decide whether to fall through to `nil`.

  Used by the agent's context-limit resolution chain as a
  fallback when neither the per-model `context-limit` nor the
  auto-discovery cache has a value.
  """
  @spec configured_provider_default_context_limit(String.t() | nil) :: non_neg_integer() | nil
  def configured_provider_default_context_limit(nil), do: nil

  def configured_provider_default_context_limit(provider_name) when is_binary(provider_name) do
    case DotConfig.load() do
      {:ok, config} ->
        case DotConfig.get_provider(config, provider_name) do
          nil -> nil
          provider -> provider.default_context_limit
        end

      _ ->
        nil
    end
  end

  @doc """
  Resolve the per-chat tool-call iteration cap. Reads the
  optional top-level `max-tool-iterations` value from
  DotConfig; falls back to `DotConfig.default_max_tool_iterations/0`
  (25) when unset.
  """
  @spec configured_max_tool_iterations() :: pos_integer()
  def configured_max_tool_iterations do
    case DotConfig.load() do
      {:ok, config} ->
        case DotConfig.max_tool_iterations(config) do
          nil -> DotConfig.default_max_tool_iterations()
          n -> n
        end

      _ ->
        DotConfig.default_max_tool_iterations()
    end
  end

  @doc """
  Resolve the per-tree delegation depth cap. Reads the
  optional top-level `max-depth` value from DotConfig;
  falls back to `DotConfig.default_max_depth/0` (3) when
  unset.

  Used by the spawn path to reject spawns at max depth, by
  the compaction path to drop `agents-spawn` for a
  max-depth agent, and by `SystemPrompt`'s identity line
  (which reports the agent's depth of this cap).
  """
  @spec configured_max_depth() :: pos_integer()
  def configured_max_depth do
    case DotConfig.load() do
      {:ok, config} ->
        case DotConfig.max_depth(config) do
          nil -> DotConfig.default_max_depth()
          n -> n
        end

      _ ->
        DotConfig.default_max_depth()
    end
  end

  @doc """
  Resolve the inline token cap for the combined async inbox message
  (`agents-send`). Reads the optional top-level
  `max-async-message-tokens` value from DotConfig; falls back to
  `DotConfig.default_max_async_message_tokens/0` (8000) when unset.

  When the combined queued messages exceed this, the inbox drain
  (`Inbox.combine_and_offload/2`) offloads the full text to the agent's
  scratch dir and tells the agent how many messages there were and where
  they were saved.
  """
  @spec configured_async_message_max_tokens() :: pos_integer()
  def configured_async_message_max_tokens do
    case DotConfig.load() do
      {:ok, config} ->
        DotConfig.max_async_message_tokens(config) ||
          DotConfig.default_max_async_message_tokens()

      _ ->
        DotConfig.default_max_async_message_tokens()
    end
  end

  @doc """
  The bounded fallback for a user-initiated Stop: how long the Agent
  waits in the `:stopping` phase before it force-finalizes the turn to
  idle. Reads `:stop_fallback_ms` from the app env, defaulting to 2000ms
  when unset (tests set 100ms). The timer always fires, so a stop can
  never leave the agent stuck in `:stopping`.
  """
  @spec configured_stop_fallback_ms() :: pos_integer()
  def configured_stop_fallback_ms do
    Application.get_env(:nest, :stop_fallback_ms, 2_000)
  end

  # Hard ceiling on how many children a single `agents-batch` call may
  # run at once. The configured `max-concurrency` (and any per-call
  # `max_concurrency` override) is clamped to this so a misconfig or a
  # hostile LLM argument can't fork unbounded children.
  @max_batch_concurrency_ceiling 16

  @doc """
  Resolve the configured default concurrency for an `agents-batch`
  call. Reads the optional top-level `max-concurrency` value from
  DotConfig; falls back to `DotConfig.default_max_concurrency/0`
  (4) when unset. The result is clamped to
  `@max_batch_concurrency_ceiling` (16) — the configured default is a
  *default*, and the ceiling is the invariant a per-call override is
  also clamped to.
  """
  @spec configured_max_batch_concurrency() :: pos_integer()
  def configured_max_batch_concurrency, do: clamp_batch_concurrency(nil)

  # Clamp a candidate concurrency to `[1, ceiling]`. `nil` (or a
  # non-positive / non-integer value) falls back to the configured
  # default, so callers can pass the raw LLM argument and get a
  # safe integer back.
  @spec clamp_batch_concurrency(non_neg_integer() | nil) :: pos_integer()
  def clamp_batch_concurrency(candidate) do
    resolved =
      if is_integer(candidate) and candidate > 0 do
        candidate
      else
        configured_default_concurrency()
      end

    min(resolved, @max_batch_concurrency_ceiling)
  end

  # The configured default concurrency: the optional top-level
  # `max-concurrency` value from DotConfig, falling back to
  # `DotConfig.default_max_concurrency/0` (4) when unset or unreadable.
  defp configured_default_concurrency do
    case DotConfig.load() do
      {:ok, config} ->
        DotConfig.max_concurrency(config) || DotConfig.default_max_concurrency()

      _ ->
        DotConfig.default_max_concurrency()
    end
  end
end
