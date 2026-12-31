defmodule Nest.Agents.Agent.ModelHandler do
  @moduledoc """
  `handle_call/3` clauses for per-agent runtime mutations
  (specifically `{:set_model, _}`, the recovery-flow handler).

  Extracted from `Nest.Agents.Agent.IntrospectionHandler`
  so the parent module stays under the credo 500-line cap,
  and so the model-change flow's "validate → persist →
  mutate state → announce → broadcast" sequence lives in one
  place. An edit is accepted in **every** status (issue #254):
  the state mutation applies at once, and the notice is either
  settled into the transcript (when idle) or queued like any
  other message (when busy or blocked).

  The handler is dispatched from `Nest.Agents.Agent.handle_call/3`'s
  catch-all (which forwards to `IntrospectionHandler.handle/3`)
  via `IntrospectionHandler.handle/3`'s forwarding clause.

  ## The model-change notice

  The persisted system prompt (index 0) states the model's name, whether the
  catalog says it accepts image input, and the context limit it budgets against.
  It is deliberately **not** rebuilt on a change (prefix cache), so those facts go
  stale the moment one moves. The change is therefore *announced*: a
  user/assistant pair stating the facts now in force, appended after a
  compaction preflight check (`{:model_notice, facts}`).

  It is a reconciliation rather than a delta — it names the values now in force,
  so two edits in a row cannot leave the agent holding a partial picture — and it
  is emitted only when one of them actually moved: `edit_agent` also carries the
  thinking level, which the prompt says nothing about.

  ## Idle vs busy (issue #254)

  An edit is allowed at any time. The *state* mutation (model, client config,
  context limit, tool-call cap) applies immediately in every status; what differs
  is how the notice reaches the transcript:

    * **idle** (including a `:model_missing` agent the edit repaired) — the
      existing `{:model_notice, facts}` settle appends the user/assistant pair,
      stages a compaction when the pair needs one, or blocks on overflow;
    * **busy or blocked** — the notice is queued as one `:runtime` inbox entry
      (its body, without the header — the drain adds `[From nest runtime | mode:
      M]`) and delivered by the ordinary drain at the next boundary: after the
      tool batch, at a compaction resume, or when a blocked phase unblocks. A
      second edit while a notice is still queued replaces it, so the queue holds
      the latest facts rather than two notices.

  A queued notice is a single user row, not a pair: the drain has no synthetic
  acknowledgement to add, and on a `tool`/`user` tail the existing live repair
  bridge already inserts the one row alternation needs.

  The same pair announces a change to the effective **tool-call cap** (#252):
  the prompt's budget sentence states the number, is composed once and is never
  rebuilt (prefix cache), so a per-agent `max_tool_calls` edit states the new
  budget in the notice rather than rebuilding the system message. When a single
  edit moves both the model and the cap, one pair covers both.

  ## The give-up it performs (idle path only)

  On the **idle** path the notice rests the machine (`Phase.rest/4`), and the
  resting funnel prepends the reply give-up (`Machine.GiveUp`). So changing the
  model of an **idle agent that still owes a peer an answer** tells that peer the
  runtime gave up waiting for it — which is surprising for what looks like a
  settings change, but is the same rule every resting transition follows (the
  workspace notice included): a rest ends the turn, and a turn that ends owing a
  reply cannot keep working. `MachineDebtTest` asserts it for this site like the
  others.

  A **busy or blocked** edit does not rest the machine: it queues the notice and
  leaves the turn (and any reply debt it carries) alone, so no give-up is
  performed.
  """

  require Logger

  alias Nest.Agents.Agent
  alias Nest.Agents.Agent.Broadcasts
  alias Nest.Agents.Agent.Config
  alias Nest.Agents.Agent.Inbox
  alias Nest.Agents.Agent.Init
  alias Nest.Agents.Agent.Machine
  alias Nest.Agents.Agent.NoticeDelivery
  alias Nest.Agents.Agent.SystemPrompt
  alias Nest.Agents.Agent.Turn
  alias Nest.Messages.Assistant
  alias Nest.Messages.Header
  alias Nest.Messages.Message
  alias Nest.Messages.Part
  alias Nest.Messages.User
  alias Nest.Models.MultiModal
  alias Nest.Persistence

  @typedoc """
  The facts about the agent's model that its prompt states, and that a model
  change therefore has to announce: the model's name, whether the merged catalog
  says it accepts image input, and the context limit it budgets against.

  The context limit's **source** is deliberately not one of them, although the
  prompt names it ("resolved from config"): the number is what the agent budgets
  against and what a stale line gets wrong, whereas the provenance is not
  actionable and would be one more sentence in every notice. A change that keeps
  the limit and moves only the source therefore announces nothing, and the
  parenthetical stays as it was.

  `:kind` tags the map for the one place that has to tell two staged notices
  apart (`Nest.Agents.Agent.Machine.Compaction.resume_notice/2`); a
  space-environment change carries `:workspace` there.
  """
  @type facts :: %{
          required(:kind) => :model,
          required(:model) => String.t() | nil,
          required(:verdict) => :supported | :unsupported | :unknown,
          required(:context_limit) => integer(),
          optional(:max_tool_calls) => pos_integer() | nil,
          optional(:changed) => [:model | :max_tool_calls]
        }

  @doc """
  The facts the prompt states about a model, from the client config it runs on
  and its context limit.

  The verdict is `Nest.Models.MultiModal.input_support/3`'s — the same one
  `file-read`'s media gate reads — so the notice, the prompt and the tool cannot
  disagree about the same model. It is asked for the `{provider, model}` pair:
  the same model name on another provider may declare something different, and
  the notice must describe the endpoint the agent actually uses.
  """
  @spec facts(Nest.LLM.ClientConfig.t(), integer(), pos_integer() | nil) :: facts()
  def facts(%{model: name, provider: provider}, context_limit, max_tool_calls \\ nil) do
    %{
      kind: :model,
      model: name,
      verdict: MultiModal.input_support(provider, name, :image),
      context_limit: context_limit,
      max_tool_calls: max_tool_calls
    }
  end

  @doc """
  The notice user/assistant pair appended when the agent's model changes.

  The user row is the runtime speaking — it is a notice, not the human's words —
  so it carries the runtime's header in `mode` (`Nest.Messages.Header`), the mode
  being the recipient's, exactly as every other delivered row states it. The
  assistant row is the acknowledgement, which carries no header.
  """
  @spec notice_pair(facts(), String.t()) :: [Agent.message()]
  def notice_pair(facts, mode) do
    [
      {:user,
       %User{
         index: nil,
         timestamp: DateTime.utc_now(),
         parts: [%Part.Text{text: notice_text(facts, mode)}],
         metadata: %{"mode" => mode},
         api_logs: []
       }},
      {:assistant,
       %Assistant{
         index: nil,
         timestamp: DateTime.utc_now(),
         parts: [%Part.Text{text: ack_text(facts)}],
         metadata: Message.synthetic_metadata(),
         api_logs: []
       }}
    ]
  end

  # The acknowledgement's wording: a model-only change keeps its historical
  # sentence (tests pin it), and a cap-only or combined change says what moved.
  defp ack_text(facts) do
    case changed(facts) do
      [:max_tool_calls] -> "Tool call budget updated."
      [:model, :max_tool_calls] -> "Settings updated."
      _ -> "Model change confirmed."
    end
  end

  @doc """
  The pair's user row, in one place: `notice_pair/2` builds it and the settle's
  outcome check (`Nest.Agents.Agent.NoticeDelivery`) looks for exactly this text
  in the rows a settle added.
  """
  @spec notice_text(facts(), String.t()) :: String.t()
  def notice_text(facts, mode), do: Header.put(notice_body(facts), :runtime, mode)

  @doc """
  The notice's body, without the runtime header.

  The header is applied when the message is built: by `notice_text/2` for the
  idle pair, and by the drain's `Inbox.Render.entry_parts/2` for a queued
  `:runtime` entry (issue #254). One body, so the two paths cannot state
  different facts.
  """
  @spec notice_body(facts()) :: String.t()
  def notice_body(facts) do
    facts
    |> changed()
    |> Enum.map(&section(&1, facts))
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  # Which facts a notice is about. A hand-built facts map (the machine tests,
  # `Compaction.resume_notice/2`'s fixtures) carries no `:changed` and means
  # "the model", which is what the notice was before the cap existed.
  defp changed(%{changed: changed}) when is_list(changed), do: changed
  defp changed(_facts), do: [:model]

  defp section(:model, %{model: name, verdict: verdict, context_limit: limit}) do
    {reserve, effective} = SystemPrompt.working_budget(limit)

    "Your model changed. It is now \"#{name}\". " <>
      SystemPrompt.model_verdict_sentence(verdict) <>
      " Its context limit is #{limit} tokens, of which ~#{reserve} tokens are reserved " <>
      "for compaction, giving a working token budget of ~#{effective}. " <>
      SystemPrompt.compaction_automatic_sentence()
  end

  defp section(:max_tool_calls, %{max_tool_calls: max}) when is_integer(max) do
    "Your tool-call budget changed: you have a maximum of #{max} consecutive " <>
      "tool call rounds per turn."
  end

  defp section(:max_tool_calls, _facts), do: nil

  @doc """
  Change the agent's resolved LLM client (`client_config`)
  and persisted `model` map.

  Accepted in every status (issue #254). The in-flight turn keeps
  the context it captured — a running request and its tool
  closures are not rebuilt — and the next `Turn.prepare/1` picks
  up the new model, limit and cap. The notice goes into the
  transcript when idle, or queues as a `:runtime` entry when busy
  or blocked.

  Resolves a fresh `ClientConfig` via
  `Config.create_client_config/1`, persists the new `model`
  to the DB, and re-runs `Init.initial_context_limit/1` so
  the metrics reflect the new model's context window.

  `:model_missing` → `:idle` transition drives the ChatPage
  repair banner off; status broadcasts on `agent:<name>` so any
  subscribed channel receives the new `model` field.
  """
  @spec handle(map(), GenServer.from(), Agent.t()) :: GenServer.reply()
  def handle({:set_model, new_model}, from, state) when is_map(new_model) do
    handle({:edit_agent, new_model, []}, from, state)
  end

  # The agent edit: model (and thinking level). It is the same operation as
  # `{:set_model, _}` now that the working directory is a *space* property and
  # has no per-agent edit — the two channel events stay because they are two
  # client gestures, but they land here.
  def handle({:edit_agent, new_model}, from, state) when is_map(new_model) do
    handle({:edit_agent, new_model, []}, from, state)
  end

  def handle({:edit_agent, new_model, opts}, _from, state)
      when is_map(new_model) and is_list(opts) do
    if valid_max_tool_calls_opt?(opts) do
      perform_set_model(state, new_model, opts)
    else
      {:reply, {:error, {:invalid_max_tool_calls, Keyword.get(opts, :max_tool_calls)}}, state}
    end
  end

  # The per-agent override option: absent means "leave the row's value alone",
  # and a present value must be nil (clear the override) or a positive integer.
  defp valid_max_tool_calls_opt?(opts) do
    case Keyword.fetch(opts, :max_tool_calls) do
      :error -> true
      {:ok, nil} -> true
      {:ok, value} -> is_integer(value) and value > 0
    end
  end

  # Top-level "validate → persist → mutate → broadcast"
  # sequence. Returns the GenServer's reply tuple so the call to
  # `perform_set_model/3` reads as a straight-line pipeline.
  defp perform_set_model(state, new_model, opts) do
    old_status = Machine.status_for(state.live.machine)
    # The facts the prompt states *now*, read before the change: the notice is
    # only owed when one of them moves.
    old_facts = state_facts(state)

    case client_config_result(new_model) do
      {:ok, client_config} ->
        persist_and_announce(state, new_model, client_config, opts, old_status, old_facts)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp persist_and_announce(state, new_model, client_config, opts, old_status, old_facts) do
    # One UPDATE for the model and the override (when the edit names it), so a
    # failing write cannot persist one field and not the other.
    case Persistence.update_agent_model(state.space_id, state.name, new_model, opts) do
      {:error, reason} ->
        {:reply, {:error, reason}, state}

      :ok ->
        new_state = apply_edit(state, new_model, client_config, opts)

        state =
          new_state
          |> unblock_and_announce(old_status, old_facts.context_limit)
          |> announce_model_change(old_facts, new_facts(new_state, old_facts))

        {:reply, :ok, state}
    end
  end

  defp state_facts(state) do
    facts(state.client_config, state.llm_metrics.context_limit, state.live.max_tool_calls)
  end

  # A level the protocol cannot express is its own refusal, not a bad model:
  # telling the operator to pick another *model* would send them looking in the
  # wrong place. It travels with its message so the browser can say what
  # actually went wrong.
  defp client_config_result(new_model) do
    case Config.create_client_config(new_model) do
      {:ok, client_config} ->
        {:ok, client_config}

      {:error, {:invalid_effort, _message} = reason} ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:invalid_model, reason}}
    end
  end

  # The facts the notice will reconcile: the new client config, limit and
  # effective cap, with `:changed` listing what actually moved since `old_facts`.
  defp new_facts(new_state, old_facts) do
    new_facts =
      facts(
        new_state.client_config,
        new_state.llm_metrics.context_limit,
        new_state.live.max_tool_calls
      )

    moved =
      [
        if(model_facts_moved?(old_facts, new_facts), do: :model),
        if(old_facts.max_tool_calls != new_facts.max_tool_calls, do: :max_tool_calls)
      ]
      |> Enum.reject(&is_nil/1)

    Map.put(new_facts, :changed, moved)
  end

  # The prompt's model section states the model name, the image-input verdict and
  # the context limit; a move in any of the three is what the notice reconciles.
  defp model_facts_moved?(old, new) do
    {old.model, old.verdict, old.context_limit} !=
      {new.model, new.verdict, new.context_limit}
  end

  # Apply the `:unblocked` transition through the settle loop so the
  # machine's `:drain_inbox` action runs (the `:model_missing` recovery),
  # then announce the status. `Turn.settle/2` broadcasts when the status
  # changes; when the agent was already idle the status is unchanged, so
  # we broadcast explicitly to push the new model to subscribers.
  #
  # An edit unblocks exactly two blocked phases (issue #254):
  #
  #   * `:model_missing` — the recovery the edit exists for;
  #   * `:context_overflow` — *only* when the new effective context limit is
  #     larger than the old one. The banner's only remedy is "switch to a model
  #     with a larger context window", so that edit must re-attempt the queued
  #     batch (the `{:unblocked}` rest emits `{:drain_inbox}`) under the new
  #     window. A same-or-smaller-window edit leaves the agent blocked.
  #
  # Every other blocked phase (`:llm_failed`, `:compaction_failed`,
  # `:needs_repair`, `:compaction_loop_detected`) keeps its own exit: an edit
  # must not unstick it as a side effect. For those the machine is left alone
  # and the status broadcast pushes the new model, limit and cap.
  defp unblock_and_announce(state, old_status, old_limit) do
    new_limit = state.llm_metrics.context_limit

    unblocked? =
      old_status == :model_missing or
        (old_status == :context_overflow and new_limit > old_limit)

    state = if unblocked?, do: settle_unblocked(state), else: state

    if Machine.status_for(state.live.machine) == old_status do
      Broadcasts.status(state)
    end

    announce_pending_space_notice(state)
  end

  defp settle_unblocked(state) do
    {:ok, settled} = Turn.settle(state, {:unblocked})
    settled
  end

  # A `:model_missing` agent was blocked *at start*, so the start path's notice
  # never ran and nothing else consumes `space_notice_pending`: the flag is only
  # read when an agent starts. Its mounts have moved (a space edit cast them), so
  # the transcript still owes the agent the pair — send it the same self-message
  # the start path uses, and the existing handler appends it and clears the flag.
  #
  # One read on the recovery path, which is a user action, not a hot path.
  defp announce_pending_space_notice(state) do
    case Persistence.fetch_agent(state.space_id, state.name) do
      {:ok, %{space_notice_pending: true}} -> send(self(), :space_notice_pending)
      _no_pending_notice -> :ok
    end

    state
  end

  # The prompt's model section is composed once, at start, and never rebuilt
  # (prefix cache), so a change leaves it naming the old model and stating the
  # old verdict — and the context limit the agent budgets against is stale too.
  # The notice is the only place that can correct it.
  #
  # Nothing is said when the facts the prompt states are unchanged: `edit_agent`
  # also carries the thinking level, which the prompt says nothing about, so a
  # thinking-only edit owes no notice (it is still a real edit — the row and the
  # client config moved).
  defp announce_model_change(state, _old_facts, %{changed: []}), do: state

  defp announce_model_change(state, _old_facts, new_facts) do
    if Machine.status_for(state.live.machine) == :idle do
      settle_model_notice(state, new_facts)
    else
      queue_model_notice(state, new_facts)
    end
  end

  # The idle path: the `:idle`-only `{:model_notice, …}` settle appends the
  # user/assistant pair, stages a compaction when the pair needs one, or blocks
  # on overflow.
  defp settle_model_notice(state, new_facts) do
    {:ok, settled} = Turn.settle(state, {:model_notice, new_facts})

    case NoticeDelivery.outcome(state, settled, notice_text(new_facts, state.live.mode)) do
      # `:deferred` is a delivery: a compaction is carrying the pair and will
      # append it when it commits.
      outcome when outcome in [:appended, :deferred] ->
        settled

      # Nothing has it and nothing is in flight to add it, so the agent is left
      # describing its old model. Worth a warning, and *not* a failed model
      # change: the row is already persisted, and the change itself is what the
      # operator asked for.
      {:error, status} ->
        Logger.warning(
          "model change not announced on agent #{inspect(state.name)} " <>
            "(#{inspect(status)}): the new model is persisted, but the agent's " <>
            "transcript still describes the old one"
        )

        settled
    end
  end

  # The busy / blocked path (issue #254): the notice queues as one `:runtime`
  # inbox entry and the ordinary drain delivers it at the next boundary. The
  # entry holds the body only — the drain adds the `[From nest runtime | mode:
  # M]` header at render time, exactly as for any other queued entry — and a
  # second edit replaces a notice still in the queue rather than adding one.
  # (This function is reached only when the status is not `:idle`, so there is
  # nothing to drain here.)
  #
  # Limitation, when the agent is `:compacting` with a *staged* model notice on
  # its compaction entry (`{:compaction, _, %{kind: :model}}`): the machine is
  # the only transition authority, so the staged notice is left alone and lands
  # when that compaction commits — carrying the facts as of *that* edit — and
  # the queued notice (the latest facts) is drained right after, at the resume.
  # The agent therefore sees the staged facts and then the latest facts, rather
  # than only the latest. Correcting the staged entry in place would mean
  # mutating the machine outside a transition, which is not done.
  defp queue_model_notice(state, new_facts) do
    Inbox.enqueue_model_notice(state, notice_body(new_facts))
  end

  # Mutate the state for a new model/client and, when the edit named one, a new
  # max-tool-calls override. Does NOT broadcast — the caller owns the status
  # broadcast.
  defp apply_edit(state, new_model, client_config, opts) do
    {context_limit, context_limit_source} = Init.initial_context_limit(new_model)
    {max_tool_calls, max_tool_calls_override} = edited_max_tool_calls(state, opts)

    %{
      state
      | model: new_model,
        client_config: client_config,
        # Reset the threshold set so reminders re-fire under
        # the new model's context window. Mirrors the post-
        # compaction reset in `Machine.Compaction`.
        # Must be a `MapSet.new()` (not `%{}`) — the field is
        # structurally a MapSet across every other writesite
        # and `ContextReminder.highest_unannounced/3` calls
        # `MapSet.member?/2` directly. Regression test in
        # `test/nest/agents/agent_change_model_test.exs`.
        live: %{
          state.live
          | crossed_thresholds: MapSet.new(),
            max_tool_calls: max_tool_calls,
            max_tool_calls_override: max_tool_calls_override
        },
        llm_metrics: %{
          state.llm_metrics
          | context_limit: context_limit,
            context_limit_source: context_limit_source
        }
    }
  end

  # The effective cap and raw override after an edit. When the edit names the
  # override, it is resolved against the space's current default (one read on a
  # user action); when it does not, the agent's existing pair is kept.
  defp edited_max_tool_calls(state, opts) do
    case Keyword.fetch(opts, :max_tool_calls) do
      :error ->
        {state.live.max_tool_calls, state.live.max_tool_calls_override}

      {:ok, value} ->
        space_default = Nest.Spaces.environment(state.space_id).default_max_tool_calls
        {Config.resolve_max_tool_calls(value, space_default), value}
    end
  end
end
