/**
 * The workspace refusals the *space* create and edit paths can carry. Returns
 * `null` for any other reason.
 *
 * Only the space paths have them: a workspace is a space property, so an agent
 * edit cannot produce one (`LobbyChannel`'s `edit_agent` neither takes nor
 * validates a workspace). The wording therefore names the *space*, not the
 * agent — "a working directory is required for this space".
 */
function describeWorkspaceError(reason) {
  switch (reason) {
    case "workspace_required":
      // The space's, not the agent's: this reason comes from the space create
      // and edit paths, where the workspace belongs to the space every agent in
      // it inherits.
      return "A working directory is required for this space.";
    case "workspace_missing":
      return "That working directory doesn't exist on the server.";
    case "workspace_under_tmp":
      return "The working directory can't be under /tmp. Choose a directory outside /tmp.";
    default:
      return null;
  }
}

/**
 * A `.nest` or `AGENTS.md` that is not a regular file cannot be masked, and a
 * mask that is merely omitted lets an agent replace the file with one that
 * grants host access (`.nest`) or changes another agent's prompt (`AGENTS.md`).
 * So the workspace is refused until it is a regular file. Not "is a symlink":
 * the reason fires for a directory, a fifo, a hardlink or an unreadable path
 * too, so the sentence must not name a type it was not told. Returns `null`
 * for any other reason.
 *
 * The single wording for this refusal: `describeEditError`,
 * `describeCreateError` and `errorText` (the send and channel-join paths) all
 * call it, so the three cannot drift apart.
 */
export function describeConfigFileError(err) {
  if (err?.reason !== "config_file_not_regular") return null;

  // The one type the generic sentence would be false about: a hardlink *is* a
  // regular file. It is refused because writing the other name rewrites this
  // one, so the remedy is not `cp` — copying over it leaves two names on the
  // inode — but removing the other name.
  if (err?.type === "hardlink") {
    return err?.path
      ? `${err.path} has more than one name on disk, so Nest can't protect it — writing the other name rewrites it. Remove the other name (or delete the file and copy it back) and try again.`
      : "A .nest or AGENTS.md in that workspace has more than one name on disk, so Nest can't protect it — writing the other name rewrites it. Remove the other name and try again.";
  }

  return err?.path
    ? `${err.path} is not a regular file. Nest can't protect it from being rewritten, so it must be a regular file — copy the file into the workspace instead of linking it.`
    : "A .nest or AGENTS.md in that workspace is not a regular file. Nest can't protect it from being rewritten, so it must be a regular file — copy the file into the workspace instead of linking it.";
}

/**
 * A refusal that carries its own wording. The server puts `message` on the wire
 * for these because the code alone is not actionable — the reasoning-effort
 * refusal names the level that could not be sent and the levels that would
 * work, which the browser cannot reconstruct. Shared by every describe function
 * so one of them cannot silently forget it and fall back to a bare code.
 *
 * Returns `null` when this is not such a refusal.
 */
function describeServerWordedError(err) {
  if (err?.reason !== "invalid_effort") return null;

  return err?.message || "That reasoning level can't be sent to this model.";
}

/**
 * Map an `edit_agent` error reply to a user-friendly message. The reply is
 * `{reason: <code>, path?: <path>, type?: <type>}` — the whole payload, not a
 * bare reason string, because some reasons need the `path` (and the config-file
 * refusal needs the `type`) — mirroring the `:reply` payload from
 * `LobbyChannel.handle_in("edit_agent", …)`.
 */
export function describeEditError(err) {
  const reason = err?.reason;

  const configFile = describeConfigFileError(err);
  if (configFile) return configFile;

  const serverWorded = describeServerWordedError(err);
  if (serverWorded) return serverWorded;

  const workspace = describeWorkspaceError(reason);
  if (workspace) return workspace;

  switch (reason) {
    case "agent_busy":
      return "Agent is busy. Wait for the current chat to finish before editing.";
    case "invalid_model":
      return "That model isn't configured on the server.";
    case "invalid_max_tool_calls":
      return "Max tool calls must be a whole number of at least 1.";
    case "context_overflow":
      return "The conversation is too full to record the change. Compact or start a new session.";
    case "not_found":
      return "Agent not found. Refresh the page and try again.";
    case "invalid_payload":
      return "Couldn't read the edit. Try again.";
    default:
      return reason
        ? `Failed to edit agent: ${reason}`
        : "Failed to edit agent.";
  }
}

