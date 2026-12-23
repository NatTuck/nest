defmodule Nest.Agents.Agent.Config do
  @moduledoc """
  Config-derived helpers for the agent. Extracted from
  `Nest.Agents.Agent` to keep the GenServer module under
  the credo line limit.

  Owns:

    * `create_client_config/1` — build a `ClientConfig` from the user's model
      attribute, including the resolved reasoning-effort level.
    * `resolve_thinking_effort/1` — the level the model map and config ask for,
      before any protocol question.
    * `check_effort_protocol/2` — whether that level can actually be sent over
      the client config's protocol. Public because the compaction summarizer
      builds its own client config and must apply the same rule.
    * `resolve_max_tool_calls/2` and `effective_max_tool_calls/1` — the
      effective tool-call cap: agent override, else space default, else the
      configured `max-tool-iterations`.
    * `configured_context_limit/2`, `configured_max_tool_iterations/0` and the
      `configured_*_thinking_effort/1` readers — the optional per-model,
      per-provider and global values from DotConfig.

  All of them are pure functions (or pure reads of DotConfig on disk). None of
  them mutate Agent state.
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
          {:ok, ClientConfig.t()}
          | {:error, :no_model_name | Exception.t() | {:invalid_effort, String.t()}}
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

  # A level the protocol cannot express must be refused rather than dropped.
  #
  # The Anthropic wire knob is a token *budget* (`budget_tokens`), not a level,
  # so it has no numeric effort and no room for a free-text one. Inventing a
  # conversion is not available either: the middle of the measured 1..100 range
  # is not established as monotonic, so "50 -> N tokens" would be a guess.
  #
  # The alternative — omitting the param — is worse than a refusal: the agent
  # would run at a different effort than the one asked for, with nothing said.
  # `AnthropicClient.thinking_levels/0` is the authority, so the refusal and the
  # mapping cannot disagree.
  #
  # Only an explicitly chosen level can reach this: every configured default is
  # a named level, and an unnamed level resolves to `"low"`.
  @doc """
  Whether `effort` can actually be sent over `client_config`'s protocol.

  Public because it is a property of the *pair* (protocol, level) rather than of
  the agent-creation path: the compaction summarizer builds its own client
  config and must apply the same rule, or a summarizer model could be configured
  with a level it silently never sends.

  Returns `:ok`, or `{:error, {:invalid_effort, message}}`.
  """
  @spec check_effort_protocol(ClientConfig.t(), Nest.DotConfig.thinking_effort() | nil) ::
          :ok | {:error, {:invalid_effort, String.t()}}
  def check_effort_protocol(%ClientConfig{client: AnthropicClient}, effort)
      when not is_nil(effort) do
    expressible =
      effort in ["off", "none"] or
        (is_binary(effort) and effort in AnthropicClient.thinking_levels())

    if expressible do
      :ok
    else
      {:error, {:invalid_effort, unexpressible_message(effort)}}
    end
  end

  def check_effort_protocol(_client_config, _effort), do: :ok

  defp unexpressible_message(effort) do
    levels = Enum.map_join(AnthropicClient.thinking_levels(), ", ", &inspect/1)

    ~s(Reasoning effort #{inspect(effort)} cannot be sent to an Anthropic-protocol model: ) <>
      ~s(that protocol's knob is a token budget, so it accepts #{levels}, "off" or "none". ) <>
      ~s(Choose one of those, or a model on an OpenAI-compatible provider, ) <>
      ~s(which takes named levels and numbers.)
  end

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

  This answers "what did the user and the config ask for". It deliberately does
  **not** reconcile that against what the model accepts: the rule for reasoning
  effort is additive, so a level is offered and sent, and the model's own error
  reports a level it does not take. The one exception is a level the *protocol*
  cannot express at all, which `check_effort_protocol/2` refuses — and every
  path that builds a client config for a real call applies it, including the
  compaction summarizer.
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
  Resolve the effective tool-call cap for an agent: the agent's own
  `max_tool_calls` override, else the space's `default_max_tool_calls`, else
  the configured `max-tool-iterations` (`configured_max_tool_iterations/0`).

  A value that is not a positive integer counts as "not stated", so a
  corrupt or absent value falls through the chain rather than becoming the cap.
  """
  @spec resolve_max_tool_calls(term(), term()) :: pos_integer()
  def resolve_max_tool_calls(agent_value, space_value) do
    cond do
      positive_integer?(agent_value) -> agent_value
      positive_integer?(space_value) -> space_value
      true -> configured_max_tool_iterations()
    end
  end

  defp positive_integer?(value), do: is_integer(value) and value > 0

  @doc """
  The effective tool-call cap for an agent's start attrs: the agent's
  `max_tool_calls` override, else the space's `space_default_max_tool_calls`,
  else the configured value (`resolve_max_tool_calls/2`).
  """
  @spec effective_max_tool_calls(map()) :: pos_integer()
  def effective_max_tool_calls(attrs) do
    resolve_max_tool_calls(
      Map.get(attrs, :max_tool_calls),
      Map.get(attrs, :space_default_max_tool_calls)
    )
  end

  @doc """
  Resolve the per-chat tool-call iteration cap. Reads the
  optional top-level `max-tool-iterations` value from
  DotConfig; falls back to `DotConfig.default_max_tool_iterations/0`
  (99) when unset.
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

  @doc """
  The backoff schedule for an agent-level retry of a provider call, in
  milliseconds. The list's length **is** the retry budget: the delay before
  retry *n* is the *n*th entry, and a failure with no entry left jams the agent.

  Reads `:llm_retry_delays_ms` from the app env, defaulting to 1s / 4s / 16s —
  three retries. An empty list disables the agent-level retry entirely.

  Tests set `[0, 0, 0]` (`config/test.exs`), so a retry is a mailbox hop rather
  than 21 seconds of wall clock: that is what makes "three retries, then
  blocked" testable without a sleep or a timing-dependent assertion.

  This is the **outer** layer. `Nest.LLM.HttpWorker`'s Req policy already
  retries a request twice before any body arrives; this schedule covers what
  Req cannot — a stream that died after it started, and a request that failed
  after Req's own attempts. That is why the budget is three and not more.
  """
  @spec configured_llm_retry_delays_ms() :: [non_neg_integer()]
  def configured_llm_retry_delays_ms do
    Application.get_env(:nest, :llm_retry_delays_ms, [1_000, 4_000, 16_000])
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
