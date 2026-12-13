/**
 * Tests for `js/utils/agentStatus.js`.
 *
 * The mapping is table-driven over every status the server's
 * `Machine.status_for/1` can produce, so a status added there without a dot
 * here fails loudly instead of silently rendering the neutral fallback.
 */

import { describe, it } from "vitest";
import assert from "node:assert";
import { AGENT_STATUSES, agentStatusDot } from "./agentStatus";

/** The statuses `Nest.Agents.Agent.Machine.status_for/1` can return. */
const SERVER_STATUSES = [
  "idle",
  "streaming",
  "executing_tools",
  "retrying",
  "compacting",
  "needs_repair",
  "model_missing",
  "context_overflow",
  "compaction_failed",
  "compaction_loop_detected",
  "llm_failed",
];

/** The six blocked phases, which render a static red dot. */
const BLOCKED_STATUSES = [
  "needs_repair",
  "model_missing",
  "context_overflow",
  "compaction_failed",
  "compaction_loop_detected",
  "llm_failed",
];

describe("agentStatusDot", () => {
  it("knows every status the server can report", () => {
    for (const status of SERVER_STATUSES) {
      assert.ok(
        AGENT_STATUSES.includes(status),
        `missing dot mapping for server status ${status}`,
      );
    }
  });

  it("maps the statuses the client writes itself", () => {
    // Neither comes from a status broadcast: `stopped` arrives on the
    // `agent:stopped` lifecycle event, and `connecting` is the state
    // `setAgentConnecting` writes before the channel has answered. Both are
    // known values, so neither may fall through to the unknown-status dot —
    // that indicator means "this client does not recognise the value", which
    // cannot be true of a value the client wrote.
    assert.deepStrictEqual(agentStatusDot("stopped"), {
      className: "bg-slate-500",
      label: "Stopped",
    });
    assert.deepStrictEqual(agentStatusDot("connecting"), {
      className: "border-2 border-gray-400 animate-pulse",
      label: "Connecting",
    });
    assert.notStrictEqual(
      agentStatusDot("connecting").className,
      agentStatusDot(undefined).className,
    );
  });

  it("maps each working status to its dot and label", () => {
    const expected = {
      idle: { className: "bg-gray-300", label: "Idle" },
      streaming: {
        className: "bg-green-500 animate-pulse",
        label: "Streaming",
      },
      executing_tools: {
        className: "bg-amber-500 animate-pulse",
        label: "Executing tools",
      },
      compacting: {
        className: "bg-blue-500 animate-pulse",
        label: "Compacting",
      },
    };

    for (const [status, dot] of Object.entries(expected)) {
      assert.deepStrictEqual(agentStatusDot(status), dot, status);
    }
  });

  it("renders every blocked status as a static red dot", () => {
    for (const status of BLOCKED_STATUSES) {
      const dot = agentStatusDot(status);
      assert.strictEqual(dot.className, "bg-red-500", status);
      assert.ok(!dot.className.includes("animate-pulse"), status);
      assert.ok(dot.label.length > 0, status);
    }
  });

  it("labels each blocked status distinctly", () => {
    const labels = BLOCKED_STATUSES.map((s) => agentStatusDot(s).label);
    assert.strictEqual(new Set(labels).size, BLOCKED_STATUSES.length);
  });

  it("gives every known status a non-empty label", () => {
    for (const status of AGENT_STATUSES) {
      assert.ok(agentStatusDot(status).label.length > 0, status);
    }
  });

  it("gives an unknown status its own colour, never the idle grey", () => {
    const unknown = agentStatusDot("something_new");
    assert.strictEqual(unknown.label, "Unknown status: something_new");
    assert.notStrictEqual(unknown.className, agentStatusDot("idle").className);
    assert.ok(!unknown.className.includes("animate-pulse"));
  });

  it("gives a missing status the same distinct colour and a plain label", () => {
    for (const missing of [undefined, null, ""]) {
      const dot = agentStatusDot(missing);
      assert.strictEqual(
        dot.className,
        agentStatusDot("something_new").className,
      );
      assert.strictEqual(dot.label, "Unknown status");
    }
  });

  it("does not treat Object.prototype keys as known statuses", () => {
    assert.deepStrictEqual(agentStatusDot("toString"), {
      className: agentStatusDot(undefined).className,
      label: "Unknown status: toString",
    });
  });

  it("keeps grey exclusive to idle", () => {
    // Over every status this module knows, not just the server's: a client
    // status added later must not be able to pass itself off as a settled idle
    // agent either.
    const greyUsers = AGENT_STATUSES.filter((s) =>
      agentStatusDot(s).className.includes("bg-gray-300"),
    );
    assert.deepStrictEqual(greyUsers, ["idle"]);
  });
});