/**
 * Map an `edit_space` error reply to a user-friendly message. The reply is
 * `{reason: <code>, path?: <path>, type?: <type>}` — the whole payload, because
 * the config-file refusal needs the `path` (and its `type`) — mirroring the
 * `:reply` payload from `LobbyChannel.handle_in("edit_space", …)`.
 *
 * The shared refusals (`workspace_*`, the config-file one) are worded by the
 * same helpers the create and edit-agent paths use, so the three cannot drift.
 */
export function describeSpaceEditError(err) {
  const reason = err?.reason;

  const configFile = describeConfigFileError(err);
  if (configFile) return configFile;

  const workspace = describeWorkspaceError(reason);
  if (workspace) return workspace;

  switch (reason) {
    case "invalid_sandbox_backend":
      // The server validates the backend by *value*, so this is a choice the
      // user just made, not a failed request.
      return "That sandbox backend isn't one this server implements.";
    case "invalid_max_tool_calls":
      return "Default max tool calls must be a whole number of at least 1.";
    case "not_found":
      return "Space not found. Refresh the page and try again.";
    case "space_changing":
      // Another session is editing this space: its edit holds the space paused,
      // and only one edit may run at a time. Nothing is wrong with *this* save —
      // it just has to wait for that one to finish. It is also what a socket that
      // reconnected between the preview and the confirmation sees (the claim
      // belongs to the channel process that took it, and the new one is a
      // different caller), so the message must not name a second person.
      return "Another session is editing this space — possibly this one, if the page reconnected. Try again once that edit finishes.";
    case "invalid_payload":
      return "Couldn't read the edit. Try again.";
    default:
      return reason
        ? `Failed to save the space: ${reason}`
        : "Failed to save the space.";
  }
}

/**
 * Map a `create_space` error reply to a user-friendly message. The reply is
 * `{reason: <code>, path?: <path>, type?: <type>}` (mirroring the `:reply`
 * reasons from `LobbyChannel.handle_in("create_space", …)`); an `Error` object
 * still falls through to its `message`.
 */
export function describeCreateError(err) {
  const reason = err?.reason;

  const configFile = describeConfigFileError(err);
  if (configFile) return configFile;

  const serverWorded = describeServerWordedError(err);
  if (serverWorded) return serverWorded;

  const workspace = describeWorkspaceError(reason);
  if (workspace) return workspace;

  switch (reason) {
    case "blueprint_missing":
      return "That blueprint no longer exists. Pick another one.";
    case "vocation_not_found":
      return "That blueprint's root agent vocation no longer exists. Pick another blueprint.";
    case "missing_vocation":
      return "No agent vocation is configured on the server.";
    case "invalid_agent_name":
      return "Agent names can only contain letters, numbers, dashes and underscores.";
    case "invalid_max_tool_calls":
      return "Max tool calls must be a whole number of at least 1.";
    case "scratch_path_taken":
      // The name is free, but the host directory Nest would use for this
      // agent's scratch already exists and is not Nest's — so Nest will not
      // adopt it (and would refuse to remove it later). Only a `none`-backend
      // space can hit this: it is the one that puts its agents in the host /tmp.
      return err?.path
        ? `There is already something at ${err.path} on the server, and it is not this space's. Pick another agent name.`
        : "There is already something at that agent's scratch path on the server. Pick another agent name.";
    case "scratch_name_in_use":
      // A `none`-backend space runs commands on the host, so its agents'
      // scratch directories all live under the one host `/tmp`. Two such
      // spaces can therefore never share an agent name.
      return err?.space_name
        ? `Space "${err.space_name}" already uses that agent name. Spaces with the "none" sandbox backend share the host /tmp, so their names must be unique across them.`
        : 'That agent name is already used by a space with the "none" sandbox backend. Those spaces share the host /tmp, so their names must be unique across them.';
    default:
      return err?.message || "Failed to create space.";
  }
}

