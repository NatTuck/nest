defmodule Nest.Tools do
  @moduledoc """
  Tool dispatch for agent capabilities.

  Each tool is defined as a `Nest.LLM.Tool` that can be executed
  by the agent. Tools are sandboxed to the agent's `Nest.Sandbox.Mounts`.

  The sandbox's *capability map* (caps) is read from the
  `context` at call time, not captured in the tool closure. This
  means a single tool list works for all modes — the mode's caps
  flow in via the `context` map passed to `Nest.LLM.Tools.execute/3`.
  """

  require Logger

  alias Nest.Agents.Agent.BatchPlan
  alias Nest.Agents.Agent.Config
  alias Nest.LLM.Tool
  alias Nest.Sandbox.Mounts
  alias Nest.Tokens.Budget
  alias Nest.Tokens.ConversationSize

  alias Nest.Tools.{
    ArchivedAgents,
    FileTools,
    History,
    InspectFile,
    Pane,
    QueryAgent,
    ShellCmdTool,
    ShellJobs,
    SpawnAgent,
    Status,
    WaitForIdle
  }

  @doc """
  Returns a list of `Nest.LLM.Tool` structs for the given tool names.

  `mounts` is the `Nest.Sandbox.Mounts` value the tools hand back to
  `Nest.Sandbox`; the tools capture it and never see the directories in it.
  """
  @spec get_functions([String.t()], Mounts.t()) :: [Tool.t()]
  def get_functions(tool_names, mounts) do
    tool_names
    |> Enum.map(&resolve_tool(&1, mounts))
    |> Enum.reject(&is_nil/1)
  end

  # Resolve a single tool name, logging a warning when the name
  # doesn't correspond to a registered tool (so a vocation that
  # declares an unknown/legacy tool name silently losing it — and
  # potentially ending up with an empty tools list — is visible
  # in the logs instead of surfacing only later as an LLM 400).
  defp resolve_tool(name, mounts) do
    case get_function(name, mounts) do
      nil ->
        Logger.warning("Unknown tool #{inspect(name)} not registered; skipped")
        nil

      tool ->
        tool
    end
  end

  @doc """
  Returns a single `Nest.LLM.Tool` for a tool name.
  """
  @spec get_function(String.t(), Mounts.t()) :: Tool.t() | nil
  def get_function(name, mounts) do
    case name do
      name
      when name in [
             "agents-spawn",
             "agents-query",
             "agents-list",
             "agents-list-archived",
             "agents-archive",
             "agents-unarchive",
             "agents-batch",
             "agents-send",
             "agents-wait",
             "agents-history",
             "agents-status",
             "models-list"
           ] ->
        sub_agent_tool_function(name)

      name ->
        regular_tool_function(name, mounts)
    end
  end

  # Dispatch the sub-agent tool stubs. Kept as its own function
  # so `get_function/2` stays under the credo cyclomatic-
  # complexity cap.
  defp sub_agent_tool_function("agents-spawn"), do: SpawnAgent.function()
  defp sub_agent_tool_function("agents-query"), do: QueryAgent.function()
  defp sub_agent_tool_function("agents-list"), do: list_agents_function()

  defp sub_agent_tool_function("agents-list-archived"),
    do: ArchivedAgents.list_archived_function()

  defp sub_agent_tool_function("agents-archive"), do: archive_agent_function()
  defp sub_agent_tool_function("agents-unarchive"), do: ArchivedAgents.unarchive_function()
  defp sub_agent_tool_function("agents-batch"), do: batch_agent_function()
  defp sub_agent_tool_function("agents-send"), do: send_agent_function()
  defp sub_agent_tool_function("agents-wait"), do: WaitForIdle.function()
  defp sub_agent_tool_function("agents-history"), do: History.function()
  defp sub_agent_tool_function("agents-status"), do: Status.function()

  # Dispatch the models-list tool.
  defp sub_agent_tool_function("models-list"), do: models_list_function()

  # Dispatch the workspace, shell, and context tools. Kept as its
  # own function so `get_function/2` stays under the credo
  # cyclomatic-complexity cap.
  defp regular_tool_function("file-read", mounts), do: FileTools.read_file_function(mounts)
  defp regular_tool_function("file-write", mounts), do: FileTools.write_file_function(mounts)
  defp regular_tool_function("file-edit", mounts), do: FileTools.edit_function(mounts)
  defp regular_tool_function("file-inspect", mounts), do: InspectFile.build(mounts)
  defp regular_tool_function("shell-cmd", mounts), do: ShellCmdTool.function(mounts)
  defp regular_tool_function("shell-list", _mounts), do: ShellJobs.list_function()
  defp regular_tool_function("shell-wait", _mounts), do: ShellJobs.wait_function()
  defp regular_tool_function("shell-kill", _mounts), do: ShellJobs.kill_function()
  defp regular_tool_function("decisions-ask", _mounts), do: Pane.ask_function()
  defp regular_tool_function("decisions-list", _mounts), do: Pane.list_function()
  defp regular_tool_function("decisions-obsolete", _mounts), do: Pane.obsolete_function()
  defp regular_tool_function("todos-write", _mounts), do: Pane.todos_write_function()
  defp regular_tool_function("todos-list", _mounts), do: Pane.todos_list_function()
  defp regular_tool_function("context-check", _mounts), do: context_check_function()
  defp regular_tool_function("context-compact", _mounts), do: context_compact_function()
  defp regular_tool_function(_name, _mounts), do: nil

  @doc """
  JSON schema fragment for the `max_result_tokens` call arg.
  The LLM sees this on the tools that take it and learns it can
  choose the inline size. `Nest.Agents.Agent.ResultPolicy` treats it as
  the `requested` half of `min(requested, budget)`:

    * every tool but `file-read` → if exceeded, write the full output to
      the agent's scratch dir and inline a pointer + preview.
    * `file-read` → if exceeded, return an error result with the actual
      vs. requested token counts, because the content is already at the
      path the call named.
    * Other tools → bounded output by construction (limit unreachable).

  Tools whose result is already a fixed-size confirmation or a
  pointer (`agents-query`, `agents-spawn`, `agents-send`,
  `agents-archive`, `agents-unarchive`, `context-compact`,
  `shell-kill`) do not take it, and neither does `agents-batch`: its
  aggregate is an inbox message, not a tool result, so there is no
  inline result left to cap.
  (Decision 14 named only `agents-query` and `agents-spawn` because
  that is where the analysis happened to be done; the rationale
  applies to every tool whose result stops being a tool result.)

  `agents-history` and `agents-status` do not take it either: a range
  read is bounded by its own `length`, a search result is bounded by
  construction (one bounded snippet per matching message), and the
  status report is a fixed set of lines, so there is no second knob to
  offer. The default cap still applies to both results, through the
  same `SubAgentResults.bound/3` every response-bearing sub-agent tool
  goes through.

  The default is the tool's own: 8_000 for most, 32_000 for `file-read`.
  Asking for more is allowed and is honoured up to the budget the context
  actually leaves, so this is the knob for a result you expect to be large.
  """
  @spec max_result_tokens_schema() :: map()
  def max_result_tokens_schema do
    %{
      "type" => "integer",
      "description" =>
        "Maximum tokens for the inline result. Defaults to 8000 (32000 for " <>
          "file-read). Ask for more when you expect a large result; the value " <>
          "is capped by the context budget actually left. Over it, the result " <>
          "is saved to a file and you get a pointer plus a preview (or, for " <>
          "file-read, an error naming the size)."
    }
  end

  @doc """
  The `{space_id, agent_name}` ownership key for the calling agent.

  Tools that manage per-agent resources (background shell jobs) read
  this from the per-call context. The context is supplied by
  `Nest.Agents.Agent.BatchSizer`, which forwards the in-process turn's
  identity; both the writer (`shell-cmd`) and the readers
  (`shell-list`/`shell-wait`/`shell-kill`) must derive it the same way.

  A context without an identity is a bug, not a case to absorb: it used to
  default to `{:unknown, :unknown}`, one process-global key that two such
  callers would have shared — a background-job cap and a job list belonging to
  nobody. So it raises, and every test that drives one of these tools passes the
  identity it means.
  """
  @spec agent_key(map()) :: {term(), String.t()}
  def agent_key(context) when is_map(context) do
    space_id = Map.get(context, :space_id)
    name = Map.get(context, :agent_name)

    if is_nil(space_id) or not is_binary(name) do
      raise ArgumentError,
            "tool context has no agent identity: expected :space_id and :agent_name, got: " <>
              inspect(Map.take(context, [:space_id, :agent_name]))
    end

    {space_id, name}
  end

  # The `context-check` tool reports current context usage. The
  # function receives the live tool context (messages +
  # context_limit) via `BatchSizer.do_execute/2`, and computes
  # real stats using the same math as `ResultPolicy`/`BatchSizer`
  # so the LLM is told the exact budget that will be enforced on
  # its tool results.
  defp context_check_function do
    %Tool{
      name: "context-check",
      description:
        "Report current context usage: message count, tokens used vs the limit, " <>
          "percentage used, and usable remaining tokens (after the current messages " <>
          "and the response reserve).",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{"max_result_tokens" => max_result_tokens_schema()},
        "required" => []
      },
      function: fn _args, context ->
        context_check(context)
      end
    }
  end

  defp context_check(context) do
    messages = Map.get(context, :messages, [])

    case Map.get(context, :context_limit) do
      limit when is_integer(limit) and limit > 0 ->
        used = ConversationSize.size(messages)
        usable = Budget.remaining(messages, limit)
        pct = round(used / limit * 100)

        {:ok,
         "Context: #{length(messages)} messages, ~#{round(used)} / #{limit} tokens used " <>
           "(#{pct}%). Usable remaining: ~#{usable} tokens (after current messages + response reserve)."}

      _ ->
        {:ok, "Context: #{length(messages)} messages (limit unknown)."}
    end
  end

  # The `context-compact` `cover` argument's limit, in graphemes, shared with the
  # validator (`Machine.Response`) so the number the model is told and the number
  # enforced cannot drift.
  #
  # The schema's `maxLength` is advisory, and JSON Schema counts code points
  # while the validator counts graphemes (`String.length/1`): a string of
  # combining characters can pass one and fail the other. The validator is
  # authoritative, and graphemes are the friendlier unit to state to a model.
  @context_compact_cover_limit 100

  @doc "The `context-compact` `cover` limit, shared with the validator."
  @spec context_compact_cover_limit() :: pos_integer()
  def context_compact_cover_limit, do: @context_compact_cover_limit

  # The `context-compact` tool triggers compaction. It is a
  # control-flow tool: it is intercepted by the turn response
  # handler (`Nest.Agents.Agent.Machine.Response`, which requires
  # it to be the sole call in a batch) and
  # never actually invoked here, so its `function` is a stub.
  #
  # The two arguments split the job the single `focus` argument used to do, and
  # the split is the point: `cover` is guidance for the summarizer, `preserve`
  # is content the machinery carries into the summary message unchanged. Long
  # material belongs in `preserve` — a long `cover` is refused, because text
  # that size in the guidance slot reads to the compactor as instructions to
  # act on rather than a summary to write. These descriptions are what the
  # model reads, so they carry the contract.
  defp context_compact_function do
    %Tool{
      name: "context-compact",
      description:
        "Trigger compaction of the conversation to free up context budget. " <>
          "Must be the sole tool call in its own iteration.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "cover" => %{
            "type" => "string",
            "maxLength" => @context_compact_cover_limit,
            "description" =>
              "Short guidance (#{@context_compact_cover_limit} characters or fewer) " <>
                "naming what the compaction summary must cover — e.g. the current " <>
                "task and the decisions made. A longer value is refused: put literal " <>
                "content you want carried into the summary in `preserve` instead."
          },
          "preserve" => %{
            "type" => "string",
            "description" =>
              "Content to carry into the post-compaction summary message verbatim — " <>
                "your own hand-written summary of the task, state, and next steps, or " <>
                "anything else the next context must not lose. It is reproduced " <>
                "unchanged, so write it as the text you want to see, not as " <>
                "instructions to the summarizer."
          }
        },
        "required" => []
      },
      function: fn _args, _context ->
        {:ok, "Compaction request received."}
      end
    }
  end

  # The `agents-list` tool: enumerate the non-archived agents in
  # this space, whether or not they currently have a live
  # process. Returns each agent's name, vocation, status, depth,
  # mode and running shell-job count. Like `agents-spawn`, the
  # `function` here is a stub — `ToolLoop` handles it inline by
  # reading the space's non-archived agents.
  defp list_agents_function do
    %Tool{
      name: "agents-list",
      description:
        "List the non-archived agents in this space (running or not), with their " <>
          "name, vocation, status, depth, mode, and `running_jobs` — how many shell " <>
          "jobs the agent has running right now. Use this to discover agents you " <>
          "can delegate to.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{"max_result_tokens" => max_result_tokens_schema()},
        "required" => []
      },
      function: fn _args, _context ->
        {:ok, "List agents request received."}
      end
    }
  end

  # The `agents-send` tool: send a message to another agent in this
  # space. Unlike `agents-query`, it creates no reply obligation — the
  # target owes nothing back. If the target is idle the message becomes
  # its next user message (starting a turn); if the target is busy the
  # message is queued and delivered at the target's next turn boundary —
  # before it starts its next LLM request, or when it goes idle if the
  # turn ends first. A delivery carries the FIFO head batch: a queued
  # human message is delivered alone, a run of peer messages is combined
  # into one user message (offloaded to a scratch file when over the
  # configured `max-async-message-tokens` cap).
  #
  # A *successful* send also discharges any reply the caller owes the
  # target, so this is how a peer answers an `agents-query`.
  #
  # The `function` here is a stub. Real execution lives in
  # `Nest.Agents.Agent.ToolLoop.run_send_agent/2`, which looks up the
  # target agent and hands the message to its GenServer via
  # `Agent.deliver_note/3`.
  defp send_agent_function do
    %Tool{
      name: "agents-send",
      description:
        "Send a message to another agent in this space. This creates no " <>
          "reply obligation: the target owes you nothing. If that agent is " <>
          "idle the message becomes its next user message; if it is busy the " <>
          "message is queued and delivered at its next turn boundary — " <>
          "before it starts its next request, or when it goes idle if the " <>
          "turn ends first. A queued message is delivered on its own, ahead " <>
          "of anything queued behind it (peer messages sent in the same " <>
          "window are delivered together as one message). " <>
          "Use this to hand off work or share information with a peer or " <>
          "sub-agent, and to reply to a peer that queried you with " <>
          "`agents-query`: a successful send discharges the reply you owe " <>
          "that peer. `set_mode` moves the target's mode as part of the same " <>
          "delivery: the change and the instruction that depends on it arrive " <>
          "together.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "name" => %{
            "type" => "string",
            "description" =>
              "The name of the agent to message, or `@<username>` to address a human " <>
                "in this space (a human's address needs the `@`; a bare name is an agent's)."
          },
          "message" => %{
            "type" => "string",
            "description" => "The message to deliver to that agent."
          },
          "set_mode" => set_mode_property()
        },
        "required" => ["name", "message"]
      },
      function: fn _args, _context ->
        {:ok, "Send message request received."}
      end
    }
  end

  # The `set_mode` property the send tools share, and the rule the sender is
  # held to (`Nest.Agents.Agent.ModeAuthority`): a mode may be held or lowered,
  # never raised, and only the user can raise one. One definition, so the tools
  # cannot describe the same argument differently — and the default description
  # is the message-shaped one, which is what two of the three want.
  @spec set_mode_property(String.t()) :: map()
  def set_mode_property(
        description \\ "Optional: also move the target's mode. `\"mine\"` means your own " <>
          "current mode. You may only hold a mode or lower it, and only the " <>
          "user can raise one; a refused change is this call's error."
      ) do
    %{"type" => "string", "enum" => ["mine", "plan", "act"], "description" => description}
  end

  # The `agents-wait` tool: register interest in the named agents
  # (or, with an empty list, every other agent in this space) going idle, and
  # return immediately (issue #54). It never blocks: when there is something to
  # wait for, the machine ends the caller's turn so the agent goes idle and the
  # watch's notice wakes it; when there is nothing to wait for the turn simply
  # continues. It carries no payload (issue #62). The spec lives in
  # `Nest.Tools.WaitForIdle`; execution lives in
  # `Nest.Agents.Agent.ToolLoop.run_wait_for_idle/2`, which delegates to
  # `Nest.Agents.Agent.Watch` in the turn's tool worker.

  # The `agents-archive` tool: stop + mark existing agents in
  # this space archived. They are then excluded from `agents-list`
  # and the lobby sidebar, and querying them is an error. Use this
  # to clean up long-lived specialists you're done with.
  #
  # `name` takes one agent name or a list of them: cleaning up after a
  # multi-agent workflow usually means several at once.
  #
  # The `function` here is a stub. Real execution lives in
  # `Nest.Agents.Agent.ToolLoop`, which routes through the agent
  # GenServer to stop and archive each target.
  defp archive_agent_function do
    %Tool{
      name: "agents-archive",
      description:
        "Stop and archive sub-agents in this space. The archived agents are no " <>
          "longer listed or queryable. Use this to clean up specialists you no " <>
          "longer need. Pass one name, or a list of names to archive several in " <>
          "a single call. Warning: Archiving an agent deletes its private /tmp space.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "name" => %{
            "type" => ["string", "array"],
            "items" => %{"type" => "string"},
            "description" =>
              "The name of the sub-agent to archive, or a non-empty list of " <>
                "names to archive in one call."
          }
        },
        "required" => ["name"]
      },
      function: fn _args, _context ->
        {:ok, "Archive agent request received."}
      end
    }
  end

  # The `models-list` tool: list available models from providers
  # that have `expose_models` enabled. Optionally filtered by provider.
  #
  # The `function` here is a stub. Real execution lives in
  # `Nest.Agents.Agent.ToolLoop`, which calls `Models.list/0` and
  # filters by provider and expose_models flag. The output uses the
  # `"provider/model-name"` format that `agents-spawn`'s `model`
  # argument expects.
  defp models_list_function do
    %Tool{
      name: "models-list",
      description:
        "List available models from providers that have expose_models enabled, " <>
          "one per line, optionally filtered by provider name. Each line begins " <>
          "with the \"provider/model-name\" string to feed to `agents-spawn`'s " <>
          "`model` argument, followed by two-space-separated fields that are " <>
          "present only when there is something to say: `input:` the input " <>
          "modalities the model claims (a line whose `input:` field names " <>
          "`image` positively claims image input; a line with no `input:` " <>
          "field made no claim, so the model may still accept images), " <>
          "`ctx:` its context limit in tokens, and `tags:` the provider's " <>
          "tags. A field reading `invalid` was configured in a form that " <>
          "cannot be read.",
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "provider" => %{
            "type" => "string",
            "description" =>
              "Optional provider name to filter models by. If omitted, returns " <>
                "models from all providers with expose_models enabled."
          },
          "max_result_tokens" => max_result_tokens_schema()
        },
        "required" => []
      },
      function: fn _args, _context ->
        {:ok, "Models list request received."}
      end
    }
  end

  # The `agents-batch` description, extracted so the tool builder stays
  # inside credo's ABC bound: the concatenation is the bulk of what it says.
  defp batch_description do
    "Fan ONE instruction out over a set of items to concurrent sub-agents " <>
      "and receive the aggregate later as a message in your inbox: a JSON " <>
      "array of each child's final response string, in item order. " <>
      "Nothing waits — this call returns as soon as the batch is " <>
      "launched. Use this instead of many " <>
      "separate agents-spawn calls when every item gets the same task. " <>
      "Provide `items` (a non-empty list) OR `glob` (a pattern expanded " <>
      "to readable files — preferred for large sets, so you never list " <>
      "files by hand). An item is a short *parameter* — a path, an id, or a " <>
      "one-line instruction, at most #{BatchPlan.max_item_chars()} characters; " <>
      "for a longer instruction, pass " <>
      "short items and a `template` that renders them with {item}. If " <>
      "`template` is given it is rendered per item with {item} and {index}; if " <>
      "omitted, each item is the instruction. Children are named from their " <>
      "item when the call has a template or a glob, and by position " <>
      "(`<prefix>-item-<n>`, or `item-<n>` with no prefix) otherwise. " <>
      "`archive` defaults to true. " <>
      "Sub-agents can be spawned down to a maximum depth of " <>
      "#{Config.configured_max_depth()}."
  end

  # The `agents-batch` tool: the fork-join sub-agent API. The model
  # makes ONE call that fans a single templated instruction out over a
  # set of items to concurrent sub-agents; the aggregate — a JSON array
  # of each child's final response, in item order — arrives later as a
  # message in the caller's inbox, not as this call's return value.
  # It never enumerates per-item prompts or tracks child names — that
  # bookkeeping is the runtime's job.
  #
  # Provide `items` (a non-empty list of item strings) OR `glob` (a
  # pattern expanded to readable files, preferred for large sets).
  # `template` (optional) is rendered per item with `{item}` /
  # `{index}`; when omitted the item string itself is the instruction.
  # `archive` defaults to true (children are cleaned up after
  # responding). `max_concurrency` is clamped to a configured ceiling.
  #
  # The `function` here is a stub. Real execution lives in
  # `Nest.Agents.Agent.BatchCoordinator.run/2`, dispatched from
  # `ToolLoop.run_agents_batch/2`. There is no `required` field — the
  # items/XOR/glob shape is validated at runtime so a descriptive error
  # reaches the model.
  defp batch_agent_function do
    %Tool{
      name: "agents-batch",
      description: batch_description(),
      parameters_schema: %{
        "type" => "object",
        "properties" => %{
          "template" => %{
            "type" => "string",
            "description" =>
              "Optional instruction template, rendered once per item. Must " <>
                "contain {item} or {index} when present. Omit to use each " <>
                "item as its own instruction."
          },
          "items" => %{
            "type" => "array",
            "items" => %{
              "type" => "string",
              "maxLength" => BatchPlan.max_item_chars()
            },
            "description" =>
              "The items to fan out over (each becomes one sub-agent): a " <>
                "parameter per child — a path, an id, or a one-line instruction, " <>
                "at most #{BatchPlan.max_item_chars()} characters each. Provide " <>
                "this OR `glob`, not both."
          },
          "set_mode" =>
            set_mode_property(
              "Optional: the mode every child of this batch runs in. " <>
                "`\"mine\"` means your own current mode, which is also what " <>
                "omitting it gives. You may only hold a mode or lower it; a " <>
                "refused change is this call's error."
            ),
          "glob" => %{
            "type" => "string",
            "description" =>
              "A glob pattern (e.g. \"tests/**/*_test.exs\") expanded to " <>
                "readable regular files, one sub-agent per file. Provide " <>
                "this OR `items`, not both."
          },
          "vocation" => %{
            "type" => "string",
            "description" =>
              "Vocation slug for every child (e.g. \"programmer\"). When omitted, " <>
                "the space's blueprint default is used; a space whose blueprint " <>
                "names no default refuses the call, so pass one."
          },
          "model" => %{
            "type" => "string",
            "description" =>
              "Model for every child as a \"provider/model-name\" string " <>
                "(see `models-list`). Inherits your own model when omitted."
          },
          "timeout" => %{
            "type" => "integer",
            "description" =>
              "Per-item milliseconds before a child is abandoned and its " <>
                "result marked as an error. Defaults to 300000 (5 minutes)."
          },
          "archive" => %{
            "type" => "boolean",
            "description" =>
              "When true (the default), stop and archive each child after " <>
                "it responds."
          },
          "name_prefix" => %{
            "type" => "string",
            "description" =>
              "Optional constant prefix prepended to each child's name. With a " <>
                "`template` or a `glob` the rest of the name comes from the item " <>
                "(`<prefix>-<item>`, with `-1`/`-2` when the same item repeats); " <>
                "without either, from its position (`<prefix>-item-<n>`)."
          },
          "max_concurrency" => %{
            "type" => "integer",
            "description" =>
              "Maximum children to run at once for this call. Clamped to a " <>
                "configured ceiling. The default is typically fine."
          },
          "on_error" => %{
            "type" => "string",
            "enum" => ["collect", "fail_fast"],
            "description" =>
              "\"collect\" (default) keeps a failed/timed-out item as an " <>
                "error marker in its slot and still includes the rest; " <>
                "\"fail_fast\" stops the rest at the first failure and " <>
                "reports it."
          }
        },
        "required" => []
      },
      function: fn _args, _context ->
        {:ok, "Batch agents request received."}
      end
    }
  end
end
