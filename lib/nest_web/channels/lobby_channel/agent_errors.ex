defmodule NestWeb.LobbyChannel.AgentErrors do
  @moduledoc false
  # Maps `Agents.change_model` / `Agents.edit_agent` /
  # `Spaces.create_space_with_root_agent` error reasons to
  # `{:error, %{"reason" => ...}}` reply payloads. Extracted from the
  # lobby channel so it stays under the credo line cap.

  require Logger

  alias Nest.Agents.PersistedAgent
  alias Nest.Spaces.Space
  alias NestWeb.ErrorPayload

  # The `Nest.Sandbox.workspace_error/1` refusals a create can carry.
  @workspace_reasons [:workspace_required, :workspace_missing, :workspace_under_tmp]

  # The refusals whose reply code is simply the reason's own name, so one arm
  # covers them (see `create_payload/1`). `:space_archived` is here because a
  # create can *lose a race* with `Spaces.archive_space/1` — the start path
  # refuses it after the fact — and the client must hear the same code the
  # caller's own pre-check answers with, not a generic create failure.
  @simple_reasons @workspace_reasons ++
                    [:blueprint_missing, :missing_vocation, :space_archived]

  # A reason that carries its detail beside the tag: `{:scratch_path_taken, path}`,
  # `{:config_file_not_regular, path, type}`. One guard rather than a `{tag, _}`
  # pattern, which would send the wider ones to the `other` arm.
  defguardp is_tagged(reason)
            when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0))

  @doc false
  def change_model_payload(name, reason) do
    case reason do
      :agent_busy ->
        {:error, %{"reason" => "agent_busy"}}

      # A refusal that carries its own explanation. The reasoning-effort one
      # names the level that could not be sent and the levels that would work, so
      # the code alone is not actionable — and a user's own level choice is not a
      # server fault, so it must not be logged at `:error` by the arm below.
      # (`tagged_payload/2` covers this for the create and edit paths.)
      {:invalid_effort, _message} = refusal ->
        {:error, ErrorPayload.from_reason(refusal)}

      {:invalid_model, _} ->
        {:error, %{"reason" => "invalid_model"}}

      :not_found ->
        {:error, %{"reason" => "not_found"}}

      other ->
        Logger.error("Failed to change model on agent #{inspect(name)}: #{inspect(other)}")
        {:error, ErrorPayload.from_reason(other)}
    end
  end

  # Reasons that carry their whole reply themselves — `ErrorPayload.from_reason/1`
  # builds every key. Listed once because `tagged_payload/2` is the single place
  # they are answered.
  @verbatim_reasons [:config_file_not_regular, :invalid_effort]

  # The edit path's refusals whose reply code is the reason's own name. One
  # entry, and deliberately not the workspace trio `@simple_reasons` carries:
  # `edit_agent` takes no workspace, so it cannot produce one — a workspace is a
  # *space* property, edited through `edit_space` (`edit_space_payload/1`).
  @edit_simple [:agent_busy]

  @doc false
  def edit_payload(name, reason) do
    case reason do
      simple when simple in @edit_simple ->
        {:error, %{"reason" => to_string(simple)}}

      {:invalid_model, _} ->
        {:error, %{"reason" => "invalid_model"}}

      # The per-agent tool-call cap (#252): a client-side validation the server
      # repeats at the boundary.
      {:invalid_max_tool_calls, _} ->
        {:error, %{"reason" => "invalid_max_tool_calls"}}

      :context_overflow ->
        {:error, %{"reason" => "context_overflow"}}

      :not_found ->
        {:error, %{"reason" => "not_found"}}

      # A tagged reason carries a detail term, and `to_string/1` on a tuple
      # raises — which kills the channel process and leaves the client with no
      # reply at all. `create_payload/1` has the same arm; the log line and the
      # fallback code differ because this is an edit.
      # Any tuple whose head is a tag: the detail term may be one field
      # (`{:scratch_path_taken, path}`) or two (`{:config_file_not_regular, path,
      # type}`), and a narrow `{tag, _detail}` pattern would send the wider ones to
      # the `other` arm below, where `inspect` is all that is left.
      tagged when is_tagged(tagged) ->
        tagged_payload(tagged, {"Failed to edit agent #{inspect(name)}", "failed_to_edit"})

      other ->
        Logger.error("Failed to edit agent #{inspect(name)}: #{inspect(other)}")
        {:error, %{"reason" => "failed_to_edit"}}
    end
  end

  # The space edit's reply codes: the same refusals a create can carry (a
  # workspace the sandbox will not run, a tagged config-file reason), plus the
  # one field a client sends by *value* — the backend.
  @doc false
  def edit_space_payload(reason) do
    case reason do
      simple when simple in @simple_reasons ->
        {:error, %{"reason" => to_string(simple)}}

      # Another session is editing this space: its latch is up, so nothing may
      # start in it until that edit finishes or its claim expires.
      :space_changing ->
        {:error, %{"reason" => "space_changing"}}

      # Not a refusal — the edit needs the user's word first, because it stops
      # work. The plan rides the reply so the dialog can name what it costs.
      {:confirmation_required, plan} ->
        {:error, confirmation_payload(plan)}

      tagged when is_tagged(tagged) ->
        tagged_payload(tagged, {"Failed to edit space", "failed_to_edit"})

      %Ecto.Changeset{} = changeset ->
        space_changeset_payload(changeset, {"Failed to edit space", "failed_to_edit"})

      other ->
        Logger.error("Failed to edit space: #{inspect(other)}")
        {:error, %{"reason" => "failed_to_edit"}}
    end
  end

  # The wire form of `Nest.Spaces.Environment`'s `edit_plan` type: the agents the
  # edit would stop, each with its status and its running job count, and the
  # space's total. String keys because it is the wire.
  defp confirmation_payload(plan) do
    %{
      "reason" => "confirmation_required",
      "jobs" => plan.jobs,
      "agents" =>
        Enum.map(plan.agents, fn agent ->
          %{
            "name" => agent.name,
            "status" => Atom.to_string(agent.status),
            "jobs" => agent.jobs
          }
        end)
    }
  end

  # The space-creation path's context, for the `{log_prefix, fallback_code}`
  # pair a create failure is logged and answered with. A spawn by hand passes
  # its own, so a failed create in a space does not log "Failed to create
  # space".
  @space_create_context {"Failed to create space", "failed_to_create"}

  @doc false
  def create_payload(reason), do: create_payload(reason, @space_create_context)

  # `Spaces.create_space_with_root_agent/2` returns a *heterogeneous* reason
  # space: the workspace/vocation refusals a user can act on, a root-agent
  # name the client chose that is not filename-safe, plus changesets and
  # internal terms from the space insert and the agent spawn. Everything
  # except the first two groups stays generic (and logged), because an
  # `Ecto.Changeset` is neither `to_string/1`-able nor fit to show a user.
  @doc false
  def create_payload(reason, context) do
    case reason do
      # One arm for the refusals whose reply code is the reason's own name: the
      # workspace ones, the two the blueprint resolution adds, and the archive a
      # create can lose a race with. Listing them separately would be six copies
      # of one rule.
      simple when simple in @simple_reasons ->
        {:error, %{"reason" => to_string(simple)}}

      # The tagged refusals, which all carry a detail term beside the code.
      tagged when is_tagged(tagged) ->
        tagged_payload(tagged, context)

      # The root agent's name (`create_space`'s `agent_name`) is not a
      # filename-safe component. Matching `data:` on the *agent* schema is what
      # keeps this precise: a space changeset (blank `:name`, taken `:slug`, a
      # `:slug` that could not be an agent name) also carries `:name`/`:slug`
      # errors and must stay generic, and `Space.changeset/2` refuses an unsafe
      # slug before it ever becomes a name. The New Space form sends neither
      # field (the root agent is named `<slug>-root`), so this is for custom
      # clients.
      %Ecto.Changeset{data: %PersistedAgent{}, errors: errors} ->
        agent_changeset_payload(errors, context)

      # A space changeset refused the row. The one field a client sends that
      # `Space.create_changeset/2` validates by *value* is the sandbox backend,
      # so name that rather than answering "failed to create" about a choice the
      # user just made; the rest (a blank name, a taken slug) stays generic,
      # like the other unshowable reasons here.
      %Ecto.Changeset{data: %Space{}} = changeset ->
        space_changeset_payload(changeset, context)

      other ->
        context_payload(other, context)
    end
  end

  # A root-agent name the client chose that is not filename-safe gets a code
  # the client can show; any other agent-changeset error stays generic (and
  # logged), like the rest of this module's unshowable reasons.
  defp agent_changeset_payload(errors, context) do
    if Keyword.has_key?(errors, :name) do
      {:error, %{"reason" => "invalid_agent_name"}}
    else
      context_payload(errors, context)
    end
  end

  # A workspace whose `.nest` or `AGENTS.md` is not a regular file: Nest cannot
  # mask a symlink, and a mask that is merely omitted lets an agent replace the
  # file with one that grants host access. The client needs the path to tell the
  # user which file to replace.
  #
  # Each takes a `{log_prefix, fallback_code}` context; only the last arm uses it.
  # Reasons whose reply `ErrorPayload.from_reason/1` builds in full: the config
  # file one carries a path and a type, the reasoning-effort one carries the
  # server's own wording. One arm for both, so a new verbatim reason is one list
  # entry rather than another clause — and, being a `tagged_payload/2` clause, it
  # covers the create and edit paths at once.
  defp tagged_payload(tagged, _context)
       when is_tuple(tagged) and elem(tagged, 0) in @verbatim_reasons do
    {:error, ErrorPayload.from_reason(tagged)}
  end

  # The refusals whose reason carries a detail term. The two `"none"`-space
  # scratch ones come from the same place — such a space's agents live at
  # `/tmp/<name>` in the host's one `/tmp` — and each names what it refused: the
  # other space whose live agent holds the name, or the path that is already
  # something Nest does not own.
  defp tagged_payload({:scratch_name_in_use, other_space_name}, _context) do
    {:error, %{"reason" => "scratch_name_in_use", "space_name" => other_space_name}}
  end

  defp tagged_payload({:scratch_path_taken, path}, _context) do
    {:error, %{"reason" => "scratch_path_taken", "path" => path}}
  end

  # The space is at its agent cap (`Nest.Agents.StartGuard`). The limit rides
  # the reply so the dialog can name it — a generic "failed to create" would
  # hide the one fact the operator needs to act on.
  defp tagged_payload({:agent_limit, limit}, _context) do
    {:error, %{"reason" => "agent_limit", "limit" => limit}}
  end

  # A slug that resolves to nothing: stale blueprint data for the create path, a
  # client's own choice for a spawn (`spawn_agent` takes a slug), so the shared
  # line names neither cause — it says what is missing.
  defp tagged_payload({:vocation_not_found, slug}, _context) do
    Logger.warning("No vocation with slug #{inspect(slug)}")
    {:error, %{"reason" => "vocation_not_found"}}
  end

  # A tagged reason no arm above knows: log the detail and answer with the
  # caller's own code. "failed to create" and "failed to edit" are not
  # interchangeable — the client shows the user what it was trying to do.
  defp tagged_payload(other, context), do: context_payload(other, context)

  # The caller's own fallback, for every reason this module cannot word: log it
  # under the prefix of the action that was attempted, and answer with the code
  # that action owns. Three arms reach it — an unknown tagged reason, an agent
  # changeset with nothing a client can act on, and any other term.
  defp context_payload(reason, {log, code}) do
    Logger.error("#{log}: #{inspect(reason)}")
    {:error, %{"reason" => code}}
  end

  # A space changeset's client-facing fields, on both paths. Two of them have a
  # code both paths already own, so they are named rather than answered with a
  # generic failure: the backend, the one thing a client sends that the changeset
  # validates by *value* (a choice the user just made), and a blank workspace,
  # which `Nest.Sandbox.workspace_error/1` names and `describeWorkspaceError/1`
  # words. The rest (a blank name, a taken slug, an unshowable error) stays
  # generic and logged, under the `{log_prefix, fallback_code}` context of the
  # action that was attempted — the same context `create_payload/2` and
  # `tagged_payload/2` take.
  defp space_changeset_payload(
         %Ecto.Changeset{errors: errors},
         {log_prefix, fallback_code}
       ) do
    cond do
      Keyword.has_key?(errors, :sandbox_backend) ->
        {:error, %{"reason" => "invalid_sandbox_backend"}}

      # `environment_changeset/2`'s only `:workspace_path` error is
      # `validate_required` (blank or nil), so `workspace_required` is exact — and
      # a client mistake must not be logged at `:error` or shown as a raw code.
      Keyword.has_key?(errors, :workspace_path) ->
        {:error, %{"reason" => "workspace_required"}}

      true ->
        Logger.error("#{log_prefix}: #{inspect(errors)}")
        {:error, %{"reason" => fallback_code}}
    end
  end
end
