/**
 * Tests for channels.js behavior
 * Verifies protocol compliance with agent-channel-protocol.md
 * All tests verify behavior through store state changes only
 */

import { describe, it, beforeEach, vi } from "vitest";
import assert from "node:assert";
import {
  resetMockSocket,
  setNextJoinResult,
  setNextPushResult,
  captureNextPush,
  simulateServerEvent,
  connectSocket,
  disconnectSocket,
  errorSocket,
} from "./__mocks__/phoenix";
import { useStore } from "./store";
import {
  initChannels,
  joinLobby,
  leaveLobby,
  joinAgent,
  leaveAgent,
  requestHistory,
  sendMessage,
  stopMessage,
  retryTurn,
  dismissTurnError,
  retryCompaction,
  compactionLoopOk,
  sendCommand,
  killShellJob,
  fetchShellLog,
  refreshShellJobs,
  requestInbox,
  createSpace,
  suggestSpaceName,
  createInvite,
  revokeInvite,
  archiveSpace,
  editSpace,
  cancelEditSpace,
  unarchiveSpace,
  unarchiveAgent,
  archiveAgent,
  cloneAgent,
  clearAgentChannels,
  agentChannels,
} from "./channels";

describe("editSpace", () => {
  // The three environment properties plus the three settings the same dialog
  // carries that are not the environment (`context_warnings`, `max_agents`,
  // `default_max_tool_calls`).
  const environment = {
    workspace_path: "/home/nat/ws",
    network_access: false,
    sandbox_backend: "docker",
    context_warnings: true,
    max_agents: 5,
    default_max_tool_calls: 25,
  };

  it("pushes the environment and the non-environment settings, and forwards the reply", async () => {
    setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
    joinLobby();
    setNextPushResult("lobby", "edit_space", {
      ok: { workspace_path: "/home/nat/ws", network_access: false },
    });

    const captured = captureNextPush("lobby", "edit_space");
    let reply = null;
    editSpace(7, environment, (resp) => {
      reply = resp;
    });

    assert.deepStrictEqual(await captured, { space_id: 7, ...environment });

    await vi.waitFor(() => {
      assert.strictEqual(reply.network_access, false);
    });
  });

  it("adds the confirmation flag only on the second push", async () => {
    // The first push is the one the server may answer with
    // `confirmation_required`; the second says the user has seen the plan.
    const captured = captureNextPush("lobby", "edit_space");
    editSpace(7, { ...environment, confirm: true });

    assert.deepStrictEqual(await captured, {
      space_id: 7,
      ...environment,
      confirm: true,
    });
  });

  it("forwards a refusal to onError", async () => {
    setNextPushResult("lobby", "edit_space", {
      error: { reason: "workspace_missing" },
    });

    let refused = null;
    editSpace(7, environment, null, (err) => {
      refused = err;
    });

    await vi.waitFor(() => {
      assert.strictEqual(refused.reason, "workspace_missing");
    });
  });

  it("marks a space paused and resumed from the latch's frames", async () => {
    simulateServerEvent("lobby", "space:paused", { space_id: 7 });
    await vi.waitFor(() => {
      assert.deepStrictEqual(useStore.getState().pausedSpaces, [7]);
    });

    simulateServerEvent("lobby", "space:resumed", { space_id: 7 });
    await vi.waitFor(() => {
      assert.deepStrictEqual(useStore.getState().pausedSpaces, []);
    });
  });

  it("applies the server's whole space:updated frame to the store", async () => {
    useStore.setState({
      spaces: [
        {
          id: 7,
          name: "s",
          workspace_path: "/old",
          network_access: true,
          sandbox_backend: "bwrap",
        },
      ],
    });

    simulateServerEvent("lobby", "space:updated", {
      space: {
        id: 7,
        name: "s",
        workspace_path: "/home/nat/ws",
        network_access: false,
        sandbox_backend: "docker",
      },
    });

    await vi.waitFor(() => {
      const [space] = useStore.getState().spaces;
      assert.strictEqual(space.network_access, false);
      assert.strictEqual(space.workspace_path, "/home/nat/ws");
      assert.strictEqual(space.sandbox_backend, "docker");
    });
  });
});