/**
 * Map an `archive_agent` error reply to a sentence (#238).
 *
 * The confirm dialog's own refusals: an agent that is already gone
 * (`not_found`), a shared agent the caller may read but not dispose of
 * (`shared_read_only`), and one this user may not touch at all (`forbidden`).
 */
export function describeArchiveError(err) {
  switch (err?.reason) {
    case "not_found":
      return "This agent no longer exists.";
    case "shared_read_only":
      return "This agent is shared with you — you can read it, but not archive it.";
    case "forbidden":
      return "You cannot archive this agent.";
    default:
      return err?.message || "Failed to archive the agent.";
  }
}

/**
 * Map a `clone_agent` error reply to a sentence (#238).
 *
 * The refusals the click can really hit: a stale page whose message is gone
 * (`index_not_found`), an agent that has been deleted (`not_found`), a shared
 * agent the caller may read but not copy (`shared_read_only`), and one this user
 * may not touch at all (`forbidden`). Anything else is the server's own
 * `clone_failed`, which carries its reason in `message`.
 */
export function describeCloneError(err) {
  switch (err?.reason) {
    case "index_not_found":
      return "That message is no longer in this agent's history, so there is nothing to clone from.";
    case "not_found":
      return "This agent no longer exists.";
    case "shared_read_only":
      return "This agent is shared with you — you can read it, but not clone it.";
    case "forbidden":
      return "You cannot clone this agent.";
    default:
      return err?.message || "Failed to clone the agent.";
  }
}

// The server's status names, said as the state they are. A status this build
// does not know still gets a sentence: "busy" is true of every one of them.
const AGENT_STATUS_TEXT = {
  streaming: "streaming a response",
  executing_tools: "running tools",
  compacting: "compacting the conversation",
  compaction_failed: "waiting for a compaction retry",
  compaction_loop_detected: "waiting for a compaction loop to be acknowledged",
  retrying: "retrying a failed model call",
  llm_failed: "waiting for a failed model call to be retried or dismissed",
  context_overflow: "out of context",
  needs_repair: "waiting for its messages to be repaired",
  model_missing: "missing a model",
};

/**
 * What the control plane says when it refuses a composed submission: a chat
 * send, a slash command, or a space-feed note. Returns `null` for any other
 * reason.
 *
 * Nothing here decides anything — these are the reasons the server answers with
 * (`NestWeb.AgentChannel`, `Nest.Agents.Commands`,
 * `NestWeb.LobbyChannel.SpaceFeed`), and a sentence is the whole job. The
 * command reasons matter most: a command that the server refused is *not* a
 * message, so the wording has to make clear that nothing was sent and the draft
 * is still there to try again.
 */
export function describeSendError(err) {
  const reason = err?.reason;
  if (typeof reason !== "string") return null;

  if (reason.startsWith("agent_status_")) {
    const status = reason.slice("agent_status_".length);
    const what = AGENT_STATUS_TEXT[status] ?? "busy";
    return `The agent is ${what} right now — try again when it's idle.`;
  }

  switch (reason) {
    case "unknown_command":
      return err?.command
        ? `/${err.command} is not a command.`
        : "That is not a command.";
    case "empty_command":
      return "Type a command after the slash.";
    case "invalid_command":
      return "That command could not be read.";
    case "command_timeout":
      return "No reply from the agent — check the connection and try again.";
    case "commands_are_not_notes":
      // The feed has no command plane; a command belongs to the agent page,
      // where the control plane that owns it is reachable.
      return "Slash commands run on the agent's page.";
    default:
      return null;
  }
}

/**
 * Human-readable status label for the agent header status dot.
 */
export function getStatusLabel(
  status,
  streaming,
  executingTools,
  waitingForResponse,
  compacting,
) {
  if (status !== "connected") return status;
  if (compacting) return "Compacting conversation…";
  if (streaming) return "Generating response";
  if (executingTools) return "Executing tools";
  if (waitingForResponse) return "Waiting for response";
  return "Ready";
}
