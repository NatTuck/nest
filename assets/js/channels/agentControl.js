/**
 * The agent channel's **control-plane** pushes: the frames that tell the agent
 * to do something rather than saying something to it.
 *
 * Split out of `./agent` (which owns the join, the message push and the event
 * handlers) because every one of these is the same shape — resolve the live
 * channel, push one frame, report a refusal — and because that module is at the
 * source-file cap. The behavior is unchanged: a missing channel reports
 * `Not connected to agent` instead of throwing, and a refusal reaches the
 * caller's `onError`.
 *
 * `chat:retry` and `chat:dismiss-error` (issue #237) are the jammed model call's
 * two answers. They are deliberately *not* `joinAgent`: rejoining the channel is
 * the connection-level Retry, and calling it for a model failure is what made
 * the old button look broken.
 */

import { agentChannelFor } from "./agent";

// The one push shape. `onError` is optional everywhere, matching the callers
// that only want the side effect.
function controlPush(agentId, event, payload, onError) {
  const channel = agentChannelFor(agentId);
  if (!channel) {
    if (onError) onError(new Error("Not connected to agent"));
    return;
  }

  channel.push(event, payload).receive("error", (err) => {
    if (onError) onError(err);
  });
}

/**
 * Request that the in-flight chat task for the agent halt immediately. A no-op
 * when the channel isn't connected.
 */
export function stopMessage(agentId, onError) {
  controlPush(agentId, "chat:stop", {}, onError);
}

/**
 * Retry a jammed provider call (issue #237): the server re-sends the existing
 * request with a fresh retry budget. A no-op when the channel isn't connected.
 */
export function retryTurn(agentId, onError) {
  controlPush(agentId, "chat:retry", {}, onError);
}

/**
 * Dismiss a jammed provider call (issue #237): the server closes the turn and
 * returns the agent to idle. A no-op when the channel isn't connected.
 */
export function dismissTurnError(agentId, onError) {
  controlPush(agentId, "chat:dismiss-error", {}, onError);
}

/**
 * Re-run the compactor after a `:compaction_failed` Agent status. A no-op when
 * the channel isn't connected.
 */
export function retryCompaction(agentId, onError) {
  controlPush(agentId, "chat:retry-compaction", {}, onError);
}

/**
 * Acknowledge a `:compaction_loop_detected` status. A no-op when the channel
 * isn't connected.
 */
export function compactionLoopOk(agentId, onError) {
  controlPush(agentId, "chat:loop-detected-ok", {}, onError);
}

/**
 * Send a slash command (`/compact`, `/compact <focus>`, …) to the agent.
 *
 * The text goes to the server **verbatim**: the control plane parses it, owns
 * the command set and answers every refusal (an unknown name, a bare `/`, an
 * agent that is not idle). This function decides nothing, and in particular it
 * never falls back to `sendMessage` — a slash draft is a command whatever its
 * name is, and a chat message would hand the model an instruction it cannot
 * run. Control-plane only: unlike `sendMessage` it appends no user message and
 * does not set `waitingForResponse`; the `compacting` status broadcast and the
 * compaction divider are the feedback.
 *
 * `onOk` fires when the server accepted the command, which is the only moment
 * the caller may clear the draft. A lost reply is reported as
 * `{reason: "command_timeout"}` rather than left looking like a success.
 */
export function sendCommand(agentId, text, { onOk, onError } = {}) {
  const channel = agentChannelFor(agentId);
  if (!channel) {
    if (onError) onError(new Error("Not connected to agent"));
    return;
  }

  channel
    .push("chat:command", { text })
    .receive("ok", () => {
      if (onOk) onOk();
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    })
    .receive("timeout", () => {
      if (onError) onError({ reason: "command_timeout" });
    });
}