describe("channels", () => {
  beforeEach(() => {
    resetMockSocket();
    useStore.getState()._reset();
    clearAgentChannels();
    leaveLobby();
  });

  describe("initChannels", () => {
    it("should update store.isConnected to true when socket connects", async () => {
      initChannels();
      connectSocket();
      // Wait for async callback
      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().isConnected, true);
      });
      // A successful dial clears the failure flag, so the two are mutually
      // exclusive and the gate at `/` cannot both navigate and redirect.
      assert.strictEqual(useStore.getState().connectionFailed, false);
    });

    it("should update store.isConnected to false when socket disconnects", async () => {
      initChannels();
      connectSocket();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().isConnected, true);
      });

      disconnectSocket();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().isConnected, false);
      });
    });

    it("should update store.isConnected to false when socket errors", async () => {
      initChannels();
      connectSocket();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().isConnected, true);
      });

      errorSocket();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().isConnected, false);
      });
      // A dial that errored without connecting is exactly what the gate at `/`
      // turns into a redirect to /login (issue #95): `isConnected` alone
      // cannot express it, because it is also false before the handshake lands.
      assert.strictEqual(useStore.getState().connectionFailed, true);
    });

    it("registers the socket lifecycle handlers once, however often it is called", async () => {
      // Phoenix's client does NOT dedupe these. Each `onOpen`/`onClose`/
      // `onError` pushes another `[ref, callback]` pair into its own list, and
      // `off/1` is the only removal. `initChannels` is called from two mount
      // effects (`RootGate` and `Layout`), and React StrictMode runs each mount
      // effect twice in development, so without the off-then-register in
      // `initChannels` one socket event would run four handlers.
      //
      // The store setter is spied on rather than the mock's registration list:
      // the observable is "one event, one handler run", and the closure
      // resolves `store.setIsConnected` off the captured state object at call
      // time, so a spy installed before `initChannels` is the one it calls.
      const store = useStore.getState();
      const spy = vi.spyOn(store, "setIsConnected");

      initChannels();
      initChannels();

      connectSocket();

      await vi.waitFor(() => {
        assert.strictEqual(spy.mock.calls.length, 1);
      });
      // ...and the surviving handler is still wired to the store, i.e. the
      // off-then-register did not simply drop every handler.
      assert.strictEqual(useStore.getState().isConnected, true);
    });

    describe("token-gated connect", () => {
      it("does not call socket.connect() when no token is in localStorage", async () => {
        localStorage.removeItem("nest_token");
        const { getSocket } = await import("./channels");
        const sock = getSocket();
        const original = sock.connect;
        let calls = 0;
        sock.connect = (...args) => {
          calls += 1;
          return original.apply(sock, args);
        };

        initChannels();

        assert.strictEqual(
          calls,
          0,
          "initChannels must not connect when no token is stored",
        );

        sock.connect = original;
      });

      it("calls socket.connect() when a token is in localStorage", async () => {
        localStorage.setItem("nest_token", "valid-token");
        const { getSocket } = await import("./channels");
        const sock = getSocket();
        const original = sock.connect;
        let calls = 0;
        sock.connect = (...args) => {
          calls += 1;
          return original.apply(sock, args);
        };

        initChannels();

        assert.strictEqual(
          calls,
          1,
          "initChannels must connect exactly once when a token is stored",
        );

        sock.connect = original;
      });

      it("does not call socket.connect() when socket is already connected", async () => {
        localStorage.setItem("nest_token", "valid-token");
        const { getSocket } = await import("./channels");
        const sock = getSocket();
        // Simulate the socket already being open (e.g. HMR
        // re-init without a page refresh).
        connectSocket();
        const original = sock.connect;
        let calls = 0;
        sock.connect = (...args) => {
          calls += 1;
          return original.apply(sock, args);
        };

        initChannels();

        assert.strictEqual(
          calls,
          0,
          "initChannels must not reconnect when socket is already open",
        );

        sock.connect = original;
      });
    });
  });

  describe("getSocket", () => {
    it("should return the socket instance", async () => {
      const { getSocket } = await import("./channels");
      const socket = getSocket();
      assert.strictEqual(typeof socket, "object");
    });
  });

  describe("joinLobby", () => {
    it("should set store.agents when receiving init event", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "agent-1", model: { name: "Test Agent" } }],
          models: [],
        },
      });

      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      assert.deepStrictEqual(useStore.getState().agents, [
        {
          name: "agent-1",
          model: { name: "Test Agent" },
          space_id: null,
          status: "idle",
          runningJobs: 0,
          parentId: null,
          parentName: null,
          depth: 0,
        },
      ]);
    });

    it("stores the server defaults for the thinking default and max tool calls", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          default_thinking_effort: "medium",
          default_max_tool_calls: 17,
        },
      });

      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().defaultThinkingEffort, "medium");
      });
      assert.strictEqual(useStore.getState().defaultMaxToolCalls, 17);
    });

    it("should set store.models when receiving init event", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [{ name: "gpt-4", provider: "openai" }],
        },
      });

      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().models.length, 1);
      });

      assert.deepStrictEqual(useStore.getState().models, [
        { name: "gpt-4", provider: "openai" },
      ]);
    });

    it("should call onOk callback on successful join", async () => {
      let called = false;
      joinLobby(() => {
        called = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(called, true);
      });
    });

    it("should call onError callback on join error", async () => {
      // The store intentionally logs a console.error on lobby join
      // failure for server-side observability. Silence the leak
      // here; the dedicated "should log console error on lobby join
      // failure" test below asserts the error was emitted.
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      try {
        let errorCalled = false;
        let errorReason = null;
        setNextJoinResult("lobby", { error: "lobby_full" });
        joinLobby(
          () => {},
          (err) => {
            errorCalled = true;
            errorReason = err.reason;
          },
        );

        await vi.waitFor(() => {
          assert.strictEqual(errorCalled, true);
        });
        assert.strictEqual(errorReason, "lobby_full");
      } finally {
        errorSpy.mockRestore();
      }
    });

    it("should log console error on lobby join failure", async () => {
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setNextJoinResult("lobby", { error: "lobby_full" });

      joinLobby(
        () => {},
        () => {},
      );

      await vi.waitFor(() => {
        assert.strictEqual(errorSpy.mock.calls.length > 0, true);
      });

      const errorMessage = errorSpy.mock.calls.find((call) =>
        call[0]?.includes("Lobby channel join error"),
      );
      assert.ok(errorMessage, "Expected console error for lobby join failure");

      errorSpy.mockRestore();
    });

    it("should be idempotent - call onOk immediately if already joined", async () => {
      let firstCalled = false;
      let secondCalled = false;

      joinLobby(() => {
        firstCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(firstCalled, true);
      });

      joinLobby(() => {
        secondCalled = true;
      });

      assert.strictEqual(secondCalled, true);
    });
  });

  describe("lobby events", () => {
    it("should add agent to store.agents on agent:created event", async () => {
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 0);
      });

      simulateServerEvent("lobby", "agent:created", {
        name: "new-agent",
        model: { name: "gpt-4", provider: "openai" },
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });
      assert.strictEqual(useStore.getState().agents[0].name, "new-agent");
    });

    it("should move an agent to archivedAgents on agent:archived event", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [
            {
              name: "sub",
              space_id: 7,
              model: { name: "gpt-4" },
              parentName: "root",
              depth: 1,
            },
          ],
          archived_agents: [],
          models: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      simulateServerEvent("lobby", "agent:archived", {
        space_id: 7,
        name: "sub",
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 0);
        assert.strictEqual(useStore.getState().archivedAgents.length, 1);
      });
      assert.strictEqual(useStore.getState().archivedAgents[0].name, "sub");
    });

    it("should mark an agent stopped on agent:stopped event", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "sub", space_id: 7, model: { name: "gpt-4" } }],
          archived_agents: [],
          models: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      // The premise: the row starts on the neutral default, so the assertion
      // below cannot pass because the status was already "stopped". That
      // default is the lie this frame exists to correct — a row with no live
      // process is not idle.
      assert.strictEqual(useStore.getState().agents[0].status, "idle");

      simulateServerEvent("lobby", "agent:stopped", {
        space_id: 7,
        name: "sub",
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents[0].status, "stopped");
      });

      // Still listed. A stopped agent has no process, but it is not gone: it
      // is rehydrated on demand the next time it is addressed, so dropping the
      // row would be a different and false claim.
      assert.strictEqual(useStore.getState().agents.length, 1);
    });

    it("should leave an archived agent alone when a late agent:stopped arrives", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "sub", space_id: 7, model: { name: "gpt-4" } }],
          archived_agents: [],
          models: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      // An archive stops the agent too, and the stop is emitted by the agent's
      // own `terminate/2`, so it can arrive second. It must not pull the row
      // back into the active list — the archive already said where it went.
      simulateServerEvent("lobby", "agent:archived", {
        space_id: 7,
        name: "sub",
      });
      simulateServerEvent("lobby", "agent:stopped", {
        space_id: 7,
        name: "sub",
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedAgents.length, 1);
      });
      assert.strictEqual(useStore.getState().agents.length, 0);
      assert.strictEqual(useStore.getState().archivedAgents[0].name, "sub");
    });

    it("should move an agent back to agents on agent:unarchived event", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          archived_agents: [
            {
              name: "sub",
              space_id: 7,
              model: { name: "gpt-4" },
              parentName: "root",
              depth: 1,
              archived: true,
            },
          ],
          models: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedAgents.length, 1);
      });

      simulateServerEvent("lobby", "agent:unarchived", {
        space_id: 7,
        name: "sub",
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
        assert.strictEqual(useStore.getState().archivedAgents.length, 0);
      });
      assert.strictEqual(useStore.getState().agents[0].name, "sub");
      assert.strictEqual(useStore.getState().agents[0].archived, false);
    });

    it("should hydrate archivedAgents from the init payload", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          archived_agents: [
            { name: "old", space_id: 7, archived: true, parent_name: null },
          ],
          models: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedAgents.length, 1);
      });
      assert.strictEqual(useStore.getState().archivedAgents[0].name, "old");
    });

    it("should update brokenAgents on broken_agents_updated event", async () => {
      // The lobby's `init` ships with `broken_agents: []` (so
      // the channel join doesn't block on `Models.list/0`); a
      // follow-up `broken_agents_updated` event arrives once the
      // async fetch completes. Verify the JS store reacts to that
      // follow-up — without it the broken agents would never
      // appear in the sidebar's broken list.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "ghost-agent", space_id: 7, status: "idle" }],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      // A persisted agent with no live process is listed with a
      // placeholder `idle`; the stamp is what makes it read as broken.
      assert.strictEqual(useStore.getState().agents[0].status, "idle");
      assert.deepStrictEqual(useStore.getState().brokenAgents, []);

      simulateServerEvent("lobby", "broken_agents_updated", {
        broken_agents: [
          {
            name: "ghost-agent",
            space_id: 7,
            model: { name: "ghost-model" },
            status: "model_missing",
          },
        ],
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().brokenAgents.length, 1);
        assert.strictEqual(
          useStore.getState().brokenAgents[0].name,
          "ghost-agent",
        );
      });

      // #53: the flat-list row carries the reason too, so the sidebar
      // renders a red "Model missing" dot instead of a neutral "Idle".
      assert.strictEqual(useStore.getState().agents[0].status, "model_missing");
    });

    it("should apply a space-scoped agent:status frame to the flat list", async () => {
      // #53: the sidebar dot reads `status` off the flat agents list, so a
      // live status frame from the lobby must land there.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [
            { name: "child", space_id: 1, status: "idle" },
            { name: "other", space_id: 1, status: "idle" },
          ],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 2);
      });

      simulateServerEvent("lobby", "agent:status", {
        space_id: 1,
        name: "child",
        status: "streaming",
      });

      await vi.waitFor(() => {
        const agents = useStore.getState().agents;
        assert.strictEqual(agents[0].status, "streaming");
        assert.strictEqual(agents[1].status, "idle");
      });
    });

    it("should ignore a malformed agent:status frame", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "child", space_id: 1, status: "idle" }],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      simulateServerEvent("lobby", "agent:status", { name: "child" });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents[0].status, "idle");
      });
    });

    it("should apply an agent:jobs frame to the flat list (#175)", async () => {
      // The sidebar's job count has no other live source: a job starting or
      // finishing does not change the agent's status, so no status frame
      // carries it.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [
            { name: "child", space_id: 1, status: "idle" },
            { name: "other", space_id: 1, status: "idle" },
          ],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 2);
      });

      simulateServerEvent("lobby", "agent:jobs", {
        space_id: 1,
        name: "child",
        count: 2,
      });

      await vi.waitFor(() => {
        const agents = useStore.getState().agents;
        assert.strictEqual(agents[0].runningJobs, 2);
        assert.strictEqual(agents[1].runningJobs, 0);
      });
    });

    it("should ignore agent:updated broadcasts without name or model", async () => {
      // Defensive guard — a malformed broadcast should not
      // crash the store. Without `name` or `model` we
      // simply skip the `applyAgentModelUpdate` call. The
      // `if (payload?.name && payload?.model)` short-circuit
      // is the only branch in this handler and exercising
      // the false branch is the primary value of this test.
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], broken_agents: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        return true;
      });

      // Should not throw with a payload missing `name`:
      simulateServerEvent("lobby", "agent:updated", { model: { name: "x" } });

      // Or with a payload missing `model`:
      simulateServerEvent("lobby", "agent:updated", { name: "x" });

      // Or with an empty payload entirely:
      simulateServerEvent("lobby", "agent:updated", {});

      // Sanity: the store's agents list is empty (none of
      // the malformed payloads should have created an
      // entry).
      assert.strictEqual(useStore.getState().agents.length, 0);
    });

    it("applies the model update when both name and model are present", async () => {
      // The success path of the same handler. When the
      // payload includes `name` AND `model`, the gate
      // opens and `applyAgentModelUpdate` runs end-to-end.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "agent-1", model: { name: "old-model" } }],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      simulateServerEvent("lobby", "agent:updated", {
        name: "agent-1",
        model: { name: "new-model", provider: "openai" },
      });

      await vi.waitFor(() => {
        const agents = useStore.getState().agents;
        assert.strictEqual(agents[0].model.name, "new-model");
        assert.strictEqual(agents[0].model.provider, "openai");
      });
    });

    it("applies a max_tool_calls override from agent:updated, and clears it", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [{ name: "agent-1", model: { name: "old-model" } }],
          models: [],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length, 1);
      });

      simulateServerEvent("lobby", "agent:updated", {
        name: "agent-1",
        model: { name: "new-model", provider: "openai" },
        max_tool_calls: 12,
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents[0].max_tool_calls, 12);
      });

      // `null` clears the override (the agent inherits the default again).
      simulateServerEvent("lobby", "agent:updated", {
        name: "agent-1",
        model: { name: "new-model", provider: "openai" },
        max_tool_calls: null,
      });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents[0].max_tool_calls, null);
      });
    });

    it("should move a space into archivedSpaces on space:archived", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          spaces: [{ id: 1, name: "alpha", slug: "alpha" }],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().spaces.length, 1);
      });

      simulateServerEvent("lobby", "space:archived", { space_id: 1 });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().spaces.length, 0);
        assert.strictEqual(useStore.getState().archivedSpaces.length, 1);
      });
      assert.strictEqual(useStore.getState().archivedSpaces[0].id, 1);
    });

    it("should restore a space into the active list on space:unarchived", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          archived_spaces: [{ id: 1, name: "alpha", slug: "alpha" }],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedSpaces.length, 1);
      });

      simulateServerEvent("lobby", "space:unarchived", { space_id: 1 });

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedSpaces.length, 0);
        assert.strictEqual(useStore.getState().spaces.length, 1);
      });
      assert.strictEqual(useStore.getState().spaces[0].id, 1);
    });

    it("ignores space:archived / space:unarchived without a space_id", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          spaces: [{ id: 1, name: "alpha", slug: "alpha" }],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().spaces.length, 1);
      });

      // A malformed payload (no `space_id`) must not crash the
      // handler or move any space.
      simulateServerEvent("lobby", "space:archived", {});
      simulateServerEvent("lobby", "space:unarchived", {});
      simulateServerEvent("lobby", "space:archived", { space_id: null });

      await vi.waitFor(() => {
        return true;
      });

      assert.strictEqual(useStore.getState().spaces.length, 1);
      assert.strictEqual(useStore.getState().archivedSpaces.length, 0);
    });

    it("should set archivedSpaces from the init payload", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          archived_spaces: [{ id: 9, name: "zeta", slug: "zeta" }],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().archivedSpaces.length, 1);
      });
      assert.strictEqual(useStore.getState().archivedSpaces[0].id, 9);
    });

    it("should set providers and the removed names from the init payload", async () => {
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
          providers: [{ name: "acme" }, { name: "pegasus" }],
          // The names `local.toml` records as deleted. They are sent because a
          // provider the merge drops is otherwise simply absent from the list,
          // with nothing to explain it.
          deleted_providers: ["pegasus"],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.deepStrictEqual(
          useStore.getState().providers.map((p) => p.name),
          ["acme", "pegasus"],
        );
      });
      assert.deepStrictEqual(useStore.getState().deletedProviders, ["pegasus"]);
    });

    it("should update store.models on models_updated event", async () => {
      // Triggered by `rescanModels/0` on the new-agent page (and
      // any future rescan CTA). The lobby rebroadcasts the merged
      // catalog (static + auto-discovered, with any
      // `config.toml` changes reloaded server-side) so the
      // store's `models` reflects whatever the server holds.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [{ name: "old-model", provider: "old-provider" }],
          broken_agents: [],
        },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().models.length, 1);
      });

      simulateServerEvent("lobby", "models_updated", {
        models: [
          { name: "old-model", provider: "old-provider" },
          { name: "fresh-model", provider: "fresh-provider" },
        ],
      });

      await vi.waitFor(() => {
        const names = useStore.getState().models.map((m) => m.name);
        assert.deepStrictEqual(names, ["old-model", "fresh-model"]);
      });
    });

    it("should update store.providers on providers_updated event", async () => {
      // Emitted after a successful `save_providers` push so the GUI's
      // in-memory provider list reflects the newly persisted set without
      // a re-fetch.
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().providers.length, 0);
      });

      simulateServerEvent("lobby", "providers_updated", {
        providers: [{ name: "brand-new" }],
        deleted_providers: ["gone"],
      });

      await vi.waitFor(() => {
        assert.deepStrictEqual(useStore.getState().providers, [
          { name: "brand-new" },
        ]);
      });
      // The frame carries the removal record too, so a save from this client
      // shows what it just recorded.
      assert.deepStrictEqual(useStore.getState().deletedProviders, ["gone"]);
    });

    it("should update store.probeCacheStats on probe_cache_stats event", async () => {
      // Broadcast by every `clear_probe_cache`, so a second admin's clear
      // refreshes this GUI's panel without a round trip.
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().probeCacheStats, null);
      });

      const stats = {
        entries: 2,
        oldest_age_s: 90,
        path: "/tmp/probe-cache.json",
      };
      simulateServerEvent("lobby", "probe_cache_stats", { stats });

      await vi.waitFor(() => {
        assert.deepStrictEqual(useStore.getState().probeCacheStats, stats);
      });
    });

    it("should store null stats when the probe_cache_stats frame carries none", async () => {
      // A frame we cannot read must not leave the previous numbers on
      // screen: the panel renders null as an explicit unknown.
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().probeCacheStats, null);
      });

      useStore.getState().setProbeCacheStats({
        entries: 3,
        oldest_age_s: 10,
        path: "/tmp/probe-cache.json",
      });

      simulateServerEvent("lobby", "probe_cache_stats", {});

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().probeCacheStats, null);
      });
    });
  });

  describe("probe cache pushes", () => {
    async function joinConnectedLobby() {
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();
      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().providers.length, 0);
      });
    }

    it("requestProbeCacheStats pushes probe_cache_stats and stores the reply's stats", async () => {
      const { requestProbeCacheStats } = await import("./channels");
      await joinConnectedLobby();

      const stats = {
        entries: 5,
        oldest_age_s: 3600,
        path: "/tmp/probe-cache.json",
      };
      setNextPushResult("lobby", "probe_cache_stats", { ok: { stats } });

      const capturePromise = captureNextPush("lobby", "probe_cache_stats");
      requestProbeCacheStats();
      assert.deepStrictEqual(await capturePromise, {});

      await vi.waitFor(() => {
        assert.deepStrictEqual(useStore.getState().probeCacheStats, stats);
      });
    });

    it("requestProbeCacheStats stores null when the reply carries no stats", async () => {
      const { requestProbeCacheStats } = await import("./channels");
      await joinConnectedLobby();

      useStore.getState().setProbeCacheStats({
        entries: 9,
        oldest_age_s: 0,
        path: "/tmp/stale.json",
      });

      setNextPushResult("lobby", "probe_cache_stats", { ok: {} });

      requestProbeCacheStats();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().probeCacheStats, null);
      });
    });

    it("requestProbeCacheStats forwards a server-side error to onError and keeps the stats", async () => {
      const { requestProbeCacheStats } = await import("./channels");
      await joinConnectedLobby();

      const stats = {
        entries: 5,
        oldest_age_s: 3600,
        path: "/tmp/probe-cache.json",
      };
      useStore.getState().setProbeCacheStats(stats);

      setNextPushResult("lobby", "probe_cache_stats", {
        error: { reason: "forbidden" },
      });

      let captured = null;
      requestProbeCacheStats(
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.deepStrictEqual(captured, { reason: "forbidden" });
      });
      // A refused read changed nothing, so the last numbers the lobby
      // sent stay on screen.
      assert.deepStrictEqual(useStore.getState().probeCacheStats, stats);
    });

    it("clearProbeCache pushes clear_probe_cache and stores the post-clear stats", async () => {
      const { clearProbeCache } = await import("./channels");
      await joinConnectedLobby();

      useStore.getState().setProbeCacheStats({
        entries: 5,
        oldest_age_s: 3600,
        path: "/tmp/probe-cache.json",
      });

      const stats = {
        entries: 0,
        oldest_age_s: null,
        path: "/tmp/probe-cache.json",
      };
      setNextPushResult("lobby", "clear_probe_cache", { ok: { stats } });

      const capturePromise = captureNextPush("lobby", "clear_probe_cache");
      clearProbeCache();
      assert.deepStrictEqual(await capturePromise, {});

      await vi.waitFor(() => {
        assert.deepStrictEqual(useStore.getState().probeCacheStats, stats);
      });
    });

    it("clearProbeCache forwards a server-side error to onError and keeps the stats", async () => {
      const { clearProbeCache } = await import("./channels");
      await joinConnectedLobby();

      const stats = {
        entries: 5,
        oldest_age_s: 3600,
        path: "/tmp/probe-cache.json",
      };
      useStore.getState().setProbeCacheStats(stats);

      setNextPushResult("lobby", "clear_probe_cache", {
        error: { reason: "forbidden" },
      });

      let captured = null;
      clearProbeCache(
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.deepStrictEqual(captured, { reason: "forbidden" });
      });
      // A refused clear changed nothing, so the panel keeps reporting
      // what is still cached.
      assert.deepStrictEqual(useStore.getState().probeCacheStats, stats);
    });

    it("both pushes call onError when not connected to the lobby", async () => {
      const { clearProbeCache, requestProbeCacheStats } = await import(
        "./channels"
      );

      const errors = [];
      requestProbeCacheStats(
        () => {},
        (err) => errors.push(err.message),
      );
      clearProbeCache(
        () => {},
        (err) => errors.push(err.message),
      );

      assert.deepStrictEqual(errors, [
        "Not connected to lobby",
        "Not connected to lobby",
      ]);
    });

    it("both pushes are no-ops when not connected and no onError is provided", async () => {
      const { clearProbeCache, requestProbeCacheStats } = await import(
        "./channels"
      );

      // Should not throw on the disconnected path.
      requestProbeCacheStats();
      clearProbeCache();
    });
  });

  describe("rescanModels", () => {
    it("pushes rescan_models over the lobby channel and forwards the reply", async () => {
      const { rescanModels } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();

      await vi.waitFor(() => {
        // channel is joined
        assert.strictEqual(useStore.getState().models.length >= 0, true);
      });

      // The reply is what says whether the scan learned everything: its
      // `pending` list names the providers that never answered, and the pages
      // render that. It only reaches them through this callback.
      setNextPushResult("lobby", "rescan_models", {
        ok: { scan_id: 9, pending: ["pegasus"] },
      });

      let reply = null;
      const capturePromise = captureNextPush("lobby", "rescan_models");
      rescanModels((resp) => {
        reply = resp;
      });

      const captured = await capturePromise;
      assert.deepStrictEqual(captured, {});

      await vi.waitFor(() => {
        assert.deepStrictEqual(reply, { scan_id: 9, pending: ["pegasus"] });
      });
    });

    it("invokes onError when not connected to lobby", async () => {
      const { rescanModels } = await import("./channels");
      let errorCalled = false;
      rescanModels(
        () => {},
        () => {
          errorCalled = true;
        },
      );
      assert.strictEqual(errorCalled, true);
    });

    it("is a no-op when not connected and no onError is provided", async () => {
      // Cover the `if (onError)` short-circuit inside the
      // disconnected-lobby branch — when the caller passes
      // no error callback, the inner `onError(...)` call
      // is skipped (otherwise we'd dereference undefined).
      const { rescanModels } = await import("./channels");
      // Should not throw.
      rescanModels();
    });

    it("forwards the lobby-disconnect error to createSpace's onError", async () => {
      // Mirror for `createSpace` — exercise the
      // `if (onError)` truthy branch on the disconnected
      // path. Closes the last remaining uncovered line in
      // `channels.js`'s lobbyChannel-is-null guards.
      const { createSpace } = await import("./channels");
      let captured = null;
      createSpace(
        { name: "x" },
        1,
        () => {},
        (err) => {
          captured = err;
        },
      );
      assert.notStrictEqual(captured, null);
      assert.strictEqual(captured.message, "Not connected to lobby");
    });

    it("is a no-op when createSpace is called without an onError", async () => {
      // Mirror of the rescanModels no-onError
      // coverage — verifies the short-circuit cleanly
      // when the caller only cares about success.
      const { createSpace } = await import("./channels");
      // Should not throw on the disconnected path even
      // without a fallback onError.
      createSpace({ name: "x" }, 1, () => {});
    });

    it("forwards the server-side error payload to onError", async () => {
      const { rescanModels } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();

      await vi.waitFor(() => {
        return true;
      });

      setNextPushResult("lobby", "rescan_models", { error: { reason: "x" } });

      let captured = null;
      rescanModels(
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.notStrictEqual(captured, null);
      });
      assert.deepStrictEqual(captured, { reason: "x" });
    });
  });

  describe("saveProviders", () => {
    it("pushes the provider list over the lobby channel and calls onOk on success", async () => {
      const { saveProviders } = await import("./channels");
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().providers.length >= 0, true);
      });

      setNextPushResult("lobby", "save_providers", { ok: {} });

      let okCalled = false;
      const capturePromise = captureNextPush("lobby", "save_providers");
      saveProviders([{ name: "acme" }], () => {
        okCalled = true;
      });

      const captured = await capturePromise;
      assert.deepStrictEqual(captured, { providers: [{ name: "acme" }] });

      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
    });

    it("invokes onError when not connected to the lobby", async () => {
      const { saveProviders } = await import("./channels");
      let errorCalled = false;
      saveProviders(
        [],
        () => {},
        () => {
          errorCalled = true;
        },
      );
      assert.strictEqual(errorCalled, true);
    });

    it("is a no-op when not connected and no onError is provided", async () => {
      const { saveProviders } = await import("./channels");
      // Should not throw on the disconnected path.
      saveProviders([]);
    });

    it("forwards the server-side error payload to onError", async () => {
      const { saveProviders } = await import("./channels");
      setNextJoinResult("lobby", {
        autoInit: { agents: [], models: [], providers: [] },
      });
      joinLobby();

      await vi.waitFor(() => {
        return true;
      });

      setNextPushResult("lobby", "save_providers", {
        error: { reason: "forbidden" },
      });

      let captured = null;
      saveProviders(
        [],
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.notStrictEqual(captured, null);
      });
      assert.deepStrictEqual(captured, { reason: "forbidden" });
    });
  });

  describe("suggestSpaceName", () => {
    it("is a no-op when not connected to the lobby", () => {
      // `lobbyChannel` is null before `joinLobby`; the guard
      // returns without pushing.
      suggestSpaceName(() => {});
    });

    it("delivers the suggested name via onOk on success", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "suggest_space_name", {
        ok: { name: "clever-raven" },
      });

      let captured = null;
      suggestSpaceName((name) => {
        captured = name;
      });

      await vi.waitFor(() => {
        assert.strictEqual(captured, "clever-raven");
      });
    });

    it("ignores a payload without a name", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "suggest_space_name", { ok: {} });

      let captured = "not-called";
      suggestSpaceName((name) => {
        captured = name;
      });

      await vi.waitFor(() => {
        assert.strictEqual(captured, "not-called");
      });
    });
  });

  describe("archiveSpace and unarchiveSpace", () => {
    it("is a no-op when not connected to the lobby", () => {
      // `lobbyChannel` is null before `joinLobby`; the guard returns
      // without pushing.
      archiveSpace(
        1,
        () => {},
        () => {},
      );
      unarchiveSpace(
        1,
        () => {},
        () => {},
      );
    });

    it("forwards the archive_space ok payload to onOk", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "archive_space", { ok: {} });

      let captured = "not-called";
      archiveSpace(5, () => {
        captured = "called";
      });

      await vi.waitFor(() => {
        assert.strictEqual(captured, "called");
      });
    });

    it("forwards the unarchive_space error payload to onError", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "unarchive_space", {
        error: { reason: "forbidden" },
      });

      let captured = null;
      unarchiveSpace(
        5,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(captured.reason, "forbidden");
      });
    });

    it("is a no-op when unarchiveSpace succeeds without an onOk", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "unarchive_space", { ok: {} });

      unarchiveSpace(5);

      await vi.waitFor(() => {
        return true;
      });
    });
  });

  describe("unarchiveAgent", () => {
    it("is a no-op with an onError when not connected to the lobby", async () => {
      let captured = null;
      unarchiveAgent(
        "old",
        1,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.ok(captured);
        assert.match(captured.message, /not connected/i);
      });
    });

    it("forwards the unarchive_agent payload and ok reply to onOk", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "unarchive_agent", { ok: {} });

      const pushPromise = captureNextPush("lobby", "unarchive_agent");
      let captured = "not-called";
      unarchiveAgent("old-specialist", 5, () => {
        captured = "called";
      });

      const payload = await pushPromise;
      assert.deepStrictEqual(payload, { name: "old-specialist", space_id: 5 });

      await vi.waitFor(() => {
        assert.strictEqual(captured, "called");
      });
    });

    it("forwards the unarchive_agent error payload to onError", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "unarchive_agent", {
        error: { reason: "forbidden" },
      });

      let captured = null;
      unarchiveAgent(
        "old-specialist",
        5,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(captured.reason, "forbidden");
      });
    });
  });

  describe("archiveAgent", () => {
    it("is a no-op with an onError when not connected to the lobby", async () => {
      let captured = null;
      archiveAgent(
        "old",
        1,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.ok(captured);
        assert.match(captured.message, /not connected/i);
      });
    });

    it("forwards the archive_agent payload and ok reply to onOk", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "archive_agent", { ok: {} });

      const pushPromise = captureNextPush("lobby", "archive_agent");
      let captured = "not-called";
      archiveAgent("old-specialist", 5, () => {
        captured = "called";
      });

      const payload = await pushPromise;
      assert.deepStrictEqual(payload, { name: "old-specialist", space_id: 5 });

      await vi.waitFor(() => {
        assert.strictEqual(captured, "called");
      });
    });

    it("forwards the archive_agent error payload to onError", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "archive_agent", {
        error: { reason: "shared_read_only" },
      });

      let captured = null;
      archiveAgent(
        "old-specialist",
        5,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(captured.reason, "shared_read_only");
      });
    });
  });

  describe("cloneAgent", () => {
    it("is a no-op with an onError when not connected to the lobby", async () => {
      let captured = null;
      cloneAgent(
        "parent",
        1,
        3,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.ok(captured);
        assert.match(captured.message, /not connected/i);
      });
    });

    it("forwards the clone_agent payload and the new name to onOk", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "clone_agent", { ok: { name: "brave-copy" } });

      const pushPromise = captureNextPush("lobby", "clone_agent");
      let reply = null;
      cloneAgent("parent", 5, 42, (resp) => {
        reply = resp;
      });

      const payload = await pushPromise;
      // The index is the message the button was on: the server forks there.
      assert.deepStrictEqual(payload, {
        name: "parent",
        space_id: 5,
        index: 42,
      });

      await vi.waitFor(() => {
        assert.strictEqual(reply.name, "brave-copy");
      });
    });

    it("forwards the clone_agent error payload to onError", async () => {
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      setNextPushResult("lobby", "clone_agent", {
        error: { reason: "index_not_found" },
      });

      let captured = null;
      cloneAgent(
        "parent",
        5,
        999,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(captured.reason, "index_not_found");
      });
    });
  });

  describe("changeAgentModel", () => {
    it("invokes onError when not connected to lobby", async () => {
      const { changeAgentModel } = await import("./channels");
      let captured = null;
      changeAgentModel(
        "ghost-agent",
        1,
        { name: "gpt-4", provider: "openai" },
        () => {},
        (err) => {
          captured = err;
        },
      );
      assert.notStrictEqual(captured, null);
      assert.strictEqual(captured.message, "Not connected to lobby");
    });

    it("forwards the server-side error payload to onError", async () => {
      const { changeAgentModel } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();

      await vi.waitFor(() => {
        return true;
      });

      setNextPushResult("lobby", "change_model", {
        error: { reason: "invalid_model" },
      });

      let captured = null;
      changeAgentModel(
        "ghost-agent",
        1,
        { name: "gpt-4", provider: "openai" },
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.notStrictEqual(captured, null);
      });
      assert.deepStrictEqual(captured, { reason: "invalid_model" });
    });

    it("invokes onOk on a successful change", async () => {
      const { changeAgentModel } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();

      await vi.waitFor(() => {
        return true;
      });

      setNextPushResult("lobby", "change_model", { ok: {} });

      const capturePromise = captureNextPush("lobby", "change_model");
      let okCalled = false;
      changeAgentModel(
        "ghost-agent",
        1,
        { name: "gpt-4", provider: "openai" },
        () => {
          okCalled = true;
        },
        () => {},
      );

      const captured = await capturePromise;
      assert.deepStrictEqual(captured, {
        name: "ghost-agent",
        space_id: 1,
        model: { name: "gpt-4", provider: "openai", thinking_level: null },
      });
      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
    });
  });

  describe("editAgent", () => {
    it("pushes the model", async () => {
      const { editAgent } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      await vi.waitFor(() => true);

      const pushPromise = captureNextPush("lobby", "edit_agent");
      editAgent("ghost-agent", 1, {
        name: "gpt-4",
        provider: "openai",
        thinking_level: "high",
      });

      const payload = await pushPromise;
      // No `workspace_path`: a workspace is the *space's*, so the agent edit
      // neither takes nor sends one. `max_tool_calls` is omitted because
      // `undefined` means "not edited".
      assert.deepStrictEqual(payload, {
        name: "ghost-agent",
        space_id: 1,
        model: { name: "gpt-4", provider: "openai", thinking_level: "high" },
      });
    });

    it("sends the max tool calls override when given, null to clear it", async () => {
      const { editAgent } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      await vi.waitFor(() => true);

      const withOverride = captureNextPush("lobby", "edit_agent");
      editAgent("ghost-agent", 1, { name: "gpt-4" }, 12, () => {});

      assert.deepStrictEqual(await withOverride, {
        name: "ghost-agent",
        space_id: 1,
        model: { name: "gpt-4", provider: null, thinking_level: null },
        max_tool_calls: 12,
      });

      const cleared = captureNextPush("lobby", "edit_agent");
      editAgent("ghost-agent", 1, { name: "gpt-4" }, null, () => {});

      assert.deepStrictEqual((await cleared).max_tool_calls, null);
    });

    it("invokes onError when not connected to lobby", async () => {
      const { editAgent } = await import("./channels");
      let captured = null;
      editAgent(
        "ghost-agent",
        1,
        { name: "gpt-4" },
        undefined,
        () => {},
        (err) => {
          captured = err;
        },
      );
      assert.notStrictEqual(captured, null);
      assert.strictEqual(captured.message, "Not connected to lobby");
    });

    it("forwards the server-side error payload to onError", async () => {
      const { editAgent } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      await vi.waitFor(() => true);

      setNextPushResult("lobby", "edit_agent", {
        error: { reason: "invalid_model" },
      });
      let captured = null;
      editAgent(
        "ghost-agent",
        1,
        { name: "gpt-4", provider: "openai" },
        undefined,
        () => {},
        (err) => {
          captured = err;
        },
      );

      await vi.waitFor(() => {
        assert.notStrictEqual(captured, null);
      });
      assert.deepStrictEqual(captured, { reason: "invalid_model" });
    });

    it("invokes onOk on a successful edit", async () => {
      const { editAgent } = await import("./channels");
      setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
      joinLobby();
      await vi.waitFor(() => true);

      setNextPushResult("lobby", "edit_agent", { ok: {} });
      let okCalled = false;
      editAgent("ghost-agent", 1, { name: "gpt-4" }, undefined, () => {
        okCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
    });
  });

  describe("leaveLobby", () => {
    it("should leave the lobby channel", async () => {
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      leaveLobby();

      let errorCalled = false;
      createSpace(
        "gpt-4",
        1,
        () => {},
        (_err) => {
          errorCalled = true;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });
  });

  describe("joinAgent", () => {
    it("should set agent status to connecting in store before join completes", () => {
      joinAgent("agent-1", 1);
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"]?.status,
        "connecting",
      );
    });

    it("should store init payload - status, model, but not set lastIndex from messageCount", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "claude-3", provider: "anthropic" },
          messageCount: 5,
          status: "idle",
        },
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.status, "connected");
        assert.strictEqual(cache?.model?.name, "claude-3");
        // lastIndex is not set from messageCount, only from actual messages
        assert.strictEqual(cache?.lastIndex, -1);
      });
    });

    it("should trigger sync when server messageCount > cached lastIndex", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        messages: [{ index: 0, role: "user", content: "Hello" }],
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
          messages: [{ index: 0, role: "user", content: "Hello" }],
        },
      });

      setNextPushResult("agent:1:agent-1", "chat:sync", {
        ok: {
          messages: [
            { index: 0, role: "user", content: "Hello" },
            { index: 1, role: "assistant", content: "Response 1" },
            { index: 2, role: "user", content: "Question" },
            { index: 3, role: "assistant", content: "Response 2" },
          ],
          messageCount: 3,
        },
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.messages?.length,
          4,
        );
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.lastIndex,
          3,
        );
      });
    });

    it("incrementally syncs from the init handler when messageCount disagrees with the cache", async () => {
      // The init event arrives with messageCount=2 and 1 message
      // in the payload. The cache's single contiguous row (index
      // 0) is a safe watermark, so it is kept and only the delta
      // (from lastIndex 0) is requested rather than rebuilding
      // from -1.
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 2,
          status: "idle",
          messages: [{ index: 0, role: "user", content: "Hello" }],
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: 0 });

      // The index-0 row survives the incremental sync.
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.deepStrictEqual(
        cache.messages.map((m) => m.index),
        [0],
      );
    });

    it("should set agent status to error on join error, naming the config file when that is the refusal", async () => {
      // The store intentionally logs a console.error on join failure
      // for server-side observability. Silence the leak here; the
      // dedicated "should log console error on agent join failure"
      // test below asserts the error was emitted.
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      try {
        // A join can be refused with the same payload a push gets. A bare
        // reason is shown as-is; a workspace Nest cannot protect names the
        // offending file, because opening a chat for an agent that is not
        // running in a bad workspace is how most users meet that refusal.
        const cases = [
          { error: "agent_not_found", shown: "agent_not_found" },
          {
            error: {
              reason: "config_file_not_regular",
              path: "/ws/AGENTS.md",
              type: "symlink",
            },
            shown: /^\/ws\/AGENTS\.md is not a regular file\./,
          },
        ];

        for (const { error, shown } of cases) {
          resetMockSocket();
          useStore.getState()._reset();
          clearAgentChannels();

          setNextJoinResult("agent:1:agent-1", { error });
          joinAgent("agent-1", 1);

          await vi.waitFor(() => {
            const cache = useStore.getState().agentsCache["agent-1"];
            assert.strictEqual(cache?.status, "error");
            if (typeof shown === "string") {
              assert.strictEqual(cache?.error, shown);
            } else {
              assert.match(cache?.error ?? "", shown);
            }
          });
        }
      } finally {
        errorSpy.mockRestore();
      }
    });

    it("should log console error on agent join failure", async () => {
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setNextJoinResult("agent:1:agent-1", { error: "agent_not_found" });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(errorSpy.mock.calls.length > 0, true);
      });

      const errorMessage = errorSpy.mock.calls.find((call) =>
        call[0]?.includes("Agent agent-1 channel join error"),
      );
      assert.ok(errorMessage, "Expected console error for agent join failure");

      errorSpy.mockRestore();
    });

    it("should set agent status to error on join timeout", async () => {
      // The store intentionally logs a console.error on join timeout
      // so server-side observability surfaces the failure. Silence
      // the leak here; the dedicated "should log console error"
      // test below asserts the error was emitted.
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      try {
        setNextJoinResult("agent:1:agent-1", { timeout: true });
        joinAgent("agent-1", 1);

        await vi.waitFor(() => {
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"]?.status,
            "error",
          );
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"]?.error,
            "Connection timed out",
          );
        });
      } finally {
        errorSpy.mockRestore();
      }
    });

    it("should log console error on agent join timeout", async () => {
      const errorSpy = vi.spyOn(console, "error").mockImplementation(() => {});
      setNextJoinResult("agent:1:agent-1", { timeout: true });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(errorSpy.mock.calls.length > 0, true);
      });

      const errorMessage = errorSpy.mock.calls.find((call) =>
        call[0]?.includes("Agent agent-1 channel join timeout"),
      );
      assert.ok(errorMessage, "Expected console error for agent join timeout");

      errorSpy.mockRestore();
    });

    it("should handle rejoin - send chat:status and update from response", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.model?.name,
          "gpt-4",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: {
          model: { name: "claude-3", provider: "anthropic" },
          messageCount: 0,
          owedReplies: ["alice"],
        },
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.model?.name, "claude-3");
        // The reply carries the debt too, so a rejoin cannot leave a
        // stale list behind.
        assert.deepStrictEqual(cache?.owedReplies, ["alice"]);
      });
    });

    it("updates the archive boundary from the rejoin (chat:status) reply", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
          lastCompactionIndex: -1,
          compactionCount: 0,
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // A compaction was missed while disconnected: the status reply
      // carries the new boundary, so the stale projections are dropped
      // and the marker re-fetched.
      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: {
          model: { name: "gpt-4" },
          messageCount: 0,
          lastCompactionIndex: 7,
          compactionCount: 1,
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.lastCompactionIndex, 7);
        assert.strictEqual(cache.compactionCount, 1);
      });
    });

    it("triggers a chat:sync from the rejoin (chat:status) handler when messageCount > cached messages length", async () => {
      // Re-join path: `joinAgent` re-uses the existing
      // channel and sends `chat:status`. The response
      // payload's `messageCount` is checked against the
      // current cache; if the server has more messages,
      // the new requestSync is fired.
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Now simulate a rejoin where the server reports
      // more messages than the client has cached. The
      // rejoin handler's check fires requestSync.
      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: {
          model: { name: "gpt-4" },
          messageCount: 5,
        },
      });
      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      // Sync uses cache.lastIndex (-1) as the lower bound
      // since the cache has no messages yet.
      assert.deepStrictEqual(pushPayload, { lastIndex: -1 });
    });

    it("full-syncs from the rejoin (chat:status) handler when the cache is ahead of the server", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Seed a phantom row the DB never committed (a broadcast that
      // raced a failed/killed persist) so the client is a message
      // ahead of the server.
      useStore.getState().syncAgentMessages("agent-1", {
        messages: [
          { index: 0, role: "user", content: "Hello" },
          { index: 1, role: "assistant", content: "phantom" },
        ],
      });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        2,
      );

      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: { model: { name: "gpt-4" }, messageCount: 1 },
      });
      setNextPushResult("agent:1:agent-1", "chat:sync", {
        ok: { messages: [{ index: 0, role: "user", content: "Hello" }] },
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.messages.length, 1);
        assert.strictEqual(cache.messages[0].content, "Hello");
      });
    });

    it("fetches the compaction marker for an agent with a boundary at join", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
          lastCompactionIndex: 4,
          compactionCount: 2,
        },
      });

      const historyPush = captureNextPush("agent:1:agent-1", "chat:history");
      joinAgent("agent-1", 1);

      const payload = await historyPush;
      assert.deepStrictEqual(payload, { role: "compaction", limit: 1 });
    });

    it("does not fetch the archive for a never-compacted agent", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
          lastCompactionIndex: -1,
          compactionCount: 0,
        },
      });

      joinAgent("agent-1", 1);
      // The channel is in the map synchronously after `joinAgent`, and the
      // init handler runs on a timer, so spying here catches every push the
      // join makes — `push` is synchronous, so a fetch the handler decided
      // on is already recorded by the time the handler returns.
      const pushSpy = vi.spyOn(agentChannels.get("agent-1"), "push");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // The init handler is synchronous end to end, so observing the state
      // it set means it returned — including `loadArchiveProjections`, whose
      // never-compacted guard is what keeps `chat:history` off the wire.
      assert.strictEqual(
        pushSpy.mock.calls.some(([event]) => event === "chat:history"),
        false,
        "a never-compacted agent must not fetch its archive at join",
      );

      pushSpy.mockRestore();
    });
  });

  describe("agent cache reuse on rejoin", () => {
    // The message list is immutable, so switching back to an agent
    // should only fetch the rows appended while we were away, not
    // resync the whole list from -1.

    const contiguous = (count) =>
      Array.from({ length: count }, (_, index) => ({
        index,
        role: index % 2 === 0 ? "user" : "assistant",
        content: `message ${index}`,
      }));

    it("rejoins with an incremental chat:sync from the cached lastIndex", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 4,
          status: "idle",
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: 2 });

      // The cached rows survive: the sync only fetched the delta.
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.deepStrictEqual(
        cache.messages.map((m) => m.index),
        [0, 1, 2],
      );
    });

    it("rejoins with an incremental chat:sync from the chat:status path", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: { model: { name: "gpt-4" }, messageCount: 4 },
      });
      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: 2 });

      const cache = useStore.getState().agentsCache["agent-1"];
      assert.deepStrictEqual(
        cache.messages.map((m) => m.index),
        [0, 1, 2],
      );
    });

    it("does not push chat:sync when the rejoin count matches the cache", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
        },
      });

      joinAgent("agent-1", 1);
      // The channel is in the map synchronously after `joinAgent`, and
      // the init handler runs on a timer, so spying here catches any
      // push the reconcile makes.
      const pushSpy = vi.spyOn(agentChannels.get("agent-1"), "push");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      assert.strictEqual(
        pushSpy.mock.calls.some(([event]) => event === "chat:sync"),
        false,
        "a matching messageCount must not trigger chat:sync",
      );

      // The matching cache is left untouched.
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.deepStrictEqual(
        cache.messages.map((m) => m.index),
        [0, 1, 2],
      );

      pushSpy.mockRestore();
    });

    it("leaves the cache alone when the rejoin payload omits messageCount", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // A status reply with no messageCount can't be reconciled, so the
      // cache is kept and no sync is requested. The new model is the
      // marker that the reply's handler has run.
      setNextPushResult("agent:1:agent-1", "chat:status", {
        ok: { model: { name: "claude-3" } },
      });
      const pushSpy = vi.spyOn(agentChannels.get("agent-1"), "push");
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.model?.name,
          "claude-3",
        );
      });

      assert.strictEqual(
        pushSpy.mock.calls.some(([event]) => event === "chat:sync"),
        false,
        "a payload without messageCount must not trigger chat:sync",
      );
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.deepStrictEqual(
        cache.messages.map((m) => m.index),
        [0, 1, 2],
      );

      pushSpy.mockRestore();
    });

    it("full-syncs when the cached rows are non-contiguous", async () => {
      // A hole in the cached indices means `lastIndex` is not a safe
      // watermark (a lastIndex-based sync would never fill the hole),
      // so the cache is dropped and rebuilt from -1.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 2,
        messages: [
          { index: 0, role: "user", content: "A" },
          { index: 2, role: "assistant", content: "C" },
        ],
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: -1 });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        0,
      );
    });

    it("full-syncs when a compaction archived the cached rows while away", async () => {
      // The count happens to match, but the new boundary sits above
      // every cached row: the cache is a stale pre-compaction list.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
          lastCompactionIndex: 5,
          compactionCount: 1,
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: -1 });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        0,
      );
    });

    it("full-syncs when a compaction boundary lands exactly on the cached tail", async () => {
      // The boundary equals the cached lastIndex (2), so every cached
      // row was archived even though the count still matches.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: contiguous(3),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 3,
          status: "idle",
          lastCompactionIndex: 2,
          compactionCount: 1,
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: -1 });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        0,
      );
    });

    it("full-syncs when a compaction boundary sits below a drifted cached tail", async () => {
      // The count matches and the new boundary (3) is below the cached
      // lastIndex (4), so the `>=` guard alone misses it. The boundary
      // also differs from the one the cache was built around (-1), so
      // the cache is stale and must be rebuilt from -1.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 5,
        messages: contiguous(5),
      });

      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 5,
          status: "idle",
          lastCompactionIndex: 3,
          compactionCount: 1,
        },
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");
      joinAgent("agent-1", 1);

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: -1 });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        0,
      );
    });
  });

  describe("defensive error paths", () => {
    // Branch coverage: the `!lobbyChannel` early-return
    // branches in `createSpace`, the
    // `compactionLoopOk` error receive, and the
    // `joinLobby` idempotent path are defensive paths
    // that only fire when the lobby is disconnected, the
    // server returns an error, or the lobby is re-joined.
    // They're straightforward to exercise but the
    // existing tests never hit them.

    it("createSpace returns an error when the lobby isn't connected", () => {
      let errorCalled = false;
      let errorMessage = null;
      createSpace(
        { name: "gpt-4" },
        null,
        () => {},
        (err) => {
          errorCalled = true;
          errorMessage = err.message;
        },
      );
      assert.strictEqual(errorCalled, true);
      assert.strictEqual(errorMessage, "Not connected to lobby");
    });

    it("compactionLoopOk surfaces server errors via the onError callback", async () => {
      // The push is configured to return an error in the
      // receive("error", ...) callback. Verify the
      // onError path is wired correctly.
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:loop-detected-ok", {
        error: { reason: "not_in_loop" },
      });

      let errorCalled = false;
      let errorReason = null;
      compactionLoopOk("agent-1", (err) => {
        errorCalled = true;
        errorReason = err?.reason;
      });

      // The reply lands on a later tick, so wait for the callback having
      // fired — that event, not a clock, is what the assertion is about.
      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
      assert.strictEqual(errorReason, "not_in_loop");
    });

    it("compactionLoopOk is a no-op when no onError is provided", async () => {
      // Cover the `if (onError)` short-circuit inside the
      // error receive. Without a callback the inner
      // `onError(...)` call is skipped — important since
      // v8 instrument counts both branches.
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:loop-detected-ok", {
        error: { reason: "not_in_loop" },
      });

      // Should not throw on the onError-less receive. There is nothing to
      // assert once that receive lands: a callback that is not called writes
      // nowhere, so no store or mock observable distinguishes "handled, with
      // no callback" from "never delivered". The property this test can carry
      // is the synchronous one — the call is safe with no callback — plus the
      // `if (onError)` false branch the mock's error reply exercises.
      compactionLoopOk("agent-1");
    });

    it("joinLobby is idempotent — calling it twice with the lobby already connected calls onOk immediately", () => {
      // Pre-populate the lobby channel by setting a join
      // result and calling once.
      setNextJoinResult("lobby", {
        autoInit: {
          agents: [],
          models: [],
        },
      });
      joinLobby(() => {});

      // The second call hits the idempotent branch: if the
      // lobby channel is set, onOk is called immediately.
      // The lobbyChannel is set synchronously inside
      // joinLobby (the first call assigns it before
      // returning). The mock's join() returns a
      // joinReceiver whose handshake runs on a setTimeout,
      // but that's async — the second call sees
      // lobbyChannel set synchronously.
      let secondCalled = false;
      joinLobby(() => {
        secondCalled = true;
      });
      assert.strictEqual(secondCalled, true);
    });
  });

  describe("agent chat:delta events", () => {
    it("should append delta content to partial message", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "Hello",
        charsStart: 0,
        charsEnd: 5,
      });

      await vi.waitFor(() => {
        const partial = useStore.getState().agentsCache["agent-1"]?.partial;
        const text = (partial?.parts ?? [])
          .filter((p) => p.kind === "text")
          .map((p) => p.text || "")
          .join("");
        assert.strictEqual(text, "Hello");
      });
    });

    it("should accumulate multiple deltas", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "Hel",
        charsStart: 0,
        charsEnd: 3,
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore
            .getState()
            .agentsCache["agent-1"].partial?.parts?.filter(
              (p) => p.kind === "text",
            )
            .map((p) => p.text || "")
            .join(""),
          "Hel",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "lo",
        charsStart: 3,
        charsEnd: 5,
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore
            .getState()
            .agentsCache["agent-1"].partial?.parts?.filter(
              (p) => p.kind === "text",
            )
            .map((p) => p.text || "")
            .join(""),
          "Hello",
        );
      });
    });

    it("should reset partial when delta index changes", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
      });
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 1,
        content: "Old content",
      };

      joinAgent("agent-1", 1);

      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 3,
        content: "New",
        charsStart: 0,
        charsEnd: 3,
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.partial?.index,
          3,
        );
        assert.strictEqual(
          useStore
            .getState()
            .agentsCache["agent-1"].partial?.parts?.filter(
              (p) => p.kind === "text",
            )
            .map((p) => p.text || "")
            .join(""),
          "New",
        );
      });
    });

    it("should set waitingForResponse to false on first delta", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      useStore.getState().agentsCache["agent-1"].waitingForResponse = true;

      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "Hello",
        charsStart: 0,
        charsEnd: 5,
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.waitingForResponse,
          false,
        );
      });
    });

    it("should detect gap and return needsSync when charsStart > charsReceived", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Set up a partial that's received up to 3 chars
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 0,
        role: "assistant",
        content: "Hel",
        charsReceived: 3,
      };

      // Send delta that starts at 5 (gap from 3-5)
      const result = useStore.getState().addChatDelta("agent-1", {
        index: 0,
        content: "lo!",
        charsStart: 5,
        charsEnd: 8,
      });

      assert.deepStrictEqual(result, { applied: false, needsSync: true });
      // Content should not have changed
      assert.strictEqual(
        useStore
          .getState()
          .agentsCache["agent-1"].partial?.parts?.filter(
            (p) => p.kind === "text",
          )
          .map((p) => p.text || "")
          .join(""),
        "Hel",
      );
    });

    it("should handle overlap by slicing correctly", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Set up a partial that's received up to 3 chars
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 0,
        role: "assistant",
        content: "Hel",
        charsReceived: 3,
      };

      // Send overlapping delta: charsStart=2, content="llo" (overlap is 1 char "l")
      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "llo",
        charsStart: 2,
        charsEnd: 5,
      });

      await vi.waitFor(() => {
        // Should have sliced to just "lo" and appended
        assert.strictEqual(
          useStore
            .getState()
            .agentsCache["agent-1"].partial?.parts?.filter(
              (p) => p.kind === "text",
            )
            .map((p) => p.text || "")
            .join(""),
          "Hello",
        );
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.partial?.charsReceived,
          5,
        );
      });
    });

    it("should detect overlap mismatch and continue with server data", async () => {
      // The store intentionally warns on overlap mismatch so the
      // server-side logs surface data corruption. Silence the warn
      // here since this test deliberately exercises that path and
      // asserts the mismatch via the return value.
      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});

      try {
        joinAgent("agent-1", 1);

        await vi.waitFor(() => {
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"]?.status,
            "connected",
          );
        });

        // Set up a partial that's received up to 3 chars: "Hel"
        useStore.getState().agentsCache["agent-1"].partial = {
          index: 0,
          role: "assistant",
          content: "Hel",
          charsReceived: 3,
        };

        // Send overlapping delta with mismatch: charsStart=2, content="xyz" (overlap is 1 char)
        // Expected overlap is "l", actual is "z"
        const result = useStore.getState().addChatDelta("agent-1", {
          index: 0,
          content: "xyz",
          charsStart: 2,
          charsEnd: 5,
        });

        // Should have mismatch flag
        assert.strictEqual(result.overlapMismatch, true);
        // But still applied the new content (sliced to "yz")
        assert.strictEqual(result.applied, true);
        assert.strictEqual(
          useStore
            .getState()
            .agentsCache["agent-1"].partial?.parts?.filter(
              (p) => p.kind === "text",
            )
            .map((p) => p.text || "")
            .join(""),
          "Helyz",
        );
      } finally {
        warnSpy.mockRestore();
      }
    });

    it("should not apply delta when overlap consumes entire content", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Set up a partial that's received up to 5 chars: "Hello"
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 0,
        role: "assistant",
        content: "Hello",
        charsReceived: 5,
      };

      // Send delta that's entirely in the past: charsStart=3, content="lo" (overlap=2)
      const result = useStore.getState().addChatDelta("agent-1", {
        index: 0,
        content: "lo",
        charsStart: 3,
        charsEnd: 5,
      });

      // Should not have applied anything new
      assert.strictEqual(result.applied, false);
      assert.strictEqual(
        useStore
          .getState()
          .agentsCache["agent-1"].partial?.parts?.filter(
            (p) => p.kind === "text",
          )
          .map((p) => p.text || "")
          .join(""),
        "Hello",
      );
    });
  });

  describe("agent chat:message events", () => {
    it("should add complete message to messages array", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 0,
        role: "user",
        content: "Hello",
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.messages?.length,
          1,
        );
      });
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"]?.messages[0]?.content,
        "Hello",
      );
    });

    it("should clear partial when message index matches", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
      });
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 3,
        content: "Streaming",
      };

      joinAgent("agent-1", 1);

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 3,
        role: "assistant",
        content: "Complete",
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.partial,
          null,
        );
      });
    });

    it("should update lastIndex to message index", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 5,
        role: "user",
        content: "Test",
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.lastIndex,
          5,
        );
      });
    });

    it("should not duplicate messages with same index", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 0,
        role: "user",
        content: "First",
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.messages?.length,
          1,
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 0,
        role: "user",
        content: "Duplicate",
      });

      // The length alone cannot be the barrier: it is already 1, and it stays
      // 1 if the duplicate is never delivered at all. A same-index frame is
      // merged into the row it matches, so the row's content becoming the
      // duplicate's is the store update only a handled duplicate produces.
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.messages?.[0]?.content,
          "Duplicate",
        );
      });

      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"]?.messages?.length,
        1,
      );
    });
  });

  describe("agent chat:error events", () => {
    it("should handle chat:error event - set status, error, clear partial, and stop waiting", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
      });
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 0,
        content: "Streaming",
      };
      useStore.getState().agentsCache["agent-1"].waitingForResponse = true;

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:error", {
        content: "Model unavailable",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.status, "error");
        assert.strictEqual(cache?.error, "Model unavailable");
        assert.strictEqual(cache?.partial, null);
        assert.strictEqual(cache?.waitingForResponse, false);
      });
    });

    it("routes compactionError to setCompactionError (not setAgentError)", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
      });

      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // The compaction_handler broadcasts `chat:error` with
      // `compactionError: true` to distinguish from chat-task
      // failures. The frontend routes to setCompactionError,
      // which sets `cache.compactionError` without flipping the
      // connection-level status to "error".
      simulateServerEvent("agent:1:agent-1", "chat:error", {
        index: null,
        content: "Compaction failed: LLM returned empty summary.",
        compactionError: true,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(
          cache?.compactionError,
          "Compaction failed: LLM returned empty summary.",
        );
        assert.strictEqual(cache?.status, "connected");
      });
    });

    it("keeps a turnError off the connection status and keeps the Stop button up", async () => {
      // Issue #237: a provider failure is a *turn* problem. `setAgentError`
      // would flip `status` to "error" — disabling the composer for a
      // connection that is fine — and clearing `waitingForResponse` would hide
      // the Stop button during the backoff, which is how a user abandons a long
      // retry cycle.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      useStore.getState().setAgentState("agent-1", "streaming");
      useStore.getState().setWaitingForResponse("agent-1", true);

      simulateServerEvent("agent:1:agent-1", "chat:error", {
        index: null,
        content: "Error: HTTP 503: overloaded",
        turnError: true,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        // The failed attempt's text is dropped (the request is re-sent as it
        // was) — but the failure itself is *not* stored here: it rides the
        // status payload, so there is one source for the banner's text.
        assert.strictEqual(cache?.partial, null);
        assert.strictEqual(cache?.status, "connected");
        assert.strictEqual(cache?.error, null);
        assert.strictEqual(cache?.waitingForResponse, true);
      });
    });
  });

  describe("agent chat:status events", () => {
    it("should handle chat:status event - update agentState", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "streaming",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "streaming");
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "executing_tools",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "executing_tools");
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "idle",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "idle");
      });
    });

    it("carries the provider failure and the retry counters, and drops them when they clear", async () => {
      // The three fields the jammed/retrying banner reads (issue #237). They
      // ride the status payload, so a client that reloads while the agent is
      // jammed still renders the failure and its buttons — and `retrying` is
      // still the same turn, so the Stop button stays.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "retrying",
        lastError: {
          message: "boom",
          source: "Machine.Retry.error/3",
          attempt: 1,
        },
        retryAttempt: 1,
        retryMax: 3,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "retrying");
        assert.strictEqual(cache?.lastError?.message, "boom");
        assert.strictEqual(cache?.retryAttempt, 1);
        assert.strictEqual(cache?.waitingForResponse, true);
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "llm_failed",
        lastError: {
          message: "boom",
          source: "Machine.Retry.error/3",
          attempt: 4,
        },
        retryAttempt: 4,
        retryMax: 3,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "llm_failed");
        assert.strictEqual(cache?.retryAttempt, 4);
        // The turn is over: the banner's own Retry/Dismiss take over.
        assert.strictEqual(cache?.waitingForResponse, false);
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "idle",
        lastError: null,
        retryAttempt: null,
        retryMax: 3,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.lastError, null);
        assert.strictEqual(cache?.retryAttempt, null);
      });
    });

    it("forwards pendingMessageCount and owedReplies from chat:status so a missed inbox push does not stale the panel", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "streaming",
        pendingMessageCount: 2,
        owedReplies: ["alice", "carol"],
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "streaming");
        assert.strictEqual(cache?.pendingMessageCount, 2);
        assert.deepStrictEqual(cache?.owedReplies, ["alice", "carol"]);
      });
    });

    it("resets and full-syncs the cache when chat:status reports needs_repair", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 1,
        status: "idle",
        messages: [{ index: 0, role: "user", content: "Hello" }],
      });

      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // The persisted sequence failed validation. An incremental sync
      // keyed on a stale lastIndex can't see a repaired row, so the
      // cache is dropped and rebuilt from -1.
      setNextPushResult("agent:1:agent-1", "chat:sync", {
        ok: {
          messages: [
            { index: 0, role: "user", content: "Hello" },
            { index: 1, role: "assistant", content: "tool_use" },
          ],
        },
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "needs_repair",
        sequenceViolations: [{ rule: "no_trailing_orphan" }],
        repairCommand: "mix nest.repair_messages --space s",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "needs_repair");
        assert.strictEqual(
          cache?.repairCommand,
          "mix nest.repair_messages --space s",
        );
        assert.deepStrictEqual(cache?.sequenceViolations, [
          { rule: "no_trailing_orphan" },
        ]);
      });
    });

    it("should forward contextLimit, currentMode, and usage from chat:status payload", async () => {
      // The chat:status push from the BEAM may carry extra fields
      // (contextLimit, contextLimitSource, currentMode, usage) that
      // the chat:status handler must forward into the agent cache
      // via setAgentState's extra-arg path. This test exercises
      // all four conditional branches in one push.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "idle",
        contextLimit: 200000,
        contextLimitSource: "auto",
        currentMode: "build",
        usage: { promptTokens: 12, completionTokens: 34 },
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.contextLimit, 200000);
        assert.strictEqual(cache?.contextLimitSource, "auto");
        assert.strictEqual(cache?.currentMode, "build");
        assert.deepStrictEqual(cache?.usage, {
          promptTokens: 12,
          completionTokens: 34,
        });
      });
    });

    it("should forward parentId, parentName, depth, descendantUsage, and totalUsage from chat:status", async () => {
      // The remaining extra-arg branches (parentId, parentName,
      // depth, descendantUsage, totalUsage) are reserved for
      // delegated sub-agents and the parent's usage totals.
      // Each is forwarded into the cache via setAgentState's
      // extra-arg path. This test exercises the matching five
      // conditional branches in one push.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "idle",
        parentId: "parent-1",
        parentName: "delegating-parent",
        depth: 1,
        descendantUsage: { promptTokens: 100, completionTokens: 50 },
        totalUsage: { promptTokens: 200, completionTokens: 75 },
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.parentId, "parent-1");
        assert.strictEqual(cache?.parentName, "delegating-parent");
        assert.strictEqual(cache?.depth, 1);
        assert.deepStrictEqual(cache?.descendantUsage, {
          promptTokens: 100,
          completionTokens: 50,
        });
        assert.deepStrictEqual(cache?.totalUsage, {
          promptTokens: 200,
          completionTokens: 75,
        });
      });
    });

    it("should clear waitingForResponse on chat:status: idle (thinking-only response)", async () => {
      // The LLM completed but no `chat:delta` events were applied
      // (e.g. a thinking-only response where `forward_thinking_delta/3`
      // doesn't broadcast a `chat:delta`). The optimistic
      // `waitingForResponse` flag would otherwise stay stuck. The
      // `chat:status: idle` push is the explicit "LLM is done" signal
      // and is the right place to clear it.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Simulate the user sending a message — this is what flips
      // `waitingForResponse` to `true` (the channel push's `ok`
      // callback in `sendMessage`).
      useStore.getState().setWaitingForResponse("agent-1", true);

      // Streaming starts (no deltas ever arrive — thinking-only).
      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "streaming",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "streaming");
        // `waitingForResponse` is still true — no deltas have
        // reset it.
        assert.strictEqual(cache?.waitingForResponse, true);
      });

      // LLM completes. The `chat:status: idle` push is the
      // explicit signal that the response is done; reset
      // `waitingForResponse` so the typing indicator clears.
      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "idle",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "idle");
        assert.strictEqual(cache?.waitingForResponse, false);
      });
    });

    it("should NOT clear waitingForResponse on chat:status: streaming (LLM still in flight)", async () => {
      // Mid-stream: the LLM is still working, the indicator
      // should stay visible. `waitingForResponse` stays true.
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      useStore.getState().setWaitingForResponse("agent-1", true);

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "streaming",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "streaming");
        assert.strictEqual(cache?.waitingForResponse, true);
      });
    });

    it("should NOT clear waitingForResponse on chat:status: executing_tools (mid-tool-loop)", async () => {
      // Mid-tool-loop: a tool call arrived, the LLM will be
      // called again after the tool executes. The indicator
      // should stay visible (showing "Executing tools" — the
      // chip's label — until the final LLM response completes).
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      useStore.getState().setWaitingForResponse("agent-1", true);

      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "executing_tools",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.agentState, "executing_tools");
        assert.strictEqual(cache?.waitingForResponse, true);
      });
    });
  });

  describe("agent chat:compaction events", () => {
    it("stores the marker boundary, drops stale projections, and refetches the marker", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
        lastCompactionIndex: 2,
        compactionCount: 1,
      });
      useStore
        .getState()
        .setAgentHistorySlice("agent-1", [
          { index: 0, role: "user", content: "old", apiLogs: [] },
        ]);

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // The broadcast carries the marker only; the client refetches the
      // marker projection over chat:history.
      const marker = {
        index: 5,
        role: "compaction",
        archivedCount: 3,
        compactionCount: 2,
        apiLogs: [],
      };
      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: { messages: [marker] },
      });
      simulateServerEvent("agent:1:agent-1", "chat:compaction", { marker });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.lastCompactionIndex, 5);
        assert.strictEqual(cache?.compactionCount, 2);
        // The stale slice is dropped; the lazy refetch lands the marker.
        assert.deepStrictEqual(cache?.history, []);
        assert.strictEqual(cache?.lastCompactionMarker?.index, 5);
      });
    });

    it("fires the projection refetches when a compaction arrives", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const historyPush = captureNextPush("agent:1:agent-1", "chat:history");
      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 5, role: "compaction", archivedCount: 3 },
      });

      const payload = await historyPush;
      assert.deepStrictEqual(payload, { role: "compaction", limit: 1 });
    });
  });

  describe("chat:history lazy fetch", () => {
    async function joinAndWait() {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
    }

    it("merges the latest marker and the user prompts into their projections", async () => {
      await joinAndWait();

      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: {
          messages: [
            {
              index: 9,
              role: "compaction",
              archivedCount: 9,
              compactionCount: 3,
            },
          ],
        },
      });
      requestHistory("agent-1", { role: "compaction", limit: 1 });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].lastCompactionMarker
            ?.index,
          9,
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: {
          messages: [
            { index: 1, role: "user", content: "first" },
            { index: 5, role: "user", content: "second" },
          ],
        },
      });
      requestHistory("agent-1", { role: "user", limit: 20 });

      await vi.waitFor(() => {
        const prompts =
          useStore.getState().agentsCache["agent-1"].historyPrompts;
        assert.deepStrictEqual(
          prompts.map((m) => m.content),
          ["first", "second"],
        );
      });
    });

    it("merges a page into the archive slice and pages older with before", async () => {
      await joinAndWait();

      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: {
          messages: [
            { index: 3, role: "user", content: "c" },
            { index: 4, role: "assistant", content: "d" },
          ],
        },
      });
      requestHistory("agent-1");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].history.length,
          2,
        );
      });

      const olderPush = captureNextPush("agent:1:agent-1", "chat:history");
      requestHistory("agent-1", { before: 3 });
      assert.deepStrictEqual(await olderPush, { before: 3 });

      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: {
          messages: [
            { index: 0, role: "system", content: "s" },
            { index: 1, role: "user", content: "a" },
          ],
        },
      });
      requestHistory("agent-1", { before: 3 });

      await vi.waitFor(() => {
        const history = useStore.getState().agentsCache["agent-1"].history;
        assert.deepStrictEqual(
          history.map((m) => m.index),
          [0, 1, 3, 4],
        );
      });
    });

    it("records an error when the full-slice fetch fails, cleared by a successful retry", async () => {
      await joinAndWait();

      setNextPushResult("agent:1:agent-1", "chat:history", {
        error: { reason: "invalid_role" },
      });
      requestHistory("agent-1");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].historyError,
          "invalid_role",
        );
      });

      // A retry that succeeds clears the error and lands the page.
      setNextPushResult("agent:1:agent-1", "chat:history", {
        ok: { messages: [{ index: 0, role: "user", content: "a" }] },
      });
      requestHistory("agent-1");

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.historyError, null);
        assert.strictEqual(cache.history.length, 1);
      });
    });

    it("is a no-op when the channel is not connected", () => {
      // No joinAgent: there is no channel to push on.
      requestHistory("agent-1");
      requestHistory("agent-1", { role: "user", limit: 20 });
      assert.strictEqual(useStore.getState().agentsCache["agent-1"], undefined);
    });
  });

  describe("agent chat:notification events", () => {
    it("stores the notification without disturbing the connection status or the reply debt", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // The agent is mid-turn and owes a reply. A runtime notification is
      // unrelated to both facts, so it must disturb neither.
      simulateServerEvent("agent:1:agent-1", "chat:status", {
        status: "streaming",
        owedReplies: ["alice"],
      });

      await vi.waitFor(() => {
        assert.deepStrictEqual(
          useStore.getState().agentsCache["agent-1"]?.owedReplies,
          ["alice"],
        );
      });

      simulateServerEvent("agent:1:agent-1", "chat:notification", {
        type: "max_iterations",
        message: "Max tool iterations reached",
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache?.notification?.type, "max_iterations");
        assert.strictEqual(
          cache?.notification?.message,
          "Max tool iterations reached",
        );
        // Status stays connected (not error), and the debt still stands.
        assert.strictEqual(cache?.status, "connected");
        assert.deepStrictEqual(cache?.owedReplies, ["alice"]);
      });
    });
  });

  describe("agent shell jobs", () => {
    async function connectedAgent() {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
    }

    it("shell:jobs replaces the agent's job list", async () => {
      await connectedAgent();

      simulateServerEvent("agent:1:agent-1", "shell:jobs", {
        jobs: [{ id: "job-1", command: "sleep 30", status: "running" }],
      });

      await vi.waitFor(() => {
        const jobs = useStore.getState().agentsCache["agent-1"]?.jobs;
        assert.strictEqual(jobs.length, 1);
        assert.strictEqual(jobs[0].id, "job-1");
      });
    });

    it("killShellJob pushes shell:kill with the id and resolves", async () => {
      await connectedAgent();
      const capture = captureNextPush("agent:1:agent-1", "shell:kill");

      await killShellJob("agent-1", "job-7");

      const payload = await capture;
      assert.deepStrictEqual(payload, { id: "job-7" });
    });

    it("killShellJob rejects and still calls the optional onError", async () => {
      await connectedAgent();
      setNextPushResult("agent:1:agent-1", "shell:kill", {
        error: { reason: "job_not_found" },
      });

      let errorReason = null;

      await assert.rejects(
        () =>
          killShellJob("agent-1", "job-7", (err) => {
            errorReason = err?.reason;
          }),
        (err) => err.reason === "job_not_found",
      );

      assert.strictEqual(errorReason, "job_not_found");
    });

    it("killShellJob rejects when not connected", async () => {
      let message = null;

      await assert.rejects(
        () =>
          killShellJob("missing-agent", "job-1", (err) => {
            message = err.message;
          }),
        /Not connected to agent/,
      );

      assert.strictEqual(message, "Not connected to agent");
    });

    it("refreshShellJobs updates the store from shell:list", async () => {
      await connectedAgent();
      setNextPushResult("agent:1:agent-1", "shell:list", {
        ok: { jobs: [{ id: "job-3", status: "running" }] },
      });

      const jobs = await refreshShellJobs("agent-1");
      assert.strictEqual(jobs.length, 1);
      assert.strictEqual(jobs[0].id, "job-3");
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].jobs[0].id,
        "job-3",
      );
    });

    it("refreshShellJobs rejects on server error and when disconnected", async () => {
      await connectedAgent();
      setNextPushResult("agent:1:agent-1", "shell:list", {
        error: { reason: "boom" },
      });

      await assert.rejects(
        () => refreshShellJobs("agent-1"),
        (err) => err.reason === "boom",
      );

      await assert.rejects(
        () => refreshShellJobs("missing-agent"),
        /Not connected to agent/,
      );
    });

    it("fetchShellLog resolves with the log content", async () => {
      await connectedAgent();
      setNextPushResult("agent:1:agent-1", "shell:log", {
        ok: { content: "hello log\n" },
      });

      const content = await fetchShellLog("agent-1", "job-1");
      assert.strictEqual(content, "hello log\n");
    });

    it("fetchShellLog rejects on server error and when disconnected", async () => {
      await connectedAgent();
      setNextPushResult("agent:1:agent-1", "shell:log", {
        error: { reason: "job_not_found" },
      });

      await assert.rejects(
        () => fetchShellLog("agent-1", "job-1"),
        (err) => err.reason === "job_not_found",
      );

      await assert.rejects(
        () => fetchShellLog("missing-agent", "job-1"),
        /Not connected to agent/,
      );
    });
  });

  describe("leaveAgent", () => {
    it("should disconnect agent and remove channel reference", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      leaveAgent("agent-1");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "disconnected",
        );
      });

      let errorCalled = false;
      createSpace(
        "gpt-4",
        1,
        () => {},
        (_err) => {
          errorCalled = true;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });
  });

  describe("sendMessage", () => {
    it("should call onError when not connected to agent", async () => {
      let errorCalled = false;
      sendMessage("agent-1", "Hello", undefined, (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should handle successful message send - add user message, set partial, and waiting", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:message", { ok: {} });

      sendMessage("agent-1", "Hello");

      const cache = useStore.getState().agentsCache["agent-1"];
      assert.strictEqual(cache.messages.length, 1);
      assert.strictEqual(cache.messages[0].role, "user");
      assert.strictEqual(cache.messages[0].content, "Hello");
      assert.strictEqual(cache.partial?.index, 1);
      assert.strictEqual(cache.partial?.role, "assistant");

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.waitingForResponse,
          true,
        );
      });
    });

    it("should handle message send error - retract the optimistic echo, clear partial, and call onError", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:message", {
        error: { reason: "rate_limited" },
      });

      let errorCalled = false;
      sendMessage("agent-1", "Hello", undefined, (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        // The rejected send never reaches the transcript, so its
        // optimistic row and fabricated placeholders are gone: the user
        // sees the error banner, not a phantom bubble.
        assert.deepStrictEqual(cache?.messages, []);
        assert.strictEqual(cache?.partial, null);
        assert.strictEqual(cache?.streaming, null);
        assert.strictEqual(errorCalled, true);
      });
    });

    it("invokes the error callback when the server rejects the push", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:message", {
        error: { reason: "rate_limited" },
      });

      let errorCalled = false;
      sendMessage("agent-1", "Hello", undefined, (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should include mode in the push payload and in the optimistic user message", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Capture the next push payload
      const pushCapture = captureNextPush("agent:1:agent-1", "chat:message");

      sendMessage("agent-1", "Hello", "build");

      const payload = await pushCapture;
      assert.deepStrictEqual(payload, { content: "Hello", mode: "build" });

      // Optimistic user message also has the mode
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.strictEqual(cache.messages[0].mode, "build");
    });

    it("omits the mode key from the payload when no mode is passed", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const pushCapture = captureNextPush("agent:1:agent-1", "chat:message");

      sendMessage("agent-1", "Hello");

      const payload = await pushCapture;
      assert.deepStrictEqual(payload, { content: "Hello" });
    });

    it("does not duplicate the user message when the server echoes with a different index (regression: optimistic/server race)", async () => {
      // Regression test for the duplicate user messages bug.
      //
      // The init event includes `messageCount: 1` (the server
      // has the system message at index 0) but does NOT include
      // the `messages` array. The client's `lastIndex` stays
      // at -1 until the chat:sync response arrives. If the user
      // sends a message in that small window, the optimistic
      // add uses `lastIndex + 1 = 0` while the server stamps
      // the user message at its authoritative index 1.
      //
      // The pre-fix `addChatMessage` de-dup'd only by index, so
      // the server's echo with index 1 was appended as a new
      // message and the user saw their own message twice.
      //
      // The streaming-vs-final check inside `addChatMessage`
      // fires a `console.warn` when the (empty) assistant
      // partial text doesn't match the incoming user message
      // text. In production those indices never coincide (the
      // user message and the assistant's expected slot differ),
      // but this test uses a fresh cache with `lastIndex = -1`
      // so the optimistic user lands at index 0 and the
      // streaming assistant slot is computed as 0 + 1 = 1 —
      // which collides with the server's authoritative index
      // 1. Silence the false positive so the test output
      // stays clean.
      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});

      try {
        setNextJoinResult("agent:1:agent-1", {
          autoInit: {
            id: "agent-1",
            model: { name: "gpt-4", provider: "openai", thinking_level: null },
            messageCount: 1,
            status: "idle",
          },
        });
        joinAgent("agent-1", 1);

        await vi.waitFor(() => {
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"]?.status,
            "connected",
          );
        });

        // Sanity: the client hasn't received the chat:sync
        // response yet, so lastIndex is still -1.
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].lastIndex,
          -1,
        );

        setNextPushResult("agent:1:agent-1", "chat:message", { ok: {} });
        sendMessage("agent-1", "Hello");

        // Optimistic add lands the message at index 0 (the
        // client's stale `lastIndex + 1`).
        await vi.waitFor(() => {
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"].messages.length,
            1,
          );
          assert.strictEqual(
            useStore.getState().agentsCache["agent-1"].messages[0].index,
            0,
          );
        });

        // The server echoes the user message with its
        // authoritative index 1 (the system message is at 0
        // server-side).
        simulateServerEvent("agent:1:agent-1", "chat:message", {
          index: 1,
          role: "user",
          parts: [{ kind: "text", text: "Hello" }],
          mode: "chat",
        });

        // The optimistic message is reconciled in place: the
        // index is updated to 1, no duplicate is added.
        await vi.waitFor(() => {
          const messages = useStore.getState().agentsCache["agent-1"].messages;
          assert.strictEqual(messages.length, 1);
          assert.strictEqual(messages[0].index, 1);
          assert.strictEqual(messages[0].content, "Hello");
        });
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].lastIndex,
          1,
        );
      } finally {
        warnSpy.mockRestore();
      }
    });
  });

  describe("createSpace", () => {
    it("should call onError when not connected to lobby", async () => {
      let errorCalled = false;
      createSpace(
        "gpt-4",
        1,
        () => {},
        (_err) => {
          errorCalled = true;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should call onOk with agent name on create success", async () => {
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      let okCalled = false;
      let agentName = null;
      createSpace("gpt-4", 1, (resp) => {
        okCalled = true;
        agentName = resp.name;
      });

      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
      assert.strictEqual(agentName, "new-agent");
    });

    it("should pass the agent name (not undefined) to onOk", async () => {
      // Regression for the /space/<slug>/agent/undefined redirect
      // bug. The server returns {space_id: ..., name: "..."} and the
      // createSpace wrapper must read the `name` field; reading
      // resp.id would silently deliver undefined to the navigate()
      // callback.
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 5, name: "clever-raven" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      let onOkArg = "sentinel";
      createSpace("gpt-4", 1, (arg) => {
        onOkArg = arg;
      });

      await vi.waitFor(() => {
        assert.strictEqual(onOkArg?.name, "clever-raven");
      });
    });

    it("should call onError on create failure", async () => {
      setNextPushResult("lobby", "create_space", {
        error: { reason: "limit_reached" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      let errorCalled = false;
      createSpace(
        "gpt-4",
        1,
        () => {},
        (_err) => {
          errorCalled = true;
        },
      );

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });
    it("should include workspace_path in payload when provided", async () => {
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      let okCalled = false;
      createSpace(
        "gpt-4",
        1,
        (_resp) => {
          okCalled = true;
        },
        undefined,
        { workspace_path: "/path/to/workspace" },
      );

      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
    });

    it("should include sandbox_backend in payload when provided", async () => {
      const capturePromise = captureNextPush("lobby", "create_space");
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });

      // Wait on a real observable: `createSpace` is a silent no-op until the
      // lobby channel exists, so the join has to have landed before the push.
      let joined = false;
      joinLobby(() => {
        joined = true;
      });

      await vi.waitFor(() => {
        assert.ok(joined, "the lobby channel must be joined before the push");
      });

      createSpace("gpt-4", 1, () => {}, undefined, {
        sandbox_backend: "none",
      });

      const captured = await capturePromise;
      assert.strictEqual(captured.sandbox_backend, "none");
    });

    it("forwards workspace_path in the create_space payload", async () => {
      // A space requires a workspace: `Space.create_changeset/2` refuses one
      // without it, and `Nest.Spaces.Creation` names that refusal
      // `workspace_required`. Dropping the field here therefore failed *every*
      // create, whatever the form said — and the page-level test cannot catch
      // it, because it asserts `createSpace` was called with the value, not
      // that the value reached the wire.
      const capturePromise = captureNextPush("lobby", "create_space");
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby(() => {});

      createSpace("gpt-4", 1, () => {}, undefined, {
        workspace_path: "/home/nat/proj",
      });

      const captured = await capturePromise;
      assert.strictEqual(captured.workspace_path, "/home/nat/proj");
    });

    it("should include vocation slug in payload when provided", async () => {
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      let okCalled = false;
      createSpace("gpt-4", "programmer", (_resp) => {
        okCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(okCalled, true);
      });
    });

    it("should omit vocation from payload when null", async () => {
      // Pin the falsy branch of `if (vocationSlug)` in createSpace.
      // All other createSpace tests pass a non-null slug, so the
      // omit-path is otherwise untested.
      const capturePromise = captureNextPush("lobby", "create_space");
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      createSpace("gpt-4", null, () => {});

      const captured = await capturePromise;
      assert.strictEqual(
        Object.hasOwn(captured, "vocation"),
        false,
        "vocation must be omitted when null",
      );
    });

    it("should work without onOk callback on success", async () => {
      setNextPushResult("lobby", "create_space", {
        ok: { space_id: 1, name: "new-agent" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      // Call without onOk callback - should not throw. The call is the
      // assertion: `createSpace` has no store side effect on the reply, and
      // with no callback there is nothing to observe, so the ok reply (which
      // the mock still delivers) has no observable of its own.
      createSpace("gpt-4", 1, undefined);
    });

    it("should work without onError callback on error", async () => {
      setNextPushResult("lobby", "create_space", {
        error: { reason: "limit_reached" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      // Call without onError callback - should not throw. Same as above: the
      // error reply only ever reaches a callback, so with none there is
      // nothing to assert on it.
      createSpace("gpt-4", 1, undefined, undefined);
    });
  });

  describe("createInvite", () => {
    it("routes an error reply into useStore.invitesError", async () => {
      setNextPushResult("lobby", "create_invite", {
        error: { error: "too_many_invites" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      createInvite();

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().invitesError,
          "too_many_invites",
        );
      });
    });

    it("falls back to a generic message when the error has no `error` field", async () => {
      setNextPushResult("lobby", "create_invite", {
        error: { reason: "boom" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      createInvite();

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().invitesError,
          "Failed to create invite",
        );
      });
    });

    it("sets invitesError when not connected to lobby", () => {
      createInvite();

      assert.strictEqual(
        useStore.getState().invitesError,
        "Not connected to lobby",
      );
    });
  });

  describe("revokeInvite", () => {
    it("routes an error reply into useStore.invitesError", async () => {
      setNextPushResult("lobby", "revoke_invite", {
        error: { error: "not_found" },
      });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      revokeInvite(42);

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().invitesError, "not_found");
      });
    });

    it("falls back to a generic message when the error has no `error` field", async () => {
      setNextPushResult("lobby", "revoke_invite", { error: null });
      joinLobby();

      await vi.waitFor(() => {
        assert.strictEqual(useStore.getState().agents.length >= 0, true);
      });

      revokeInvite(42);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().invitesError,
          "Failed to revoke invite",
        );
      });
    });

    it("sets invitesError when not connected to lobby", () => {
      revokeInvite(42);

      assert.strictEqual(
        useStore.getState().invitesError,
        "Not connected to lobby",
      );
    });
  });

  describe("stopMessage", () => {
    it("should call onError when not connected to agent", async () => {
      let errorCalled = false;
      stopMessage("missing-agent", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should not throw when not connected and onError is omitted", () => {
      // No channel exists for this agent; onError is undefined.
      assert.doesNotThrow(() => {
        stopMessage("missing-agent");
      });
    });

    it("should push chat:stop and invoke onError on push failure", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:stop", {
        error: { reason: "agent_not_found" },
      });

      let errorCalled = false;
      stopMessage("agent-1", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });
  });

  describe("retryCompaction", () => {
    it("should call onError when not connected to agent", async () => {
      let errorCalled = false;
      retryCompaction("missing-agent", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should not throw when not connected and onError is omitted", () => {
      assert.doesNotThrow(() => {
        retryCompaction("missing-agent");
      });
    });

    it("should push chat:retry-compaction and invoke onError on push failure", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:retry-compaction", {
        error: { reason: "agent_status_idle" },
      });

      let errorCalled = false;
      retryCompaction("agent-1", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should not throw on push failure when onError is omitted", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:retry-compaction", {
        error: { reason: "agent_status_idle" },
      });

      assert.doesNotThrow(() => {
        retryCompaction("agent-1");
      });
    });
  });

  describe("retryTurn and dismissTurnError", () => {
    it("push the jammed call's two frames to the channel", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Captured, not simulated: this asserts the client asked the server to
      // re-send (`chat:retry`) and to close the turn (`chat:dismiss-error`),
      // which is the whole of its job here.
      const retried = captureNextPush("agent:1:agent-1", "chat:retry");
      retryTurn("agent-1");
      assert.deepStrictEqual(await retried, {});

      const dismissed = captureNextPush(
        "agent:1:agent-1",
        "chat:dismiss-error",
      );
      dismissTurnError("agent-1");
      assert.deepStrictEqual(await dismissed, {});
    });

    it("report a push refusal and a missing channel instead of swallowing it", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:retry", {
        error: { reason: "agent_status_streaming" },
      });

      let refused = null;
      retryTurn("agent-1", (err) => {
        refused = err;
      });

      await vi.waitFor(() => {
        assert.strictEqual(refused?.reason, "agent_status_streaming");
      });

      // A channel that is not there is reported, not thrown.
      let missing = null;
      dismissTurnError("missing-agent", (err) => {
        missing = err;
      });

      await vi.waitFor(() => {
        assert.strictEqual(missing?.message, "Not connected to agent");
      });
    });
  });

  describe("compactionLoopOk", () => {
    it("should call onError when not connected to agent", async () => {
      let errorCalled = false;
      compactionLoopOk("missing-agent", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should not throw when not connected and onError is omitted", () => {
      assert.doesNotThrow(() => {
        compactionLoopOk("missing-agent");
      });
    });

    it("should push chat:loop-detected-ok and invoke onError on push failure", async () => {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "compaction_loop_detected",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      setNextPushResult("agent:1:agent-1", "chat:loop-detected-ok", {
        error: { reason: "wrong_state" },
      });

      let errorCalled = false;
      compactionLoopOk("agent-1", (_err) => {
        errorCalled = true;
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });
  });

  describe("sendCommand", () => {
    // Join one idle agent, so a push has a channel to go out on.
    async function joinedAgent() {
      setNextJoinResult("agent:1:agent-1", {
        autoInit: {
          id: "agent-1",
          model: { name: "gpt-4", provider: "openai" },
          messageCount: 0,
          status: "idle",
        },
      });
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
    }

    it("should call onError when not connected to agent", async () => {
      let errorCalled = false;
      sendCommand("missing-agent", "/compact", {
        onError: (_err) => {
          errorCalled = true;
        },
      });

      await vi.waitFor(() => {
        assert.strictEqual(errorCalled, true);
      });
    });

    it("should not throw when not connected and no callbacks are given", () => {
      assert.doesNotThrow(() => {
        sendCommand("missing-agent", "/compact");
      });
    });

    it("sends the text verbatim, without adding a user message or a waiting flag", async () => {
      await joinedAgent();

      const capture = captureNextPush("agent:1:agent-1", "chat:command");
      sendCommand("agent-1", "/compact keep the goals");

      // The server owns the parse: the client does not split the name off, so
      // the whole draft is what crosses the wire.
      assert.deepStrictEqual(await capture, {
        text: "/compact keep the goals",
      });

      // A command is control-plane: unlike sendMessage it must not
      // optimistically append a user message or mark the agent as
      // awaiting a response.
      const cache = useStore.getState().agentsCache["agent-1"];
      assert.strictEqual(cache.messages.length, 0);
      assert.notStrictEqual(cache.waitingForResponse, true);
    });

    it("reports the server's verdict, and never reads a refusal as an accept", async () => {
      await joinedAgent();

      let okCalled = 0;
      const refusals = [];
      const callbacks = {
        onOk: () => {
          okCalled += 1;
        },
        onError: (err) => refusals.push(err),
      };

      sendCommand("agent-1", "/compact", callbacks);
      await vi.waitFor(() => {
        assert.strictEqual(okCalled, 1);
      });

      // A refusal is not an acceptance — the caller's draft has to survive it —
      // and the reason is the server's, passed through untouched.
      setNextPushResult("agent:1:agent-1", "chat:command", {
        error: { reason: "agent_status_compacting" },
      });
      sendCommand("agent-1", "/compact", callbacks);

      await vi.waitFor(() => {
        assert.strictEqual(refusals.length, 1);
      });
      assert.strictEqual(refusals[0].reason, "agent_status_compacting");
      assert.strictEqual(okCalled, 1);
    });

    it("reports a lost reply as a timeout, not as a success", async () => {
      await joinedAgent();

      const refusals = [];

      // A push with no reply at all must not look like a success: the caller
      // clears the draft only on `onOk`, so silence has to be an error.
      setNextPushResult("agent:1:agent-1", "chat:command", { timeout: true });
      sendCommand("agent-1", "/compact", {
        onError: (err) => refusals.push(err),
      });

      await vi.waitFor(() => {
        assert.strictEqual(refusals.length, 1);
      });
      assert.strictEqual(refusals[0].reason, "command_timeout");
    });
  });

  describe("sync behavior", () => {
    it("should sync messages, partial, status, and lastIndex from sync response", async () => {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hello" }] },
        ],
      });

      useStore.getState().syncAgentMessages("agent-1", {
        messages: [
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "Response 1" }],
          },
          {
            index: 2,
            role: "user",
            parts: [{ kind: "text", text: "Question" }],
          },
          {
            index: 3,
            role: "assistant",
            parts: [{ kind: "text", text: "Response 2" }],
          },
        ],
        partial: {
          index: 4,
          role: "assistant",
          parts: [{ kind: "text", text: "Streaming..." }],
        },
        status: "streaming",
        messageCount: 3,
      });

      const cache = useStore.getState().agentsCache["agent-1"];
      assert.strictEqual(cache.messages.length, 4);
      assert.deepStrictEqual(cache.messages[3], {
        index: 3,
        role: "assistant",
        parts: [{ kind: "text", text: "Response 2" }],
      });
      assert.deepStrictEqual(cache.partial, {
        index: 4,
        role: "assistant",
        parts: [{ kind: "text", text: "Streaming..." }],
        charsReceived: 0,
        currentKind: null,
      });
      assert.strictEqual(cache.status, "connected");
      assert.strictEqual(cache.agentState, "streaming");
      assert.strictEqual(cache.lastIndex, 3);
    });
  });

  describe("chat:delta gap detection via server event", () => {
    it("should trigger sync when server sends delta with gap", async () => {
      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});

      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Set up partial with some content
      useStore.getState().agentsCache["agent-1"].partial = {
        index: 0,
        role: "assistant",
        content: "Hel",
        charsReceived: 3,
      };

      // Simulate server sending delta with a gap (charsStart=5 > charsReceived=3)
      simulateServerEvent("agent:1:agent-1", "chat:delta", {
        index: 0,
        content: "lo",
        charsStart: 5, // Gap from 3 to 5
        charsEnd: 7,
      });

      await vi.waitFor(() => {
        // Should have logged a warning about the gap
        assert.strictEqual(warnSpy.mock.calls.length > 0, true);
      });

      const warningMessage = warnSpy.mock.calls.find((call) =>
        call[0]?.includes("Delta gap"),
      );
      assert.ok(warningMessage, "Expected warning message about delta gap");

      warnSpy.mockRestore();
    });
  });

  describe("chat:compaction triggers chat:sync with marker.index", () => {
    // After a compaction, the server builds fresh_system +
    // summary_user and puts them in state.chat_state.messages
    // but does NOT broadcast them individually. The channel
    // handler must follow up with a chat:sync using
    // marker.index as the lower bound; the response carries
    // exactly the new active list and `syncAgentMessages`
    // merges it into `cache.messages`. This is the
    // post-compaction duplication fix: without it the
    // archived segment stays in `cache.messages` (causing
    // the same messages to render in both panes) and the
    // new active messages never reach the client.

    it("pushes chat:sync with lastIndex = marker.index when chat:compaction arrives", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: {
          index: 6,
          role: "compaction",
          archivedCount: 6,
        },
      });

      const pushPayload = await pushPromise;
      assert.deepStrictEqual(pushPayload, { lastIndex: 6 });
    });

    it("filters cache.messages to the post-swap active list", async () => {
      // Before the compaction, the client has the pre-swap
      // list (indices 0-5). After the chat:compaction event,
      // cache.messages is empty (all pre-swap messages have
      // index <= marker.index=6). The chat:sync then fills
      // it with the new active list (the server responds
      // with messages where index > 6).
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Pre-seed the cache with the pre-swap list
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 6,
        messages: [
          { index: 0, role: "system", content: "system" },
          { index: 1, role: "user", content: "A" },
          { index: 2, role: "assistant", content: "B" },
          { index: 3, role: "user", content: "C" },
          { index: 4, role: "assistant", content: "D" },
          { index: 5, role: "user", content: "E" },
        ],
      });

      // Set up the chat:sync response that the channel
      // will request after the compaction event
      setNextPushResult("agent:1:agent-1", "chat:sync", {
        ok: {
          messages: [
            { index: 7, role: "system", content: "fresh system" },
            {
              index: 8,
              role: "user",
              content:
                "Summary of previous conversation (compacted from 1200 tokens):\n\n…",
            },
          ],
          messageCount: 8,
        },
      });

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 6, role: "compaction", archivedCount: 6 },
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        // The pre-swap messages (indices 0-5) are gone from
        // cache.messages; the sync filled in the post-swap
        // list (indices 7, 8).
        assert.strictEqual(cache.messages?.length, 2);
        assert.strictEqual(cache.messages[0].index, 7);
        assert.strictEqual(cache.messages[1].index, 8);
      });
    });
  });

  describe("chat:message gap detection triggers chat:sync", () => {
    it("pushes chat:sync with lastIndex = cache.lastIndex when a chat:message has a gap", async () => {
      // A `chat:message` arriving with index > lastIndex + 1
      // and not matching the optimistic add means a previous
      // `chat:message` was silently lost in transit. The
      // channel handler must trigger a sync to fill the
      // gap.
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      // Pre-seed the cache with lastIndex=2
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: [
          { index: 0, role: "user", content: "A" },
          { index: 1, role: "assistant", content: "B" },
          { index: 2, role: "user", content: "C" },
        ],
      });

      const pushPromise = captureNextPush("agent:1:agent-1", "chat:sync");

      // Incoming message at index 5 — gap of 2 (indices 3, 4 missing)
      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 5,
        role: "assistant",
        parts: [{ kind: "text", text: "E" }],
      });

      const pushPayload = await pushPromise;
      // The sync uses cache.lastIndex (2), not message.index
      assert.deepStrictEqual(pushPayload, { lastIndex: 2 });
    });

    it("does NOT push chat:sync when the message is the expected next index", async () => {
      // lastIndex=2, incoming message.index=3 → no gap, no
      // sync. The push spy below is registered before the
      // message is delivered, so a sync fired here would be
      // recorded and fail the assertion.
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 3,
        messages: [
          { index: 0, role: "user", content: "A" },
          { index: 1, role: "assistant", content: "B" },
          { index: 2, role: "user", content: "C" },
        ],
      });

      // `push` is synchronous, so a sync this handler decided on is recorded
      // before the message lands in the cache — spying here catches it.
      const pushSpy = vi.spyOn(agentChannels.get("agent-1"), "push");

      simulateServerEvent("agent:1:agent-1", "chat:message", {
        index: 3,
        role: "assistant",
        parts: [{ kind: "text", text: "D" }],
      });

      // The message must land, so the claim is about an expected-next message
      // that actually arrived and was applied, not one that never got
      // delivered.
      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.messages.length, 4);
        assert.strictEqual(cache.lastIndex, 3);
      });

      assert.strictEqual(
        pushSpy.mock.calls.some(([event]) => event === "chat:sync"),
        false,
        "an expected-next message must not trigger chat:sync",
      );

      pushSpy.mockRestore();
    });
  });

  describe("requestSync pushes", () => {
    // `requestSync` holds no per-agent state: every call fires
    // its own `chat:sync` push, so overlapping requests race.
    // The response merge is idempotent (it dedupes by index),
    // which is why overlapping pushes are harmless.

    it("pushes one chat:sync per chat:compaction event, using the latest lastIndex", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const push1Promise = captureNextPush("agent:1:agent-1", "chat:sync");

      // First compaction: marker at index 5 → triggers sync
      // with lastIndex=5
      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 5, role: "compaction", archivedCount: 5 },
      });

      const push1 = await push1Promise;
      assert.deepStrictEqual(push1, { lastIndex: 5 });

      // Second compaction arrives. Each requestSync call
      // fires its own push (the response merge is idempotent);
      // the test asserts the second push uses the latest
      // `lastIndex`.
      const push2Promise = captureNextPush("agent:1:agent-1", "chat:sync");

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 9, role: "compaction", archivedCount: 4 },
      });

      const push2 = await push2Promise;
      assert.deepStrictEqual(push2, { lastIndex: 9 });
    });

    it("still pushes a chat:sync with the new marker index after a leave/rejoin", async () => {
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const push1Promise = captureNextPush("agent:1:agent-1", "chat:sync");

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 5, role: "compaction", archivedCount: 5 },
      });

      const push1 = await push1Promise;
      assert.deepStrictEqual(push1, { lastIndex: 5 });

      leaveAgent("agent-1");

      // Re-join after leaving. The channel map entry is gone, so this
      // is a fresh join; the cached conversation is kept, and a fresh
      // chat:compaction event must still produce a sync carrying the
      // new marker's index.
      joinAgent("agent-1", 1);

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });

      const push2Promise = captureNextPush("agent:1:agent-1", "chat:sync");

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 7, role: "compaction", archivedCount: 3 },
      });

      const push2 = await push2Promise;
      assert.deepStrictEqual(push2, { lastIndex: 7 });
    });

    it("is a no-op when the agent has no cache entry", async () => {
      // The `requestSync` is called from event handlers
      // that are only registered once the channel is joined,
      // so the cache is always present in practice. The
      // defensive `!channel` guard exists for the edge
      // case where a stale handler fires after a
      // leaveAgent. We test it by leaving the channel,
      // spying on the pushes that channel would make, and
      // then firing the event the stale handler still gets.
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
      const pushSpy = vi.spyOn(agentChannels.get("agent-1"), "push");
      leaveAgent("agent-1");

      simulateServerEvent("agent:1:agent-1", "chat:compaction", {
        marker: { index: 5, role: "compaction", archivedCount: 5 },
      });

      // The store recording the marker proves the stale handler ran: it is
      // set synchronously by the same handler that reaches `requestSync`, so
      // by the time this is observable the push decision has been made.
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.lastCompactionIndex,
          5,
        );
      });

      assert.strictEqual(
        pushSpy.mock.calls.some(([event]) => event === "chat:sync"),
        false,
        "a handler left without a channel must not push chat:sync",
      );

      pushSpy.mockRestore();
    });
  });

  describe("agent chat:compaction-loop events", () => {
    it("records the loop message via setCompactionLoop", async () => {
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
      simulateServerEvent("agent:1:agent-1", "chat:compaction-loop", {
        content: "compaction isn't reducing the conversation",
      });

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].compactionLoop?.content,
          "compaction isn't reducing the conversation",
        );
      });
    });

    it("falls back to the default loop message when content is missing", async () => {
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
      simulateServerEvent("agent:1:agent-1", "chat:compaction-loop", {});

      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"].compactionLoop?.content,
          "compaction isn't reducing the conversation",
        );
      });
    });
  });

  describe("agent chat:inbox events", () => {
    async function connectedAgent() {
      useStore.getState().setAgentConnected("agent-1", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
      });
      joinAgent("agent-1", 1);
      await vi.waitFor(() => {
        assert.strictEqual(
          useStore.getState().agentsCache["agent-1"]?.status,
          "connected",
        );
      });
      // The join's `init` carries the full list *and* the sequence it was taken
      // at, which is the baseline every later delta is checked against. This
      // test drives `setAgentConnected` directly, so it establishes that
      // baseline the way the `init` handler does.
      useStore.getState().setAgentInbox("agent-1", [], 0);
    }

    it("chat:inbox appends the entry a delta names", async () => {
      await connectedAgent();

      simulateServerEvent("agent:1:agent-1", "chat:inbox", {
        op: "append",
        messages: [
          {
            id: "d1",
            from: "alice",
            content: "review this",
            timestamp: "t1",
            kind: "agent",
          },
        ],
        count: 1,
        inboxSeq: 1,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.inbox.length, 1);
        assert.strictEqual(cache.inbox[0].from, "alice");
        assert.strictEqual(cache.pendingMessageCount, 1);
        assert.strictEqual(cache.inboxSeq, 1);
      });
    });

    it("retracts the optimistic row when a queued human message arrives on chat:inbox", async () => {
      await connectedAgent();

      // The optimistic send fabricates a user row plus an assistant
      // placeholder before the push resolves.
      setNextPushResult("agent:1:agent-1", "chat:message", { ok: {} });
      sendMessage("agent-1", "queue this", "build");
      assert.strictEqual(
        useStore.getState().agentsCache["agent-1"].messages.length,
        1,
      );

      // The server only queued it, and says so on `chat:inbox`.
      simulateServerEvent("agent:1:agent-1", "chat:inbox", {
        op: "append",
        messages: [
          {
            id: "d1",
            from: "alice",
            content: "queue this",
            timestamp: "t1",
            kind: "user",
            mode: "build",
          },
        ],
        count: 1,
        inboxSeq: 1,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.messages.length, 0);
        assert.strictEqual(cache.streaming, null);
        assert.strictEqual(cache.partial, null);
        assert.strictEqual(cache.pendingMessageCount, 1);
        assert.strictEqual(cache.inbox[0].kind, "user");
      });
    });

    it("a drain (remove delta) drops exactly the ids it names", async () => {
      await connectedAgent();

      simulateServerEvent("agent:1:agent-1", "chat:inbox", {
        op: "append",
        messages: [
          {
            id: "d1",
            from: "alice",
            content: "review this",
            timestamp: "t1",
            kind: "agent",
          },
        ],
        count: 1,
        inboxSeq: 1,
      });
      simulateServerEvent("agent:1:agent-1", "chat:inbox", {
        op: "remove",
        ids: ["d1"],
        count: 0,
        inboxSeq: 2,
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.deepStrictEqual(cache.inbox, []);
        assert.strictEqual(cache.pendingMessageCount, 0);
        assert.strictEqual(cache.inboxSeq, 2);
      });
    });

    it("a missed delta is not applied: the client refetches and converges", async () => {
      // The frame this client never sees (its sequence is 1, the client's
      // baseline is 0) — so the frame that follows it is a gap, not a delta.
      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});
      try {
        await connectedAgent();

        setNextPushResult("agent:1:agent-1", "chat:inbox", {
          ok: {
            op: "replace",
            messages: [
              {
                id: "d1",
                from: "alice",
                content: "missed",
                timestamp: "t1",
                kind: "agent",
              },
              {
                id: "d2",
                from: "bob",
                content: "seen",
                timestamp: "t2",
                kind: "agent",
              },
            ],
            count: 2,
            inboxSeq: 2,
          },
        });

        simulateServerEvent("agent:1:agent-1", "chat:inbox", {
          op: "append",
          messages: [
            {
              id: "d2",
              from: "bob",
              content: "seen",
              timestamp: "t2",
              kind: "agent",
            },
          ],
          count: 2,
          inboxSeq: 2,
        });

        await vi.waitFor(() => {
          const cache = useStore.getState().agentsCache["agent-1"];
          // Converged on the full list, not on a delta applied to a base that
          // was missing the frame before it.
          assert.deepStrictEqual(
            cache.inbox.map((m) => m.id),
            ["d1", "d2"],
          );
          assert.strictEqual(cache.pendingMessageCount, 2);
          assert.strictEqual(cache.inboxSeq, 2);
        });
        assert.ok(warnSpy.mock.calls.length > 0);
      } finally {
        warnSpy.mockRestore();
      }
    });

    it("a delta whose count does not match the list is not applied", async () => {
      // The sequence continues, but the frame's authoritative count says the
      // queue holds one entry the delta does not describe: the base list is
      // wrong, so applying it would leave the client silently short.
      const warnSpy = vi.spyOn(console, "warn").mockImplementation(() => {});
      try {
        await connectedAgent();

        simulateServerEvent("agent:1:agent-1", "chat:inbox", {
          op: "append",
          messages: [
            {
              id: "d1",
              from: "alice",
              content: "first",
              timestamp: "t1",
              kind: "agent",
            },
          ],
          count: 1,
          inboxSeq: 1,
        });

        setNextPushResult("agent:1:agent-1", "chat:inbox", {
          ok: {
            op: "replace",
            messages: [
              {
                id: "d1",
                from: "alice",
                content: "first",
                timestamp: "t1",
                kind: "agent",
              },
              {
                id: "d2",
                from: "bob",
                content: "second",
                timestamp: "t2",
                kind: "agent",
              },
            ],
            count: 2,
            inboxSeq: 2,
          },
        });

        // Names nothing to remove, yet claims the queue holds two entries.
        simulateServerEvent("agent:1:agent-1", "chat:inbox", {
          op: "remove",
          ids: [],
          count: 2,
          inboxSeq: 2,
        });

        await vi.waitFor(() => {
          const cache = useStore.getState().agentsCache["agent-1"];
          assert.deepStrictEqual(
            cache.inbox.map((m) => m.id),
            ["d1", "d2"],
          );
          assert.strictEqual(cache.inboxSeq, 2);
        });
        assert.ok(warnSpy.mock.calls.length > 0);
      } finally {
        warnSpy.mockRestore();
      }
    });

    it("init populates the inbox and the reply debt from the join payload", async () => {
      joinAgent("agent-1", 1);

      simulateServerEvent("agent:1:agent-1", "init", {
        model: { name: "gpt-4" },
        messageCount: 0,
        status: "idle",
        inbox: [
          {
            from: "bob",
            content: "hi",
            timestamp: "t1",
            kind: "query",
          },
        ],
        inboxSeq: 3,
        pendingMessageCount: 1,
        owedReplies: ["bob"],
      });

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.inbox.length, 1);
        assert.strictEqual(cache.inbox[0].from, "bob");
        assert.strictEqual(cache.inbox[0].kind, "query");
        assert.strictEqual(cache.inboxSeq, 3);
        assert.deepStrictEqual(cache.owedReplies, ["bob"]);
      });
    });

    it("requestInbox fetches and stores the list with its sequence", async () => {
      await connectedAgent();

      setNextPushResult("agent:1:agent-1", "chat:inbox", {
        ok: {
          op: "replace",
          messages: [
            { from: "carol", content: "ping", timestamp: "t2", kind: "agent" },
          ],
          count: 1,
          inboxSeq: 7,
        },
      });

      requestInbox("agent-1");

      await vi.waitFor(() => {
        const cache = useStore.getState().agentsCache["agent-1"];
        assert.strictEqual(cache.inbox.length, 1);
        assert.strictEqual(cache.inbox[0].from, "carol");
        assert.strictEqual(cache.inboxSeq, 7);
      });
    });

    it("requestInbox is a no-op when the channel isn't connected", () => {
      requestInbox("missing-agent");
      assert.strictEqual(
        useStore.getState().agentsCache["missing-agent"],
        undefined,
      );
    });
  });
});

describe("cancelEditSpace", () => {
  // The lobby is left by the suites above, so this one joins for itself.
  beforeEach(() => {
    setNextJoinResult("lobby", { autoInit: { agents: [], models: [] } });
    joinLobby();
  });

  it("pushes the space id, so the server can release the pause", async () => {
    const captured = captureNextPush("lobby", "cancel_edit_space");
    cancelEditSpace(7);

    assert.deepStrictEqual(await captured, { space_id: 7 });
  });

  it("forwards a refusal to onError", async () => {
    setNextPushResult("lobby", "cancel_edit_space", {
      error: { reason: "forbidden" },
    });

    let refused = null;
    cancelEditSpace(7, null, (err) => {
      refused = err;
    });

    await vi.waitFor(() => {
      assert.strictEqual(refused.reason, "forbidden");
    });
  });
});
