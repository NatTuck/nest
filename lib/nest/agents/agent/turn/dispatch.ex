defmodule Nest.Agents.Agent.Turn.Dispatch do
  require Logger

  @moduledoc """
  Pure request-staging math for a turn, shared by the machine's
  `step/2` transitions and the executor.

  `tool_config_for_iteration/1`, the max-token arithmetic, the request
  message list, and the compaction plan all derive purely from the
  machine's `work` / `entry`, so the decision about *what* to send never
  depends on a side effect. The executor only performs the spawn.

  There is no compaction-specific request assembly. The compaction request
  is a **committed message** — `Nest.Agents.Agent.Machine.Compaction`
  appends it through `MessageAppender` before the call — so the
  compactor's request is the ordinary `work.ctx.messages`, bridges
  included.
  """

  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.SystemPrompt
  alias Nest.LLM.GenerationDefaults
  alias Nest.Messages.Header
  alias Nest.Messages.Part
  alias Nest.Messages.User
  alias Nest.Tokens.Budget
  alias Nest.Tokens.Compactor, as: TokensCompactor
  alias Nest.Tokens.PreFlight
  alias Nest.Tokens.Reserve

  @doc """
  The `{tools, tool_choice}` pair for the next request. At/over the cap
  this is the "final" call with `tools: nil, tool_choice: :none`; the
  compactor always sends `tools: nil, tool_choice: :none`.
  """
  @spec tool_config_for_iteration(Machine.t()) :: {list() | nil, :auto | :none}
  def tool_config_for_iteration(%Machine{entry: {:compaction, _, _}}), do: {nil, :none}

  def tool_config_for_iteration(%Machine{work: work}) do
    if work.iteration > work.max_iterations,
      do: {nil, :none},
      else: {work.ctx.tools, work.ctx.tool_choice}
  end

  @doc """
  The message list for the current LLM request: the persisted active
  messages, for **every** request including the compactor's.

  There is nothing to append here. The compaction request is a committed
  message by the time this runs, and the append path already dropped any
  trailing unpaired tool call (`MessageList.pairing_bridge/2` answers it
  before the request lands).
  """
  @spec request_messages(Machine.t()) :: [term()]
  def request_messages(%Machine{work: work}), do: work.ctx.messages

  @doc """
  Build the request context the HTTP worker runs with: the base turn
  context plus the request messages, the iteration's tool config, and the
  resolved `max_tokens`.
  """
  @spec spawn_ctx(Machine.t(), [term()]) :: map()
  def spawn_ctx(%Machine{entry: {:compaction, _, _}} = machine, messages) do
    put_spawn(machine, messages, compactor_max_tokens(machine, messages))
  end

  def spawn_ctx(%Machine{} = machine, messages) do
    put_spawn(machine, messages, ordinary_max_tokens(machine))
  end

  defp put_spawn(machine, messages, max_tokens) do
    {tools, tool_choice} = tool_config_for_iteration(machine)

    machine.work.ctx
    |> Map.put(:messages, messages)
    |> Map.put(:tools, tools)
    |> Map.put(:tool_choice, tool_choice)
    |> Map.put(:max_tokens, max_tokens)
  end

  @doc "The ordinary-turn output cap: `min(model_default, 0.20L)`, at least 1."
  @spec ordinary_max_tokens(Machine.t()) :: pos_integer()
  def ordinary_max_tokens(%Machine{work: work}) do
    ordinary_max_tokens(work.ctx.client_config.model, work.ctx.context_limit)
  end

  @doc """
  The ordinary-turn output cap for a model and a context limit:
  `min(model_default, 0.20 * limit)`, at least 1.

  Public because the request-log rebuild (`Nest.Agents.Agent.Restore`) has to
  show the cap the request *would* have used, and the pair it comes from —
  `machine.work.ctx` — is reset at the end of every turn. One formula, so the
  rebuilt log and the live request cannot disagree.

  A `nil` limit (a fixture, or an agent whose limit never resolved) leaves
  nothing to take 20% of, so the model default stands alone.
  """
  @spec ordinary_max_tokens(String.t() | nil, integer() | nil) :: pos_integer()
  def ordinary_max_tokens(model, context_limit) when is_integer(context_limit) do
    max(1, min(sane_default(model), round(0.20 * context_limit)))
  end

  def ordinary_max_tokens(model, _no_limit), do: sane_default(model)

  @doc "The compactor output cap: `min(L - size(input), model_default)`, at least 1."
  @spec compactor_max_tokens(Machine.t(), [term()]) :: pos_integer()
  def compactor_max_tokens(%Machine{work: work}, input) do
    max(
      1,
      min(
        work.ctx.context_limit - Budget.size(input),
        sane_default(work.ctx.client_config.model)
      )
    )
  end

  @doc """
  The user-turn preflight decision for a projected message list.

  A machine with **no** known limit (a hand-built fixture, or a config that sets
  none) has nothing to measure against, so everything fits — the same reading
  `Response.reply_fits?/2` and the reply gate's fit guard use.

  A limit that is present but **not positive** is a misconfiguration, not
  "unlimited": `context_limit` is resolved from the dot config's
  `context-limit` (`Nest.DotConfig`) or a provider's `default_context_limit`
  (`Nest.Models`), and neither should ever be 0. Treating it as unlimited would
  hide the misconfiguration until the provider rejected the request, so the turn
  takes the visible overflow path instead: the agent blocks on
  `:context_overflow` and the operator gets the banner.
  """
  @spec preflight_decision([term()], integer() | nil) ::
          :fits | :needs_compaction | :cannot_compact
  def preflight_decision(_messages, nil), do: :fits

  def preflight_decision(_messages, limit) when is_integer(limit) and limit <= 0 do
    Logger.warning(
      "[preflight] context limit #{limit} is not usable (a misconfigured " <>
        "`context-limit` or provider default); blocking the turn on :context_overflow"
    )

    :cannot_compact
  end

  def preflight_decision(messages, limit) do
    PreFlight.check_messages(messages, limit, Reserve.compaction_reserve(limit))
  end

  @doc """
  Build the persisted user message for `content` in `mode` — the one builder.

  The mode is encoded both on `metadata.mode` (the UI badge, and the guard the
  client's stripper checks the header against) and as the header's `mode:`
  clause (`Nest.Messages.Header`), so it round-trips through the store and the
  wire.

  Options:

    * `:sender` — who the row is from (`Nest.Messages.Header.sender/3`'s value).
      **Omitted means no header**, which is the drained-batch case: a batch is
      one row holding several bodies, each of which carries its own header.
    * `:reply_required?` — the note obliges an answer (`kind: :query`).
    * `:parts` — the row's `%Part.Text{}` structs, in order, for a caller that
      has already split the body into segments (issue #139: a drained batch's
      row is one part per rendered body plus one per backgrounded command's
      output). **Such a caller has already applied each body's header** — that
      is what makes the parts final — so `:sender`/`:reply_required?` do not
      apply to it. `content` is still the joined text: it is what the row's
      `text` is when no parts are given, and what the drain's offload pointer
      is.
    * `:metadata` — merged over the mode. The drain's `fulfilled_ids` ride there
      (`Inbox.build_drained_message/3`), which is how a restored transcript
      tells a backgrounded promise that was kept from one that was lost.
  """
  @spec build_user_message(String.t(), String.t(), keyword()) :: {:user, User.t()}
  def build_user_message(content, mode, opts \\ []) do
    {:user,
     %User{
       index: nil,
       timestamp: DateTime.utc_now(),
       parts: row_parts(content, mode, opts),
       metadata: Map.merge(%{"mode" => mode}, Keyword.get(opts, :metadata, %{})),
       api_logs: []
     }}
  end

  # A caller that split the body supplies its own parts (`:parts`, already
  # headered); otherwise the row is the whole content behind one text part,
  # headered when the caller named a sender.
  defp row_parts(content, mode, opts) do
    Keyword.get_lazy(opts, :parts, fn -> [%Part.Text{text: headered(content, mode, opts)}] end)
  end

  # A header when the caller names a sender; the content alone when it does not
  # (a batch, whose bodies carry their own).
  defp headered(content, mode, opts) do
    case Keyword.get(opts, :sender) do
      nil -> content
      sender -> Header.put(content, sender, mode, Keyword.get(opts, :reply_required?, false))
    end
  end

  @doc """
  Pure compaction plan: `{:ok, request_message}` when the compactor can
  run, or `{:error, :system_oversized | :reserve_exhausted}`.

  `request_message` is the compaction request the caller **appends
  through `MessageAppender`** before dispatching the compactor. It is a
  committed message, not a request-only addition, so the compactor's
  request is the ordinary message list — there is no alternation bridge to
  build here. The appender's own `MessageList.pairing_bridge/2` inserts one
  if the tail needs it, and persists it, so nothing is sent that is not in
  the transcript.

  The budget is computed against the messages as they are **before** the
  append, deliberately: `compute_summary_budget/4` accounts for the
  request's own size explicitly, so appending it first would double-count
  it.
  """
  @spec compaction_plan(Machine.t()) ::
          {:ok, term()} | {:error, :system_oversized | :reserve_exhausted}
  def compaction_plan(%Machine{work: work}) do
    messages = work.ctx.messages || []
    system_prompt = system_prompt(work.ctx, messages)

    cond do
      is_nil(system_prompt) ->
        {:error, :reserve_exhausted}

      not SystemPrompt.within_size_budget?(
        system_prompt,
        work.ctx.context_limit
      ) ->
        {:error, :system_oversized}

      true ->
        case TokensCompactor.compute_summary_budget(
               work.ctx.context_limit,
               system_prompt,
               messages,
               work.focus
             ) do
          {:ok, _n, request_message} -> {:ok, request_message}
          {:error, :reserve_exhausted} -> {:error, :reserve_exhausted}
        end
    end
  end

  # Render the system prompt from the cached vocation (production), or
  # from the system message at position 0 (test fixtures without a
  # vocation).
  #
  # This render is **size-only**: it feeds `within_size_budget?/2` and the
  # summary budget, and the request is then dispatched over the ordinary message
  # list, whose `messages[0]` is the real system prompt (`Nest.Agents.Agent.
  # Compaction.Overflow`'s doc says so). So a wrong or `nil` model name here
  # costs a few bytes of accuracy in the overflow decision and never a cache
  # miss — which is why a mutation at this call site fails no test, while the
  # commit's own re-render (`Turn.Executor.refresh_vocation_and_tools/1`) is
  # pinned by `test/nest/agents/agent/system_prompt_cache_test.exs`.
  defp system_prompt(ctx, messages) do
    if ctx[:vocation] do
      {system_prompt, _tools, _vocation} =
        SystemPrompt.compose_vocation_config(
          ctx.vocation,
          ctx.mounts,
          {ctx.context_limit, ctx.context_limit_source},
          ctx.agent_name,
          %SystemPrompt.Identity{
            depth: ctx.depth,
            provider: ctx.client_config.provider,
            model: ctx.client_config.model,
            max_tool_calls: ctx[:max_tool_calls]
          }
        )

      system_prompt
    else
      case Enum.find(messages, &match?({:system, _}, &1)) do
        nil ->
          nil

        {:system, %Nest.Messages.System{parts: parts}} ->
          Enum.map_join(parts, "", &text_or_empty/1)
      end
    end
  end

  defp text_or_empty(%Part.Text{text: text}), do: text || ""
  defp text_or_empty(_), do: ""

  defp sane_default(model), do: GenerationDefaults.default_max_tokens(model) || 32_000
end
