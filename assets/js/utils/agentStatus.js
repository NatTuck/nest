/**
 * The single mapping from an agent's observable status to the coloured
 * status dot (#53). The sidebar's agent rows and the space view's agent
 * cards both render this dot, so the mapping lives here rather than being
 * duplicated in each surface.
 *
 * The status set mirrors `Nest.Agents.Agent.Machine.status_for/1` — the
 * server's single authority for the observable status:
 *
 *   - the working statuses: `idle`, `streaming`, `executing_tools`,
 *     `retrying`, `compacting`;
 *   - the six blocked statuses (`needs_repair`, `model_missing`,
 *     `context_overflow`, `compaction_failed`, `compaction_loop_detected`,
 *     `llm_failed`) that are terminal-ish stalls needing an external action
 *     to leave.
 *
 * `retrying` (issue #237) is working, not stalled: the agent is between
 * attempts at a model call and will answer if one succeeds, so it pulses.
 * `llm_failed` is the stall that follows a call it cannot retry any further —
 * it needs the operator's Retry or Dismiss — so it is static red.
 *
 * Working statuses pulse so a glance distinguishes "doing something" from
 * "sitting still"; blocked statuses are a static red — a stall is a fact to
 * read, not an activity to watch.
 *
 * One entry is not a machine status at all: `stopped` (#73). An agent that has
 * stopped has no process, so it has no phase for the server to report, and the
 * frame that says so is a lifecycle event (`agent:stopped`), not a status
 * broadcast. The row carries it as its status because a row's status is this
 * dot's only input. Without it a stopped agent keeps the neutral `idle` that a
 * row with no live process is given by default — the same lie `catalog.js`'s
 * `applyAgentStatuses` documents for `model_missing`.
 *
 * `connecting` is the same kind of entry from the client's side (#52): the
 * state between asking for an agent's channel and hearing back, which
 * `setAgentConnecting` writes before the server has said anything about the
 * agent at all. It is a known state, so it must not fall through to the
 * unknown-status dot: that indicator means "this client does not recognise the
 * value", which cannot be true of a value this client wrote.
 */

/** Dot classes and label for each known status. */
const STATUS_DOTS = {
  idle: { className: "bg-gray-300", label: "Idle" },
  streaming: { className: "bg-green-500 animate-pulse", label: "Streaming" },
  executing_tools: {
    className: "bg-amber-500 animate-pulse",
    label: "Executing tools",
  },
  compacting: { className: "bg-blue-500 animate-pulse", label: "Compacting" },
  retrying: { className: "bg-amber-500 animate-pulse", label: "Retrying" },
  needs_repair: { className: "bg-red-500", label: "Needs repair" },
  model_missing: { className: "bg-red-500", label: "Model missing" },
  context_overflow: { className: "bg-red-500", label: "Context overflow" },
  compaction_failed: { className: "bg-red-500", label: "Compaction failed" },
  compaction_loop_detected: {
    className: "bg-red-500",
    label: "Compaction loop detected",
  },
  llm_failed: { className: "bg-red-500", label: "Model call failed" },
  // Flat, and outside both the idle grey and the unknown violet: a stopped
  // agent is a fact to read, like a blocked one, but it is not a stall.
  stopped: { className: "bg-slate-500", label: "Stopped" },
  // The client's own join state (`setAgentConnecting`), which no server
  // broadcast produces. Hollow and pulsing — in flight, with nothing reported
  // yet — and deliberately unfilled, so it cannot be mistaken for the settled
  // grey of `idle`.
  connecting: {
    className: "border-2 border-gray-400 animate-pulse",
    label: "Connecting",
  },
};

/**
 * The dot classes and label for a status the client does not recognise
 * (or has not been told). Violet is deliberately outside the status
 * palette: `bg-gray-300` already means `idle`, and an unknown status must
 * not be able to impersonate it.
 */
const UNKNOWN_DOT_CLASS = "bg-violet-500";

/**
 * The statuses this module knows about, in the order the tests and any
 * legend should present them.
 */
export const AGENT_STATUSES = Object.keys(STATUS_DOTS);

/**
 * Resolve the dot for an agent status.
 *
 * An unrecognised (or missing) status falls back to a neutral dot with its
 * own colour, deliberately *not* the idle grey: grey must mean "idle" and
 * nothing else, or a status the client has not learned yet would silently
 * read as a healthy resting agent. The label names the value, so the
 * tooltip is not silently wrong either.
 *
 * @param {string | null | undefined} status — the agent's observable status.
 * @returns {{ className: string, label: string }}
 */
export function agentStatusDot(status) {
  if (Object.hasOwn(STATUS_DOTS, status)) {
    return STATUS_DOTS[status];
  }
  return {
    className: UNKNOWN_DOT_CLASS,
    label: status ? `Unknown status: ${status}` : "Unknown status",
  };
}
