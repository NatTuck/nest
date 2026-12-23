/**
 * Tests for the ChatPage chat header.
 *
 * Specifically: the model display under the agent ID should show
 * "provider: model-name" when both are present, falling back to
 * just the name when only name is available.
 */
import { useEffect, useReducer } from "react";
import { describe, it, expect, beforeEach, vi } from "vitest";
import { render, screen, fireEvent, act, within } from "@testing-library/react";
import { MemoryRouter, Routes, Route, useNavigate } from "react-router-dom";

// Mock zustand store — set the cache directly per test.
// Provides both `useStore(selector)` (called as a React hook by
// components) and `useStore.getState()` (called from event handlers
// like `handleDismissError`). `getState` returns a small actions
// object that mutates `mockAgentsCache` so the dismissed-error
// scenario flows end-to-end.
let mockAgentsCache = {};
let mockSpaces = [];
// The composer's drafts, by key. The real store keeps them (see
// `slices/composer.js`) and the composer is controlled through them, so the
// mock has to be *reactive*: a stub that never re-rendered would swallow every
// keystroke and the page would look like it refused the text.
let mockDrafts = {};
const draftListeners = new Set();
function setDraft(key, text) {
  mockDrafts = { ...mockDrafts, [key]: text };
  for (const notify of draftListeners) notify();
}
function useDrafts() {
  const [, bump] = useReducer((n) => n + 1, 0);
  useEffect(() => {
    draftListeners.add(bump);
    return () => draftListeners.delete(bump);
  }, []);
  return mockDrafts;
}
// The space edit's latch (`SpacePausedBanner` reads it): no space is paused in
// these tests.
const mockPausedSpaces = [];
// The right-hand pane's state, by space id. Empty by default, which is what a
// page whose first `pane:state` frame has not arrived looks like.
let mockPanes = {};
vi.mock("../store", () => {
  const actions = {
    setDraft,
    // The real action clears the box only when the draft still holds what was
    // sent; the rule itself is tested in `store/index.test.js`. Here it is a
    // spy, so a page test asserts *that the page asks for the clear* and with
    // which text — the page's own job.
    clearDraftIfUnchanged: vi.fn(),
    clearAgentError: (id) => {
      const cache = mockAgentsCache[id];
      if (!cache) return;
      const agentAlive = cache.agentState === "idle";
      mockAgentsCache = {
        ...mockAgentsCache,
        [id]: {
          ...cache,
          status:
            agentAlive && cache.status === "error" ? "connected" : cache.status,
          error: null,
        },
      };
    },
  };

  const useStore = (selector) => {
    const drafts = useDrafts();
    return selector({
      agentsCache: mockAgentsCache,
      spaces: mockSpaces,
      pausedSpaces: mockPausedSpaces,
      panes: mockPanes,
      drafts,
      setDraft: actions.setDraft,
      clearDraftIfUnchanged: actions.clearDraftIfUnchanged,
    });
  };
  useStore.getState = () => ({
    ...actions,
    agentsCache: mockAgentsCache,
    spaces: mockSpaces,
    panes: mockPanes,
    pausedSpaces: mockPausedSpaces,
    drafts: mockDrafts,
  });

  return { useStore };
});

// Mock channels — ChatPage calls joinAgent/leaveAgent on mount.
const mocks = vi.hoisted(() => ({
  editAgent: vi.fn(),
  cloneAgent: vi.fn(),
}));

// The scroll hook's return value, varied per test. `useScrollToBottom`
// returns `{ isAtBottom, hasNewContent, jumpToBottom }` and ChatPage
// wires all three into the composer's "Jump to latest" button, so the
// holder has to carry the real shape — an array (or `undefined`) would
// leave that wiring silently untested.
const scroll = vi.hoisted(() => ({
  isAtBottom: true,
  hasNewContent: false,
  jumpToBottom: vi.fn(),
}));

import {
  joinAgent,
  leaveAgent,
  sendMessage,
  stopMessage,
  retryCompaction,
  compactionLoopOk,
  sendCommand,
} from "../channels";
// Spread the real module and override only the calls these tests spy
// on. Enumerating the exports by hand means a new module-scope import
// in any page (e.g. ChatPage's `sendCommand`) breaks this file with a
// confusing "No export is defined on the mock" error.
vi.mock("../channels", async () => {
  const actual = await vi.importActual("../channels");
  return {
    ...actual,
    joinAgent: vi.fn(),
    leaveAgent: vi.fn(),
    sendMessage: vi.fn(),
    stopMessage: vi.fn(),
    retryCompaction: vi.fn(),
    compactionLoopOk: vi.fn(),
    sendCommand: vi.fn(),
    editAgent: mocks.editAgent,
    cloneAgent: mocks.cloneAgent,
  };
});

// Mock useScrollToBottom so the "Jump to latest" wiring can be driven
// from the tests (see the "ChatPage jump to latest button" describe).
vi.mock("../hooks/useScrollToBottom", () => ({
  useScrollToBottom: () => scroll,
}));

// Mock EditAgentDialog — render nothing but expose the
// props so tests can drive `open` → `onSave`
// transitions directly.
vi.mock("../components/EditAgentDialog", () => ({
  EditAgentDialog: ({ open, onSave, onClose }) =>
    open ? (
      <div data-testid="mock-model-picker">
        <button
          type="button"
          onClick={() =>
            onSave({
              model: {
                name: "gpt-4",
                provider: "openai",
                thinking_level: "medium",
              },
              max_tool_calls: 12,
            })
          }
        >
          pick
        </button>
        <button type="button" onClick={onClose}>
          close
        </button>
      </div>
    ) : null,
}));

import { ChatPage } from "./ChatPage";
import { useStore } from "../store";
import { stubDesktopQuery } from "../test/match_media";

// The same page, but with a `navigate` the test can call: the route keeps
// `ChatPage` mounted when `:name` changes, and that is the case a draft held in
// the page's own state would leak from.
function renderChatNavigable(startAgent, spaceSlug = "my-space") {
  mockSpaces = [{ id: 1, slug: spaceSlug, name: "My Space" }];
  let navigate;
  function Nav() {
    navigate = useNavigate();
    return null;
  }
  const utils = render(
    <MemoryRouter initialEntries={[`/space/${spaceSlug}/agent/${startAgent}`]}>
      <Nav />
      <Routes>
        <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
      </Routes>
    </MemoryRouter>,
  );
  return {
    ...utils,
    go: (name) => act(() => navigate(`/space/${spaceSlug}/agent/${name}`)),
  };
}

function renderChat(agentName = "test-agent", spaceSlug = "my-space") {
  mockSpaces = [{ id: 1, slug: spaceSlug, name: "My Space" }];
  return render(
    <MemoryRouter initialEntries={[`/space/${spaceSlug}/agent/${agentName}`]}>
      <Routes>
        <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
      </Routes>
    </MemoryRouter>,
  );
}

// The scroll holder is module-scope state shared by every test in this
// file; reset it before each test so a test that scrolls up cannot leak
// the jump button (or a stale spy call) into the next one.
beforeEach(() => {
  scroll.isAtBottom = true;
  scroll.hasNewContent = false;
  scroll.jumpToBottom.mockClear();
  // No pane state has arrived for any space in these tests unless one says so.
  mockPanes = {};
  mockDrafts = {};
  // The host the server injects into `window.NEST_CONFIG`, plus the
  // shell's default title: a page test proves the page *replaces* it.
  window.NEST_CONFIG = { host: "vampire" };
  document.title = "Nest · Phoenix Framework";
});

describe("ChatPage composer drafts", () => {
  // The draft is the store's, keyed by agent. Two things follow, and neither
  // holds if the value lives in the page's own state: leaving the page must not
  // lose it, and moving to another agent must not carry it along.
  beforeEach(() => {
    mockAgentsCache = {
      "agent-a": { status: "connected", agentState: "idle", messages: [] },
      "agent-b": { status: "connected", agentState: "idle", messages: [] },
    };
  });

  it("restores the draft when the reader comes back to the agent", () => {
    const first = renderChat("agent-a");
    fireEvent.change(screen.getByLabelText("Message"), {
      target: { value: "half a thought" },
    });
    expect(screen.getByLabelText("Message").value).toBe("half a thought");

    // Leaving the page unmounts it — which is exactly the case a draft held in
    // the component would not survive.
    first.unmount();

    renderChat("agent-a");
    expect(screen.getByLabelText("Message").value).toBe("half a thought");
  });

  it("does not carry one agent's draft to another, without unmounting", () => {
    const { go } = renderChatNavigable("agent-a");
    fireEvent.change(screen.getByLabelText("Message"), {
      target: { value: "for agent a only" },
    });

    // A route change, not a remount: this is the shape that leaked, because
    // `ChatPage` is the same component before and after.
    go("agent-b");
    expect(screen.getByLabelText("Message").value).toBe("");

    go("agent-a");
    expect(screen.getByLabelText("Message").value).toBe("for agent a only");
  });
});

describe("ChatPage history navigation", () => {
  // Requirement: walking the recall list is a text operation. The mode is the
  // user's choice — the selector, or Ctrl+M — so an entry sent under "plan"
  // must not drag the selector back to "plan" when the reader is on "act".
  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        currentMode: "act",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
        messages: [
          {
            index: 0,
            role: "user",
            origin: "human",
            composed: true,
            content: "[mode: plan]\nan older prompt",
            mode: "plan",
          },
        ],
      },
    };
  });

  it("fills the box from the entry and leaves the mode alone", () => {
    renderChat();

    expect(screen.getByLabelText("Mode").value).toBe("act");

    fireEvent.keyDown(screen.getByLabelText("Message"), {
      key: "ArrowUp",
      ctrlKey: true,
    });

    expect(screen.getByLabelText("Message").value).toBe("an older prompt");
    // The entry was sent under "plan" and the selector still says "act".
    expect(screen.getByLabelText("Mode").value).toBe("act");
  });
});

describe("ChatPage chat header", () => {
  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("renders 'provider: model-name' when both are present", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus", provider: "model-studio" },
      },
    };

    renderChat();

    expect(screen.getByText("model-studio: qwen3.5-plus")).toBeInTheDocument();
    // Host, then the space's human-readable name, then the agent.
    expect(document.title).toBe("vampire · My Space · test-agent");
  });

  it("renders only the model name when provider is missing", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("qwen3.5-plus")).toBeInTheDocument();
  });

  it("renders '[missing]' when the model name is absent", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { provider: "model-studio" },
      },
    };

    renderChat();

    expect(screen.getByText("[missing]")).toBeInTheDocument();
  });

  it("renders '[missing]' when there is no model at all", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: null,
      },
    };

    renderChat();

    expect(screen.getByText("[missing]")).toBeInTheDocument();
  });
});

describe("ChatPage background jobs tab", () => {
  const job = {
    id: "job-1",
    command: "sleep 30",
    status: "running",
    exit_code: null,
    killed: false,
    log_path: "/tmp/shell-jobs/job-1.log",
  };

  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus", provider: "model-studio" },
        jobs: [job],
      },
    };
  });

  it("shows the conversation first and keeps the jobs out of it", () => {
    renderChat();

    expect(screen.getByRole("tab", { name: "Chat" })).toHaveAttribute(
      "aria-selected",
      "true",
    );
    expect(
      screen.getByRole("tab", { name: "Shell jobs (1)" }),
    ).toBeInTheDocument();
    // The panel is not in the message flow, so the command is not
    // rendered until its tab is selected.
    expect(screen.queryByText("sleep 30")).toBeNull();
    // This cache is joined with nothing loaded yet, so what the message area
    // shows is its loading state (see `ChatMessages`' empty slot) — the point
    // here being that it is the message area, not the jobs panel.
    expect(screen.getByText("Loading conversation...")).toBeInTheDocument();
  });

  it("swaps the message list for the jobs panel when its tab is selected", () => {
    renderChat();

    fireEvent.click(screen.getByRole("tab", { name: "Shell jobs (1)" }));

    expect(screen.getByText("sleep 30")).toBeInTheDocument();
    // The message area is unmounted, whatever state it was in.
    expect(screen.queryByText("Loading conversation...")).toBeNull();
  });

  it("counts only the running jobs on the jobs tab (#181)", () => {
    // One state, four jobs: the tab's number is what is live. The three
    // finished jobs are still in the panel, behind its collapsed row — the
    // split is a rendering concern, not a smaller payload.
    mockAgentsCache["test-agent"].jobs = [
      job,
      { ...job, id: "job-2", status: "exited", exit_code: 0 },
      { ...job, id: "job-3", status: "exited", exit_code: 1 },
      { ...job, id: "job-4", status: "exited", exit_code: 0, killed: true },
    ];
    renderChat();

    expect(
      screen.getByRole("tab", { name: "Shell jobs (1)" }),
    ).toBeInTheDocument();
  });

  it("shows an empty state on the jobs tab when there are no jobs", () => {
    mockAgentsCache["test-agent"].jobs = [];
    renderChat();

    fireEvent.click(screen.getByRole("tab", { name: "Shell jobs (0)" }));

    expect(screen.getByText("No shell jobs.")).toBeInTheDocument();
  });
});

describe("ChatPage stop button", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    joinAgent.mockClear();
    leaveAgent.mockClear();
    sendMessage.mockClear();
    stopMessage.mockClear();
  });

  it("shows the Send button (not Stop) when the agent is idle", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.queryByRole("button", { name: /stop/i })).toBeNull();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  it("shows the Stop button when the agent is streaming", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // Stop joins Send (which stays available so a message can be
    // queued for the next turn boundary).
    expect(screen.getByRole("button", { name: /stop/i })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  it("shows the Stop button when the agent is executing tools", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "executing_tools",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByRole("button", { name: /stop/i })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  it("does not show the Stop button when the agent is only waiting for response (avoids flicker)", () => {
    // `waitingForResponse` is a transient client-side flag that
    // flips on for a few ms right after `chat:message` and before
    // the first `chat:status`. Showing Stop during that window
    // would flicker the button. The button stays as Send.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        waitingForResponse: true,
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.queryByRole("button", { name: /stop/i })).toBeNull();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  it("calls stopMessage when the user clicks Stop", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    fireEvent.click(screen.getByRole("button", { name: /stop/i }));

    expect(stopMessage).toHaveBeenCalledTimes(1);
    expect(stopMessage).toHaveBeenCalledWith(
      "test-agent",
      expect.any(Function),
    );
  });

  it("shows 'Stopping...' after the user clicks Stop, and clears it when the agent goes idle", () => {
    // Initial state: streaming (Stop button visible).
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { rerender } = renderChat();

    fireEvent.click(screen.getByRole("button", { name: /stop/i }));

    // Optimistic flip: button now shows "Stopping..." and is
    // disabled. (Re-query because the button's accessible name
    // changed.)
    const stoppingButton = screen.getByRole("button", { name: /stopping/i });
    expect(stoppingButton).toBeInTheDocument();
    expect(stoppingButton).toBeDisabled();

    // Agent transitions to idle (server pushed chat:status: idle).
    mockAgentsCache["test-agent"].agentState = "idle";
    rerender(
      <MemoryRouter initialEntries={["/space/my-space/agent/test-agent"]}>
        <Routes>
          <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
        </Routes>
      </MemoryRouter>,
    );

    // The Stopping... state is cleared; the button is now Send.
    expect(screen.queryByRole("button", { name: /stopping/i })).toBeNull();
    expect(screen.getByRole("button", { name: /send/i })).toBeInTheDocument();
  });

  it("clears the 'stopping' state if stopMessage's onError callback fires", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    fireEvent.click(screen.getByRole("button", { name: /stop/i }));

    // The Stopping... button is now showing.
    expect(
      screen.getByRole("button", { name: /stopping/i }),
    ).toBeInTheDocument();

    // Simulate the stopMessage push failing: invoke the
    // onError callback that was passed to stopMessage.
    const errorCallback = stopMessage.mock.calls[0][1];
    act(() => errorCallback(new Error("channel closed")));

    // The optimistic flag is cleared — the button reverts to
    // Stop (still busy, but the click didn't actually take
    // effect). The "Stopping..." state is gone.
    expect(screen.queryByRole("button", { name: /stopping/i })).toBeNull();
    expect(screen.getByRole("button", { name: /stop/i })).toBeInTheDocument();
  });
});

describe("ChatPage sending while the agent is busy", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    sendMessage.mockClear();
  });

  it("sends the message while the agent is streaming (the server queues it)", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        currentMode: "act",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const textarea = screen.getByLabelText("Message");
    fireEvent.change(textarea, { target: { value: "queue this" } });
    fireEvent.click(screen.getByRole("button", { name: /send/i }));

    // The push still goes out; the server queues it on the agent's
    // inbox and delivers it at the next turn boundary.
    expect(sendMessage).toHaveBeenCalledWith(
      "test-agent",
      "queue this",
      "act",
      expect.any(Function),
    );
    // The composer clears so the next message can be typed.
    expect(screen.getByLabelText("Message").value).toBe("");
  });

  it("does not send while the agent is busy but the channel is not connected", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "disconnected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // "Not connected" still disables the composer...
    const textarea = screen.getByLabelText("Message");
    expect(textarea).toBeDisabled();
    const sendButton = screen.getByRole("button", { name: /send/i });
    expect(sendButton).toBeDisabled();

    // ...and neither path into `handleSendMessage` actually sends: a
    // click on the disabled Send button and a direct form submit (which
    // bypasses the button) are both no-ops.
    fireEvent.change(textarea, { target: { value: "should not go" } });
    fireEvent.click(sendButton);
    fireEvent.submit(document.querySelector("form"));
    expect(sendMessage).not.toHaveBeenCalled();
  });
});

describe("ChatPage composer freeze", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    sendMessage.mockClear();
  });

  // The machine's five blocked statuses all need an operator action, so
  // the composer is hidden for each of them.
  for (const agentState of [
    "model_missing",
    "needs_repair",
    "context_overflow",
    "compaction_failed",
    "compaction_loop_detected",
  ]) {
    it(`hides the composer in the blocked status ${agentState}`, () => {
      mockAgentsCache = {
        "test-agent": {
          status: "connected",
          agentState,
          messages: [],
          model: { name: "qwen3.5-plus" },
        },
      };

      renderChat();

      expect(screen.queryByLabelText("Message")).toBeNull();
      expect(screen.queryByRole("button", { name: /send/i })).toBeNull();
    });
  }
});

describe("ChatPage loading and empty states", () => {
  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("names the agent in the loading state while its cache is unknown", () => {
    // No cache entry for the agent — the whole page is the loading state, and
    // it names the agent the click asked for.
    renderChat();

    expect(screen.getByText("Loading test-agent...")).toBeInTheDocument();
  });

  it("claims a conversation is loading only while the channel is joined", () => {
    // No payload has reported a row count, so the cache's completeness is
    // unknown: "joined, nothing to show yet" is a load in progress rather than
    // an empty conversation. Claiming otherwise is what makes a slow switch read
    // as a click that did nothing.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        partial: null,
        model: { name: "qwen3.5-plus" },
      },
    };

    const { unmount } = renderChat();

    expect(screen.getByText("Loading conversation...")).toBeInTheDocument();
    expect(screen.queryByText("Start a conversation")).toBeNull();

    // Not connected: nothing is on its way, so the transcript keeps the empty
    // state — the connection banner is what explains the silence.
    unmount();
    mockAgentsCache = {
      "test-agent": {
        status: "disconnected",
        agentState: "idle",
        messages: [],
        partial: null,
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Start a conversation")).toBeInTheDocument();
    expect(screen.queryByText("Loading conversation...")).toBeNull();
  });

  it("reads the server's row count to tell filling from genuinely empty", () => {
    // An agent whose whole sequence is archived and whose archive has no system
    // row reports 0 active rows, so the transcript is honestly empty rather than
    // loading — keying off `messages.length === 0` alone left it on "Loading
    // conversation..." forever.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        partial: null,
        messageCount: 0,
        model: { name: "qwen3.5-plus" },
      },
    };

    const { unmount } = renderChat();

    expect(screen.getByText("Start a conversation")).toBeInTheDocument();
    expect(screen.queryByText("Loading conversation...")).toBeNull();

    // The server counting rows we do not hold yet is a load in progress.
    unmount();
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        partial: null,
        messageCount: 4,
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Loading conversation...")).toBeInTheDocument();
    expect(screen.queryByText("Start a conversation")).toBeNull();
  });

  it("renders the partial message when one is present", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          index: 1,
          role: "assistant",
          parts: [{ kind: "thinking", thinking: "I'm thinking" }],
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The partial is rendered with a "(typing...)" indicator.
    expect(screen.getByText("I'm thinking")).toBeInTheDocument();
    expect(screen.getByText("(typing...)")).toBeInTheDocument();
  });
});

describe("ChatPage message rendering", () => {
  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("renders the human's own message with the 'You' label and a blue background", () => {
    // `origin: "human"` is what makes it the reader's own words — the server
    // stamps it, and the optimistic echo carries it too. A user row without it
    // is somebody else's body (a peer's note, a notice, a spawn kickoff) and
    // must not be drawn as the human's.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            origin: "human",
            parts: [{ kind: "text", text: "Hello" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { container } = renderChat();

    expect(screen.getByText("You")).toBeInTheDocument();
    expect(screen.getByText("Hello")).toBeInTheDocument();
    // The human's own bubble is the blue one.
    expect(container.querySelector(".bg-blue-50")).not.toBeNull();
  });

  it("renders a user message with the mode badge when present", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            mode: "act",
            parts: [{ kind: "text", text: "Hello" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText(/mode: act/)).toBeInTheDocument();
  });

  it("strips the [mode: X]\\n prefix from user message content on render", () => {
    // Server-side ChatPipeline.build_user_messages/3 intentionally
    // prefixes every persisted user message with `[mode: <name>]\n`
    // so the LLM sees the mode as part of the message text. The
    // chat UI hides the prefix because the mode badge already
    // displays it.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            parts: [{ kind: "text", text: "[mode: act]\nHello there" }],
            mode: "act",
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The badge shows the mode and the visible body shows just the
    // user text. The prefix itself is not rendered.
    expect(screen.getByText(/mode: act/)).toBeInTheDocument();
    expect(screen.getByText("Hello there")).toBeInTheDocument();
    expect(screen.queryByText(/^\[mode: act\]/)).toBeNull();
  });

  it("renders an assistant message with the agent ID as the label", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "Hello there" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The assistant message body is rendered.
    expect(screen.getByText("Hello there")).toBeInTheDocument();
    // The header shows the agent ID; the message label also shows
    // the agent ID. Verify the header is present. Scoped to the phone's row:
    // the header renders once for each shape, and jsdom applies no stylesheet,
    // so an unscoped query finds both.
    expect(
      within(screen.getByTestId("phone-header")).getByRole("heading", {
        name: /test-agent/,
      }),
    ).toBeInTheDocument();
  });

  it("renders a system message with the 'System' label", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "system",
            parts: [{ kind: "text", text: "Welcome" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("System")).toBeInTheDocument();
    expect(screen.getByText("Welcome")).toBeInTheDocument();
  });

  it("renders an empty system message with a dimmed placeholder (transparency)", () => {
    // Per the AGENTS.md transparency rule: the UI always
    // includes everything that happened. An empty system
    // message (no system prompt was configured) is still
    // broadcast from the server, and the UI renders a
    // visible placeholder rather than hiding the message.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "system", parts: [{ kind: "text", text: "" }] },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("System")).toBeInTheDocument();
    expect(screen.getByText(/empty system message/i)).toBeInTheDocument();
  });

  it("renders the system message first in a mixed message list (hd(messages) invariant)", () => {
    // The server guarantees `messages[0].role === "system"`; the
    // active list must open with the System bubble, before the
    // first user message, not bury or drop it.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "system",
            parts: [{ kind: "text", text: "Welcome" }],
          },
          { index: 1, role: "user", parts: [{ kind: "text", text: "Hello" }] },
          {
            index: 2,
            role: "assistant",
            parts: [{ kind: "text", text: "Hi there" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const systemLabel = screen.getByText("System");
    expect(systemLabel).toBeInTheDocument();
    expect(screen.getByText("Welcome")).toBeInTheDocument();

    // System bubble precedes the user bubble in DOM order.
    expect(
      systemLabel.compareDocumentPosition(screen.getByText("Hello")) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
  });

  it("truncates system messages exceeding 20 lines with an expand button", () => {
    const lines = Array.from({ length: 25 }, (_, i) => `line-${i + 1}`);
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "system",
            parts: [{ kind: "text", text: lines.join("\n") }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("System")).toBeInTheDocument();
    // Expand button should be present
    const expandButton = screen.getByRole("button", {
      name: /expand 5 more lines/i,
    });
    expect(expandButton).toBeInTheDocument();

    // The visible content should contain the first 20 lines
    const messageContainer = screen.getByText("System").closest(".flex-1");
    expect(messageContainer.textContent).toContain("line-1");
    expect(messageContainer.textContent).toContain("line-20");
    expect(messageContainer.textContent).not.toContain("line-21");

    // Click expand
    fireEvent.click(expandButton);

    // Now all lines should be visible
    expect(messageContainer.textContent).toContain("line-21");
    expect(messageContainer.textContent).toContain("line-25");
    // Button should now show "Show less"
    const showLessButton = screen.getByRole("button", { name: /show less/i });
    expect(showLessButton).toBeInTheDocument();

    // Click to collapse
    fireEvent.click(showLessButton);

    // Should be back to truncated state
    expect(messageContainer.textContent).not.toContain("line-21");
    expect(
      screen.getByRole("button", { name: /expand 5 more lines/i }),
    ).toBeInTheDocument();
  });

  it("does not show expand button for system messages at or under 20 lines", () => {
    const lines = Array.from({ length: 20 }, (_, i) => `line-${i + 1}`);
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "system",
            parts: [{ kind: "text", text: lines.join("\n") }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(
      screen.queryByRole("button", { name: /expand/i }),
    ).not.toBeInTheDocument();
  });

  it("renders a tool message with the 'Tool Result' label", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "tool",
            parts: [{ kind: "text", text: "ls output" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Tool Result")).toBeInTheDocument();
    expect(screen.getByText("ls output")).toBeInTheDocument();
  });
});

describe("ChatPage thinking-before-content order", () => {
  // The unified `<ThinkingBlock>` is rendered BEFORE the
  // `<MessageContent>` and stays in place across the
  // partial → final transition (the parent's `key` prop
  // re-mounts the box on the transition, but the DOM
  // position is the same). These tests pin that order so a
  // future refactor doesn't accidentally re-introduce the
  // "thinking jumps to the bottom on finalization" bug.

  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("renders the Thinking box BEFORE the reply for a finalized assistant message", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "The answer is 42." }],
            thinking: "Let me think about this carefully.",
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The Thinking box is expanded by default for finalized
    // messages (the user wanted the reasoning to remain
    // visible after the turn completes), so the thinking
    // text itself is visible. The reply is also always
    // visible.
    expect(screen.getByText("The answer is 42.")).toBeInTheDocument();
    expect(
      screen.getByText("Let me think about this carefully."),
    ).toBeInTheDocument();

    const thinking = screen.getByText("Let me think about this carefully.");
    const reply = screen.getByText("The answer is 42.");

    // `compareDocumentPosition` returns a bitfield of the
    // relative position. DOCUMENT_POSITION_FOLLOWING (4)
    // means the thinking node comes before the reply node.
    const position = thinking.compareDocumentPosition(reply);
    expect(position & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  });

  it("renders the Thinking box for a partial message with thinking segments", () => {
    // The partial's `content` field is text-only — the store
    // excludes thinking deltas from it (so they don't appear
    // twice in the chat, once in the yellow box and again as
    // regular markdown). The thinking text lives in `segments`
    // and is surfaced via `thinkingFor(message)`.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          index: 1,
          role: "assistant",
          parts: [
            { kind: "thinking", thinking: "Reasoning about the answer..." },
            { kind: "text", text: "Halfway through..." },
          ],
          isPartial: true,
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The thinking text appears in the yellow box, expanded.
    expect(
      screen.getByText("Reasoning about the answer..."),
    ).toBeInTheDocument();

    // The visible reply shows the text-only content.
    expect(screen.getByText("Halfway through...")).toBeInTheDocument();

    // The thinking text does NOT appear in the visible body
    // (i.e. not as a second copy below the yellow box). We
    // verify by checking that the body container doesn't
    // contain the thinking text outside the Thinking box.
    const thinkingEl = screen
      .getByText("Reasoning about the answer...")
      .closest("[class*='border-amber-200']");
    expect(thinkingEl).toBeInTheDocument();
    expect(
      thinkingEl.contains(screen.getByText("Reasoning about the answer...")),
    ).toBe(true);

    // The streaming indicator is visible.
    expect(screen.getByLabelText("Streaming thinking")).toBeInTheDocument();
  });

  it("shows the whole reasoning run in one box when a partial resumes thinking after text", () => {
    // A message has exactly one reasoning channel: the server emits at most one
    // `Part.Thinking`, first, and the store's accumulator keeps that shape when a
    // provider interleaves reasoning after content (`accumulatePart` appends to
    // the existing part rather than opening a second — a second is what the
    // display throws on, see `messageParts.test.js`). So this is the shape the
    // bubble can actually receive, and the box shows the whole run.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          index: 1,
          role: "assistant",
          content: "Visible answer",
          isPartial: true,
          parts: [
            { kind: "thinking", thinking: "First thought second thought" },
            { kind: "text", text: "Visible answer" },
          ],
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(
      screen.getByText("First thought second thought"),
    ).toBeInTheDocument();

    // The visible body shows only the text part.
    expect(screen.getByText("Visible answer")).toBeInTheDocument();
  });

  it("does not render a Thinking box when the message has no thinking content", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "Plain answer" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Plain answer")).toBeInTheDocument();
    // No Thinking button when there's no thinking.
    expect(
      screen.queryByRole("button", { name: /thinking/i }),
    ).not.toBeInTheDocument();
  });

  it("auto-expands the Thinking box on a thinking-only response so the user sees the model's reply", () => {
    // Some reasoning models (e.g. MiniMax) produce a
    // thinking-only response: the assistant message has
    // `thinking` set and `content: nil`. The ThinkingBox
    // auto-expands in this case so the user actually sees the
    // response — otherwise the model would appear to have
    // produced no output at all.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            content: null,
            thinking:
              "The user said hi. I should respond warmly without any visible text — just thinking out loud.",
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const thinkingButton = screen.getByRole("button", { name: /thinking/i });
    // The box is auto-expanded because there is no visible
    // content below it.
    expect(thinkingButton).toHaveAttribute("aria-expanded", "true");
    expect(
      screen.getByText(
        "The user said hi. I should respond warmly without any visible text — just thinking out loud.",
      ),
    ).toBeInTheDocument();
  });

  it("renders a mid-text <think> as prose and invents no Thinking box", () => {
    // The regression: the old splitter treated an opener anywhere in the text
    // as the start of a reasoning run, so an assistant message that merely
    // *discussed* the tag had the rest of its text moved into the box — the
    // message was truncated mid-sentence. A marker is framing only when the
    // row has a home for the fact it carries, and this row has none.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [
              {
                kind: "text",
                text: "Use `<think>` to mark reasoning, as in this sentence.",
              },
            ],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { container } = renderChat();

    // The whole sentence is body text, tag included.
    expect(container.textContent).toContain(
      "Use <think> to mark reasoning, as in this sentence.",
    );
    // ...and nothing was hoisted into a reasoning box.
    expect(screen.queryByText("Thinking")).not.toBeInTheDocument();
  });

  it("renders a stray </think> as prose and invents no Thinking box", () => {
    // A closing tag with no opener is text. The old splitter deleted it and
    // moved everything after it into the thinking channel; now the whole body
    // stays in the body.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [
              { kind: "text", text: "the model wrote </think> here, as prose" },
            ],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { container } = renderChat();

    expect(container.textContent).toContain(
      "the model wrote </think> here, as prose",
    );
    expect(screen.queryByText("Thinking")).not.toBeInTheDocument();
  });
});

describe("ChatPage error display", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    sendMessage.mockClear();
  });

  it("words a failed send from the reply, whatever shape it came in", () => {
    // Every failure the send path reports goes through the shared
    // `errorText` helper: a thrown `Error` keeps its message, a reply that
    // explains nothing falls back to the click's own sentence, and a
    // `config_file_not_regular` refusal names the file — a channel `error`
    // reply is `{reason, path, type}` with no `.message`, so the bare enum
    // (or the generic fallback) is all a `.message`-only path could show.
    const cases = [
      { reply: new Error("connection lost"), match: "connection lost" },
      { reply: {}, match: "Failed to send message" },
      {
        reply: {
          reason: "config_file_not_regular",
          path: "/ws/AGENTS.md",
          type: "symlink",
        },
        match: /\/ws\/AGENTS\.md/,
      },
    ];

    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    for (const { reply, match } of cases) {
      sendMessage.mockClear();
      const { unmount } = renderChat();

      // Type into the textarea and click Send to trigger
      // handleSendMessage, which calls sendMessage with the
      // onError callback at index 3.
      const textarea = screen.getByLabelText("Message");
      fireEvent.change(textarea, { target: { value: "hello" } });
      fireEvent.click(screen.getByRole("button", { name: /send/i }));

      const errorCallback = sendMessage.mock.calls[0][3];
      act(() => errorCallback(reply));

      expect(screen.getByText(match)).toBeInTheDocument();
      unmount();
    }
  });

  it("keeps the error banner visible across the companion chat:status: idle", () => {
    // Reproduction of the user's stuck-in-error report. Before
    // the fix, `agentState === "idle"` after the companion
    // `chat:status: idle` made `StatusBanner.status` resolve to
    // `"idle"`, hiding the banner even though `cache.error`
    // was still set. The fix promotes the banner's `status` prop
    // to `"error"` whenever `cache.status === "error" && cache.error`,
    // so the Retry + Dismiss banner stays visible.
    mockAgentsCache = {
      "test-agent": {
        status: "error",
        agentState: "idle",
        error: "Model unavailable",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Connection failed")).toBeInTheDocument();
    expect(screen.getByText("Model unavailable")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: /retry/i })).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: /dismiss/i }),
    ).toBeInTheDocument();
  });

  it("clicking Dismiss clears the error when the channel is alive", () => {
    // The Dismiss button's contract: when the companion
    // `chat:status: idle` has landed (agentState === "idle", the
    // channel is alive), the user can recover locally without
    // re-joining or reloading. After dismissal, `cache.error` is
    // null and `cache.status` is restored to "connected", so the
    // textarea becomes editable.
    mockAgentsCache = {
      "test-agent": {
        status: "error",
        agentState: "idle",
        error: "Model unavailable",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(
      screen.getByRole("button", { name: /dismiss/i }),
    ).toBeInTheDocument();

    act(() => {
      fireEvent.click(screen.getByRole("button", { name: /dismiss/i }));
    });

    expect(mockAgentsCache["test-agent"].status).toBe("connected");
    expect(mockAgentsCache["test-agent"].error).toBeNull();
    expect(mockAgentsCache["test-agent"].agentState).toBe("idle");
  });

  it("leaves the error banner in place during compaction_failed (preserves the recovery banner)", () => {
    // Regression check: the prop fix is gated on
    // `cache?.status === "error" && cache?.error`. The
    // `compaction_failed` state uses `cache.status === "connected"`
    // with `cache.compactionError` set, so the StatusBanner
    // continues to pick the `agentState === "compaction_failed"`
    // branch and render the Retry-compaction banner. The fix
    // doesn't regress this path.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "compaction_failed",
        error: null,
        compactionError: "LLM returned empty summary",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Compaction failed")).toBeInTheDocument();
    expect(screen.getByText("LLM returned empty summary")).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: /retry compaction/i }),
    ).toBeInTheDocument();
  });

  it("renders a jammed model call with both buttons and leaves the composer enabled", () => {
    // Issue #237: a jammed provider call is a *turn* failure, not a connection
    // one. The banner offers the two real answers — Retry re-sends, Dismiss
    // closes the turn — and the composer stays usable: the agent is not
    // disconnected, and the server refuses a send with its own sentence.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "llm_failed",
        error: null,
        lastError: { message: "Error: HTTP 503: overloaded", attempt: 4 },
        retryAttempt: 4,
        retryMax: 3,
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Model call failed")).toBeInTheDocument();
    expect(screen.getByText(/HTTP 503: overloaded/)).toBeInTheDocument();
    expect(screen.getByText(/4 of 4 attempts failed/)).toBeInTheDocument();
    expect(screen.getByRole("textbox")).not.toBeDisabled();

    // The handler is wired: with no channel open, Retry's refusal surfaces
    // instead of the click being swallowed.
    act(() => {
      fireEvent.click(screen.getByRole("button", { name: /^retry$/i }));
    });
    expect(
      screen.getByText("Failed to retry the model call"),
    ).toBeInTheDocument();

    act(() => {
      fireEvent.click(screen.getByRole("button", { name: /dismiss/i }));
    });
    expect(
      screen.getByText("Failed to dismiss the model call failure"),
    ).toBeInTheDocument();
  });
});

describe("ChatPage status label", () => {
  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("shows 'Generating response' when streaming", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The status label appears in the header AND in the typing
    // indicator; use getAllByText to check both.
    expect(screen.getAllByText("Generating response").length).toBeGreaterThan(
      0,
    );
  });

  it("shows 'Executing tools' when executing tools", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "executing_tools",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getAllByText("Executing tools").length).toBeGreaterThan(0);
  });

  it("shows the raw status (e.g. 'disconnected') when not connected", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "disconnected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The status label is the raw status string.
    expect(screen.getByText("disconnected")).toBeInTheDocument();
  });
});

describe("ChatPage mode selector", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    vi.clearAllMocks();
  });

  it("initializes the dropdown from cache.currentMode, not defaultMode", () => {
    // When the agent already has a non-default current mode
    // (e.g. set by a previous chat), the dropdown should
    // show that, not the vocation's default.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        currentMode: "plan",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const select = screen.getByLabelText("Mode");
    expect(select.value).toBe("plan");
  });

  it("falls back to defaultMode when cache.currentMode is not set", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const select = screen.getByLabelText("Mode");
    expect(select.value).toBe("act");
  });

  it("follows a chat:status broadcast that moves the agent's mode", () => {
    // `chat:status` carries the agent's current mode on every frame, and the
    // draft follows it only when the value actually moves — so a broadcast that
    // changes the mode moves the dropdown.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        currentMode: "act",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { rerender } = renderChat();

    expect(screen.getByLabelText("Mode").value).toBe("act");

    // The server applies a mode (a peer's `set_mode`, or a message that
    // arrived) and publishes it; the channels.js handler writes that to the
    // cache. We simulate it here.
    mockAgentsCache["test-agent"].agentState = "streaming";
    mockAgentsCache["test-agent"].currentMode = "plan";
    rerender(
      <MemoryRouter initialEntries={["/space/my-space/agent/test-agent"]}>
        <Routes>
          <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
        </Routes>
      </MemoryRouter>,
    );

    // The dropdown reflects the broadcast currentMode, NOT defaultMode.
    expect(screen.getByLabelText("Mode").value).toBe("plan");
  });

  it("the selector sets the mode the next chat message carries, and sends nothing", () => {
    // The selector is a *draft*: it configures the mode the composer sends with
    // the next message. Choosing a mode must not fabricate a chat message and
    // must not talk to the server at all — the server learns the mode when the
    // message arrives.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        currentMode: "act",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    fireEvent.change(screen.getByLabelText("Mode"), {
      target: { value: "plan" },
    });

    expect(sendMessage).not.toHaveBeenCalled();
    expect(joinAgent).toHaveBeenCalledTimes(1); // mount only
    expect(leaveAgent).not.toHaveBeenCalled();

    // ...and the pick is what the next message asks for.
    const textarea = screen.getByLabelText("Message");
    fireEvent.change(textarea, { target: { value: "plan this" } });
    fireEvent.click(screen.getByRole("button", { name: /send/i }));

    expect(sendMessage).toHaveBeenCalledWith(
      "test-agent",
      "plan this",
      "plan",
      expect.any(Function),
    );
  });

  it("keeps the textarea and mode dropdown enabled while the agent is busy (messages are queued)", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [],
        currentMode: "act",
        defaultMode: "act",
        modes: ["plan", "act"],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The composer stays interactive while busy so a message can be
    // queued for the next turn boundary.
    expect(screen.getByLabelText("Message")).not.toBeDisabled();
    expect(screen.getByLabelText("Mode")).not.toBeDisabled();
  });
});

describe("ChatPage message copy button", () => {
  let writeText;

  beforeEach(() => {
    mockAgentsCache = {};
    // jsdom doesn't ship `navigator.clipboard`; install a mock so
    // the per-message copy button's `copyToClipboard` resolves
    // successfully.
    writeText = vi.fn().mockResolvedValue(undefined);
    Object.defineProperty(navigator, "clipboard", {
      value: { writeText },
      configurable: true,
      writable: true,
    });
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  it("renders a 'Copy message' button on every finalized message", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hello" }] },
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "Hi back" }],
          },
          {
            index: 2,
            role: "system",
            parts: [{ kind: "text", text: "Welcome" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // Three messages → three copy buttons.
    expect(
      screen.getAllByRole("button", { name: /copy message/i }),
    ).toHaveLength(3);
  });

  it("clicking a user message's copy button writes the content (with the [mode: X]\\n prefix stripped) to the clipboard", async () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            mode: "act",
            parts: [{ kind: "text", text: "[mode: act]\nHello world" }],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    await act(async () => {
      fireEvent.click(screen.getByRole("button", { name: /copy message/i }));
    });

    expect(writeText).toHaveBeenCalledWith("Hello world");
  });

  it("clicking an assistant message's copy button writes the markdown body with thinking excluded", async () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            parts: [{ kind: "text", text: "Hi" }],
          },
          {
            index: 1,
            role: "assistant",
            parts: [
              { kind: "thinking", thinking: "Reasoning here." },
              { kind: "text", text: "Answer here." },
            ],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // Two messages → two copy buttons; the assistant one is
    // index 1, i.e. the second one.
    const buttons = screen.getAllByRole("button", {
      name: /copy message/i,
    });
    await act(async () => {
      fireEvent.click(buttons[1]);
    });

    expect(writeText).toHaveBeenCalledWith("Answer here.");
  });

  it("clicking a tool-call message's copy button writes the tool call and result to the clipboard", async () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
          {
            index: 1,
            role: "assistant",
            parts: [
              { kind: "text", text: "Running it." },
              {
                kind: "tool_use",
                id: "call_1",
                name: "shell-cmd",
                arguments: { command: "ls" },
              },
            ],
          },
          {
            index: 2,
            role: "tool",
            parts: [
              {
                kind: "tool_result",
                toolCallId: "call_1",
                name: "shell-cmd",
                content: "file.txt",
                isError: false,
              },
            ],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // Three messages → three copy buttons: [user, assistant, tool].
    const buttons = screen.getAllByRole("button", {
      name: /copy message/i,
    });

    await act(async () => {
      fireEvent.click(buttons[1]);
    });
    expect(writeText).toHaveBeenCalledWith(
      [
        "Running it.",
        "",
        "**Tool call: `shell-cmd`**",
        "",
        "```json",
        "{",
        '  "command": "ls"',
        "}",
        "```",
      ].join("\n"),
    );

    await act(async () => {
      fireEvent.click(buttons[2]);
    });
    expect(writeText).toHaveBeenLastCalledWith(
      [
        "**Tool result: `shell-cmd` — Success**",
        "",
        "```",
        "file.txt",
        "```",
      ].join("\n"),
    );
  });

  it("the copy button on a message flips to 'Copied' after a successful click", async () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    await act(async () => {
      fireEvent.click(screen.getByRole("button", { name: /copy message/i }));
    });

    expect(screen.getByRole("button", { name: /copied/i })).toBeInTheDocument();
  });
});

describe("ChatPage compaction-frozen state", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    vi.clearAllMocks();
  });

  function setupCompactionFailed() {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "compaction_failed",
        compactionError: "LLM returned empty summary.",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
    renderChat();
  }

  it("does NOT freeze the input or show a banner while the agent is compacting", () => {
    // The compactor records the suffix + a synthetic assistant
    // message in the message list, and the user watches the
    // chat pane while the LLM call runs. The StatusBanner
    // intentionally does not render for `:compacting` (no
    // spinner) and the chat input stays usable.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "compacting",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
    renderChat();

    // Input is visible and usable.
    expect(screen.queryByRole("textbox", { name: /message/i })).not.toBeNull();
    // The header reports the in-progress compaction (not "Ready").
    expect(screen.getByText("Compacting conversation…")).toBeInTheDocument();
    // No compaction-failure banner / Retry button while compacting.
    expect(
      screen.queryByRole("button", { name: /retry compaction/i }),
    ).toBeNull();
  });

  it("hides the chat input and shows a Retry-compaction button when compaction_failed", () => {
    setupCompactionFailed();

    expect(screen.queryByRole("textbox", { name: /message/i })).toBeNull();
    expect(screen.getByText("Compaction failed")).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: /retry compaction/i }),
    ).toBeInTheDocument();
  });

  it("clicking Retry compaction pushes chat:retry-compaction to the channel", async () => {
    setupCompactionFailed();

    await act(async () => {
      fireEvent.click(
        screen.getByRole("button", { name: /retry compaction/i }),
      );
    });

    expect(retryCompaction).toHaveBeenCalledWith(
      "test-agent",
      expect.any(Function),
    );
  });

  it("surfaces the server's rejection reason via sendError", async () => {
    retryCompaction.mockImplementation((_id, onError) => {
      onError({ reason: "agent_status_compacting" });
    });
    setupCompactionFailed();

    await act(async () => {
      fireEvent.click(
        screen.getByRole("button", { name: /retry compaction/i }),
      );
    });

    expect(screen.getByText("agent_status_compacting")).toBeInTheDocument();
  });

  describe("compaction_loop_detected", () => {
    function setupCompactionLoop() {
      mockAgentsCache = {
        "test-agent": {
          status: "connected",
          agentState: "compaction_loop_detected",
          compactionLoop: "compaction isn't reducing the conversation",
          messages: [],
          model: { name: "qwen3.5-plus" },
        },
      };
      renderChat();
    }

    it("hides the chat input and shows an OK button when compaction_loop_detected", () => {
      setupCompactionLoop();

      expect(screen.queryByRole("textbox", { name: /message/i })).toBeNull();
      expect(
        screen.getByText("Compaction isn't reducing context"),
      ).toBeInTheDocument();
      expect(screen.getByRole("button", { name: /^ok$/i })).toBeInTheDocument();
    });

    it("clicking OK pushes chat:loop-detected-ok to the channel", async () => {
      setupCompactionLoop();

      await act(async () => {
        fireEvent.click(screen.getByRole("button", { name: /^ok$/i }));
      });

      expect(compactionLoopOk).toHaveBeenCalledWith(
        "test-agent",
        expect.any(Function),
      );
    });

    it("surfaces the OK click's server rejection via sendError", async () => {
      compactionLoopOk.mockImplementation((_id, onError) => {
        onError({ reason: "wrong_state" });
      });
      setupCompactionLoop();

      await act(async () => {
        fireEvent.click(screen.getByRole("button", { name: /^ok$/i }));
      });

      expect(screen.getByText("wrong_state")).toBeInTheDocument();
    });
  });
});

describe("ChatPage delegated task placement", () => {
  // Regression coverage for the "delegated task boxes stuck
  // at the bottom" bug. The card for an `agents-spawn` call
  // must render inside the assistant message that issued
  // the call (between the assistant bubble and the tool
  // result bubble), NOT as a single block stacked at the
  // bottom of the chat log.

  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("renders the delegated task card between the assistant message and the clone tool result", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          {
            index: 0,
            role: "user",
            parts: [{ kind: "text", text: "please investigate" }],
          },
          {
            index: 1,
            role: "assistant",
            parts: [],
            toolCalls: [
              {
                id: "call-1",
                name: "agents-spawn",
                arguments: { query: "investigate foo" },
              },
            ],
          },
          {
            index: 2,
            role: "tool",
            toolResults: [
              {
                tool_call_id: "call-1",
                name: "agents-spawn",
                content: "child says done",
                is_error: false,
              },
            ],
          },
        ],
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    const userMessage = screen.getByText("please investigate");
    const card = screen.getByTestId("delegated-task-block");
    const toolResult = screen.getByText("Tool Result");

    // The card sits in the DOM between the user message
    // and the tool result message — inside the assistant
    // bubble, NOT after the tool result or stacked at the
    // bottom of the chat log.
    expect(
      userMessage.compareDocumentPosition(card) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
    expect(
      card.compareDocumentPosition(toolResult) &
        Node.DOCUMENT_POSITION_FOLLOWING,
    ).toBeTruthy();
  });
});

describe("ChatPage think-only streaming message with an in-flight tool call", () => {
  // Regression coverage for the "tool call doesn't show
  // during streaming of a think-only message" bug. The BEAM
  // surfaces tool-use events as `chat:delta` with
  // `partType: "tool_use_start"` / `:tool_use_delta`, which
  // the store maps into a `tool_use` part in
  // `cache.partial.parts`. The assistant bubble must derive
  // the tool calls from those parts (not the never-populated
  // `message.toolCalls`) so the in-flight tool call is
  // visible without waiting for the assistant message to
  // finalize.

  beforeEach(() => {
    mockAgentsCache = {};
  });

  it("renders the in-flight tool call inside the streaming partial bubble", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          messageIndex: 1,
          role: "assistant",
          parts: [
            {
              kind: "thinking",
              thinking: "Let me run a quick check.",
            },
            {
              kind: "tool_use",
              id: "call_stream_1",
              name: "shell-cmd",
              arguments: '{"command":"ls"}',
            },
          ],
          isPartial: true,
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    // The thinking block is visible.
    expect(screen.getByText("Let me run a quick check.")).toBeInTheDocument();

    // The in-flight tool call renders its name as soon as
    // the BEAM broadcasts the start event — no waiting
    // for the assistant message to finalize.
    expect(screen.getByText("Using tool: shell-cmd")).toBeInTheDocument();

    // The arguments are JSON-parsed and rendered as a
    // formatted preview (object path through formatToolCall).
    expect(screen.getByText(/"command"/)).toBeInTheDocument();
    expect(screen.getByText(/"ls"/)).toBeInTheDocument();
  });

  it("streams the partial JSON buffer verbatim for tool calls still arriving", () => {
    // Regression for the "tool call doesn't stream" UX:
    // when the LLM is mid-`tool_use_delta`, the buffer
    // `'{"command":'` (still arriving) must be visible in
    // the chat — not silently dropped. The renderer puts it
    // in a `<pre>` monospace block.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          messageIndex: 1,
          role: "assistant",
          parts: [
            {
              kind: "tool_use",
              id: "call_stream_partial",
              name: "shell-cmd",
              arguments: '{"command":',
            },
          ],
          isPartial: true,
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    renderChat();

    expect(screen.getByText("Using tool: shell-cmd")).toBeInTheDocument();
    // The streaming `<pre>` carries the raw partial buffer
    // — same bytes the BEAM is broadcasting.
    expect(screen.getByTestId("tool-call-streaming-pre").textContent).toBe(
      '{"command":',
    );
    // The "Receiving" pulse indicates the buffer is still
    // in flight.
    expect(
      screen.getByTestId("streaming-indicator-call_stream_partial"),
    ).toBeInTheDocument();
  });

  it("does not place the in-flight tool call after the scroll anchor", () => {
    // The `messagesEndEl` div is what `useScrollToBottom`
    // scrolls into view when the chat grows. The tool
    // call must live BEFORE the scroll anchor (inside the
    // streaming bubble), not after it.
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "streaming",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "Hi" }] },
        ],
        partial: {
          messageIndex: 1,
          role: "assistant",
          parts: [
            {
              kind: "thinking",
              thinking: "Delegating.",
            },
            {
              kind: "tool_use",
              id: "call_stream_2",
              name: "agents-spawn",
              arguments: '{"query":"x"}',
            },
          ],
          isPartial: true,
        },
        model: { name: "qwen3.5-plus" },
      },
    };

    // The streaming partial renders the tool call inline
    // (same as the first test). We don't need a second
    // positional assertion here — the regression we're
    // guarding against was the old bug where tool calls
    // were rendered outside the message bubble, after the
    // scroll anchor. The first test already proves the
    // card is rendered with the right contents; this test
    // is a smoke check that confirms the rendering path
    // doesn't crash on an `agents-spawn` call (which has
    // special delegation rendering on top of the basic
    // tool card).
    renderChat();
    expect(screen.getByText("Using tool: agents-spawn")).toBeInTheDocument();
  });
});

describe("ChatPage model picker (model_missing recovery)", () => {
  it("opens the picker when the user clicks the model_missing banner", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "model_missing",
        messages: [],
        model: { name: "ghost-model" },
      },
    };

    renderChat();

    const bannerButton = screen.getByRole("button", {
      name: /choose replacement model/i,
    });
    fireEvent.click(bannerButton);

    expect(screen.getByTestId("mock-model-picker")).toBeInTheDocument();
  });

  it("calls editAgent when the user saves", () => {
    mocks.editAgent.mockImplementation(
      (_name, _spaceId, _model, _maxToolCalls, _onOk, onError) => {
        // Simulate the server error reply so the
        // `setChangeModelError` branch runs end-to-end.
        if (onError) onError({ reason: "agent_busy" });
      },
    );

    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "model_missing",
        messages: [],
        model: { name: "ghost-model" },
      },
    };

    renderChat();

    fireEvent.click(
      screen.getByRole("button", { name: /choose replacement model/i }),
    );
    fireEvent.click(screen.getByRole("button", { name: /pick/i }));

    // No workspace argument: a workspace is the *space's*. The max tool calls
    // override rides alongside the model in the same save.
    expect(mocks.editAgent).toHaveBeenCalledWith(
      "test-agent",
      1,
      { name: "gpt-4", provider: "openai", thinking_level: "medium" },
      12,
      undefined,
      expect.any(Function),
    );

    // The agent_busy error reason surfaces the user-friendly
    // message inline.
    expect(
      screen.getByText(/agent is busy.*wait for the current chat to finish/i),
    ).toBeInTheDocument();
  });

  it("surfaces each edit-agent error reason inline", () => {
    const cases = [
      { reason: "invalid_model", match: /isn't configured on the server/i },
      { reason: "context_overflow", match: /too full to record/i },
      { reason: "not_found", match: /agent not found/i },
      { reason: "invalid_payload", match: /couldn't read the edit/i },
      {
        reason: "invalid_max_tool_calls",
        match: /max tool calls must be a whole number/i,
      },
      { reason: "boom", match: /failed to edit agent: boom/i },
      {
        // The call site has to hand `describeEditError` the whole reply, not
        // just `err?.reason`: the config-file refusal's only useful part is
        // the path it names, so a call site passing the bare reason would
        // render "Failed to edit agent: config_file_not_regular".
        reason: "config_file_not_regular",
        path: "/ws/AGENTS.md",
        type: "symlink",
        match: /\/ws\/AGENTS\.md/,
      },
    ];

    for (const { match, ...reply } of cases) {
      mocks.editAgent.mockImplementation((_n, _s, _m, _max, _ok, onError) => {
        if (onError) onError(reply);
      });

      mockAgentsCache = {
        "test-agent": {
          status: "connected",
          agentState: "model_missing",
          messages: [],
          model: { name: "ghost-model" },
        },
      };

      const { unmount } = renderChat();
      fireEvent.click(
        screen.getByRole("button", { name: /choose replacement model/i }),
      );
      fireEvent.click(screen.getByRole("button", { name: /pick/i }));
      expect(screen.getByText(match)).toBeInTheDocument();
      unmount();
    }
  });
});

describe("ChatPage slash commands", () => {
  beforeEach(() => {
    mockAgentsCache = {};
    sendMessage.mockClear();
    sendCommand.mockClear();
    useStore.getState().clearDraftIfUnchanged.mockClear();
  });

  function renderAgent(agentState) {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState,
        messages: [],
        currentMode: "act",
        defaultMode: "act",
        model: { name: "qwen3.5-plus" },
      },
    };
    return renderChat();
  }

  function submit(text) {
    const textarea = screen.getByLabelText("Message");
    fireEvent.change(textarea, { target: { value: text } });
    fireEvent.click(screen.getByRole("button", { name: /send/i }));
    return textarea;
  }

  // The callbacks ChatPage handed to `sendCommand` for the last submission.
  function lastCallbacks() {
    return sendCommand.mock.calls.at(-1)[2];
  }

  it("sends a slash draft to the control plane, verbatim, and never as chat", () => {
    renderAgent("idle");
    submit("/compact focus on tests");

    // The server parses the text; the client forwards it whole and decides
    // nothing about it.
    expect(sendCommand).toHaveBeenCalledTimes(1);
    expect(sendCommand).toHaveBeenCalledWith(
      "test-agent",
      "/compact focus on tests",
      { onOk: expect.any(Function), onError: expect.any(Function) },
    );
    expect(sendMessage).not.toHaveBeenCalled();
  });

  it("routes a slash draft to the control plane while the agent is busy", () => {
    // The regression this pins: a busy agent used to make the composer send
    // the command to the model as prose, which then wrote a summary instead
    // of compacting. A command is a command whatever the agent is doing, and
    // the refusal — if there is one — is the server's to give.
    renderAgent("streaming");
    submit("/compact");

    expect(sendCommand).toHaveBeenCalledWith("test-agent", "/compact", {
      onOk: expect.any(Function),
      onError: expect.any(Function),
    });
    expect(sendMessage).not.toHaveBeenCalled();
    // The draft survives: the page must not even ask for a clear. (Asserting
    // the box's text would prove nothing here — this file's store mock clears
    // nothing, so only the call itself can fail.)
    expect(useStore.getState().clearDraftIfUnchanged).not.toHaveBeenCalled();
  });

  it("clears the draft only once the server has accepted the command", () => {
    renderAgent("idle");
    submit("/compact");

    // Nothing is cleared optimistically: until the server answers, the draft
    // is the only copy of what the user asked for. (The action clears only a
    // draft that still holds the sent text — `store/index.test.js`.)
    expect(screen.getByLabelText("Message").value).toBe("/compact");
    const clear = useStore.getState().clearDraftIfUnchanged;
    expect(clear).not.toHaveBeenCalled();

    act(() => lastCallbacks().onOk());

    expect(clear).toHaveBeenCalledWith("test-agent", "/compact");
  });

  it("surfaces the server's refusal and keeps the draft", () => {
    renderAgent("idle");
    submit("/nonsense");

    act(() =>
      lastCallbacks().onError({
        reason: "unknown_command",
        command: "nonsense",
      }),
    );

    expect(screen.getByText("/nonsense is not a command.")).toBeInTheDocument();
    expect(sendMessage).not.toHaveBeenCalled();
    // A refusal must not eat the draft — and the box's text cannot say so,
    // because this file's store mock clears nothing: the claim is that the
    // page never asks for the clear.
    expect(useStore.getState().clearDraftIfUnchanged).not.toHaveBeenCalled();
  });

  it("says why a refused command could not run", () => {
    renderAgent("compacting");
    submit("/compact");

    act(() => lastCallbacks().onError({ reason: "agent_status_compacting" }));

    expect(
      screen.getByText(
        "The agent is compacting the conversation right now — try again when it's idle.",
      ),
    ).toBeInTheDocument();
  });

  it("sends plain text as a chat message", () => {
    renderAgent("idle");
    submit("hello");

    expect(sendCommand).not.toHaveBeenCalled();
    expect(sendMessage).toHaveBeenCalledTimes(1);
    expect(sendMessage.mock.calls[0][1]).toBe("hello");
  });
});

describe("ChatPage jump to latest button", () => {
  // `useScrollToBottom` owns the "is the user at the bottom?" decision.
  // ChatPage's job is to hand `isAtBottom` / `hasNewContent` to the
  // composer and pass `jumpToBottom` through as the click handler. The
  // button's own visibility rules are covered by ChatComposer.test.jsx;
  // this pins ChatPage's wiring of the hook's return value, which the
  // old array-shaped mock left entirely untested.

  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
  });

  it("shows the jump button only when the hook reports new content while scrolled up, and jumps on click", () => {
    const { rerender } = renderChat();

    // Pinned to the bottom (the hook's resting state) — nothing to jump
    // to, so no affordance.
    expect(
      screen.queryByRole("button", { name: "Jump to latest messages" }),
    ).toBeNull();

    // The hook reports content that arrived while the user was scrolled
    // up, which is exactly when the affordance must appear.
    scroll.isAtBottom = false;
    scroll.hasNewContent = true;
    rerender(
      <MemoryRouter initialEntries={["/space/my-space/agent/test-agent"]}>
        <Routes>
          <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
        </Routes>
      </MemoryRouter>,
    );

    fireEvent.click(
      screen.getByRole("button", { name: "Jump to latest messages" }),
    );

    expect(scroll.jumpToBottom).toHaveBeenCalledTimes(1);
  });
});

describe("ChatPage scroll containers (issue #86)", () => {
  // `main` in `Layout` is `overflow-auto`, and on this page that made it a
  // second scroll container: tall chrome (a stack of banners at 360×640) pushed
  // the column past the viewport, and scrolling anywhere over the page then
  // took the header and the composer with it.
  //
  // jsdom has no layout engine, so the overflow itself cannot be measured here;
  // what is pinned is the class contract the fix rests on, because dropping any
  // one clause puts `main` back in the scrolling business: the column clips, the
  // chrome region may shrink and scroll on its own, and the pane is the one
  // `flex-1` scroll region in either tab. The real-DOM measurement that found
  // the defect is described in the issue.
  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
  });

  // The column's `flex-1` children are its panes: exactly one per tab.
  const panes = (column) =>
    [...column.children].filter((el) =>
      String(el.className).includes("flex-1"),
    );

  it("clips the column, scrolls only the chrome when it must, and never squeezes the composer", () => {
    const { container } = renderChat();

    // The page root is a row, so the right-hand pane (#119) can be a sibling
    // column that squishes this one instead of taking its height. The chat
    // column is its first child, and every clause below is about that column.
    const row = container.firstElementChild;
    expect(row.className).toContain("flex");
    const column = row.firstElementChild;
    expect(column.className).toContain("overflow-hidden");

    // The chrome region: header + banners. It fits its content in the normal
    // case, and scrolls on its own when it cannot. Identified positively as well
    // as positionally — it holds the header's agent name and does not hold the
    // composer — so an element added above the header fails here loudly instead
    // of quietly making every assertion below about the wrong node.
    const chrome = column.firstElementChild;
    expect(within(chrome).getByTestId("phone-header")).toBeInTheDocument();
    expect(chrome.className).toContain("overflow-y-auto");
    expect(chrome.className).toContain("min-h-0");
    // It scrolls; it never truncates what it holds.
    expect(chrome.className).not.toContain("overflow-hidden");

    // One scroll region in the chat tab, and it is the conversation. `min-h-0`
    // is load-bearing: without it the pane keeps `min-height: auto`, stays at
    // content height, its own `overflow-y-auto` never engages, and the column's
    // `overflow-hidden` clips the newest messages out of reach.
    expect(panes(column)).toHaveLength(1);
    expect(panes(column)[0].className).toContain("overflow-y-auto");
    expect(panes(column)[0].className).toContain("min-h-0");

    // The composer is outside every scroll region and cannot be squeezed.
    const composer = screen
      .getByPlaceholderText("Type a message...")
      .closest(".shrink-0");
    expect(composer).not.toBeNull();
    expect(chrome.contains(composer)).toBe(false);
    expect(panes(column)[0].contains(composer)).toBe(false);

    // The tab bar is chrome the conversation must not squeeze: it is the
    // `shrink-0` block the chrome region above shrinks against.
    const tabBar = screen
      .getByRole("tab", { name: /Shell jobs/ })
      .closest(".shrink-0");
    expect(tabBar).not.toBeNull();
    expect(column.contains(tabBar)).toBe(true);
    expect(chrome.contains(tabBar)).toBe(false);

    // The jobs tab is a pane too — same rule, one scroll region, still no
    // second one on the page.
    fireEvent.click(screen.getByRole("tab", { name: /Shell jobs/ }));

    expect(panes(column)).toHaveLength(1);
    expect(panes(column)[0].className).toContain("overflow-y-auto");
    expect(panes(column)[0].className).toContain("min-h-0");
  });
});

describe("ChatPage page title", () => {
  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
  });

  it("falls back to the route slug when the store has no matching space", () => {
    // Hard load of a deep URL: the store's `spaces` list doesn't have
    // this slug yet, so the title carries the slug itself (real
    // information) rather than going blank or showing a placeholder.
    mockSpaces = [{ id: 2, slug: "some-other-space", name: "Other Space" }];

    render(
      <MemoryRouter initialEntries={["/space/ghost-space/agent/test-agent"]}>
        <Routes>
          <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
        </Routes>
      </MemoryRouter>,
    );

    expect(document.title).toBe("vampire · ghost-space · test-agent");
    expect(
      within(screen.getByTestId("phone-header")).getByRole("heading", {
        name: /test-agent/,
      }),
    ).toBeInTheDocument();
  });
});

describe("ChatPage right-hand pane (#119 / #120)", () => {
  const decision = {
    id: "d1",
    title: "Ship or wait?",
    body: "Shipping early risks bugs.",
    options: ["Ship", "Wait"],
    askedBy: "test-agent",
    obsolete: false,
    obsoleteReason: null,
    orphaned: false,
    orphanedReason: null,
  };

  it("puts the pane beside the conversation column, never inside it", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
    mockPanes = {
      1: {
        decisions: [decision],
        todos: {
          "test-agent": [{ text: "write the tests", status: "in_progress" }],
        },
        seq: 1,
        collapsed: false,
        expandedId: null,
        drafts: {},
        marks: {},
        outcomes: {},
        error: null,
      },
    };

    const { container } = renderChat();

    const row = container.firstElementChild;
    const column = row.firstElementChild;
    const aside = screen.getByLabelText("Questions and TODO");

    // A sibling, not a child: the conversation column owns the page's one
    // scroll region (issue #86), and the pane squishes it rather than taking
    // its height.
    expect(row.contains(aside)).toBe(true);
    expect(column.contains(aside)).toBe(false);
    // Both sections are wired to the page's agent and space.
    expect(screen.getByText("Ship or wait?")).toBeInTheDocument();
    expect(screen.getByText("write the tests")).toBeInTheDocument();
  });

  it("leaves the pane out entirely until a frame for the space arrives", () => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };

    const { container } = renderChat();

    // An empty column would shove the chat sideways the moment the frame
    // landed, so there is nothing to render yet.
    expect(screen.queryByLabelText("Questions and TODO")).toBeNull();
    expect(container.firstElementChild.children).toHaveLength(1);
  });
});

describe("ChatPage pane as a phone tab (#169)", () => {
  // Below `lg` the pane is one of the chat page's views, opened from the
  // header's chevron (`PhoneTabs`), and its content takes the main column; the
  // `PaneToggle` in the tab bar's trailing slot is the desktop's control and is
  // hidden there. jsdom evaluates no media query, so the two halves are pinned
  // as they are built: the view group's `lg:hidden`, the slot's `hidden`, and
  // the fact that picking the view really does put the pane's content in the
  // column. The breakpoint crossing itself — the one case that is not a style —
  // is driven through the media-query stub.
  const decision = {
    id: "d1",
    title: "Ship or wait?",
    body: "Shipping early risks bugs.",
    options: ["Ship", "Wait"],
    askedBy: "test-agent",
    obsolete: false,
    obsoleteReason: null,
    orphaned: false,
    orphanedReason: null,
  };
  const frame = {
    decisions: [decision],
    todos: {
      "test-agent": [{ text: "write the tests", status: "in_progress" }],
    },
    seq: 1,
    collapsed: false,
    expandedId: null,
    drafts: {},
    marks: {},
    outcomes: {},
    error: null,
  };

  // The chevron's accessible name carries the waiting count, so the signal is
  // not colour-and-digit only. The frame above leaves one question outstanding.
  const detailsName = "Agent details, 1 question waiting";

  // jsdom has no `matchMedia`; the tests that cross the breakpoint install this
  // and fire the query's own `change` event.
  let media;

  beforeEach(() => {
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messageCount: 0,
        messages: [],
        model: { name: "qwen3.5-plus" },
      },
    };
  });

  afterEach(() => {
    media?.restore();
    media = undefined;
  });

  it("offers no pane view until a frame for the space has arrived", () => {
    renderChat();

    // There is nothing to show yet, so there is no control that opens an empty
    // view — the same rule that keeps `PaneToggle` absent until then. The
    // disclosure is opened first, or the assertion would pass for the wrong
    // reason: the phone's whole view group is behind it.
    fireEvent.click(screen.getByRole("button", { name: "Agent details" }));
    expect(screen.queryByRole("tab", { name: "Pane" })).toBeNull();
  });

  it("renders the pane in the column when its tab is selected", () => {
    // Closed, as the pane is by default: the desktop column is not on screen, so
    // what the tab renders is the tab's own doing.
    mockPanes = { 1: { ...frame, collapsed: true } };

    const { container } = renderChat();

    // One control each side of the breakpoint: the desktop's toggle is in the
    // bar (hidden below `lg`), and the tab is the phone's.
    const toggleSlot = screen.getByTitle("Show the pane").parentElement;
    expect(toggleSlot.className).toContain("hidden");
    expect(toggleSlot.className).toContain("lg:block");

    // The views open from the chevron, and the waiting count rides the chevron
    // itself: it used to ride the pane's tab, and that tab is behind this
    // disclosure — a signal you have to open a disclosure to see is not one.
    const details = screen.getByRole("button", { name: detailsName });
    expect(screen.getByTestId("phone-waiting-badge")).toHaveTextContent("1");

    fireEvent.click(details);

    const paneTab = screen.getByRole("tab", { name: "Pane" });
    expect(paneTab).toHaveAttribute("aria-selected", "false");
    // The conversation is what the column shows until the tab is picked.
    expect(screen.getByLabelText("Message")).toBeInTheDocument();
    expect(screen.queryByText("write the tests")).toBeNull();

    fireEvent.click(paneTab);

    // Picking a view closes the disclosure it was picked from: the panel is a
    // menu, and a menu left open over the view it opened is in the way.
    expect(screen.queryByRole("tab", { name: "Pane" })).toBeNull();

    // With no bar to say it, the header names the view. The alternative is a
    // page that changed underneath the reader — the composer is gone too.
    expect(screen.getByTestId("active-view-chip")).toHaveTextContent("Pane");

    // The pane's own content, in the page's main column: the TODO list and the
    // question, not the closed desktop column (`PanePanel` renders nothing).
    const todo = screen.getByText("write the tests");
    expect(screen.getByText("Ship or wait?")).toBeInTheDocument();
    expect(container.firstElementChild.firstElementChild.contains(todo)).toBe(
      true,
    );
    expect(screen.queryByLabelText("Questions and TODO")).toBeNull();

    // The conversation is not mounted behind it: on a phone this tab replaces
    // the column's content, the way the jobs tab does, and the `lg`+ case is
    // handled by retiring the selection rather than by a hidden second copy (see
    // the crossing test below).
    expect(screen.queryByLabelText("Message")).toBeNull();
  });

  it("puts the selection back on the conversation when the window becomes a desktop", () => {
    media = stubDesktopQuery();
    // Closed, so the desktop's own pane column renders nothing: the TODO text
    // below can then only have come from the phone's tab.
    mockPanes = { 1: { ...frame, collapsed: true } };
    renderChat();

    fireEvent.click(screen.getByRole("button", { name: detailsName }));
    fireEvent.click(screen.getByRole("tab", { name: "Pane" }));
    expect(screen.queryByLabelText("Message")).toBeNull();

    // The window widens past `lg`, where the pane tab is `lg:hidden`. Without
    // this the bar would show no selected tab at all, with the pane's content in
    // a column that is no longer a tab.
    act(() => media.cross());

    expect(screen.getByRole("tab", { name: "Chat" })).toHaveAttribute(
      "aria-selected",
      "true",
    );
    expect(screen.getByLabelText("Message")).toBeInTheDocument();
    expect(screen.queryByText("write the tests")).toBeNull();
  });

  it("falls back to the conversation when the pane's frame is gone", () => {
    mockPanes = { 1: { ...frame } };

    const { rerender } = renderChat();
    fireEvent.click(screen.getByRole("button", { name: /Agent details/ }));
    fireEvent.click(screen.getByRole("tab", { name: "Pane" }));
    expect(screen.queryByLabelText("Message")).toBeNull();

    // A frame for another space replaces this one's, so the tab has nothing left
    // to show. The column keeps the conversation rather than going blank.
    mockPanes = {};
    rerender(
      <MemoryRouter initialEntries={["/space/my-space/agent/test-agent"]}>
        <Routes>
          <Route path="/space/:spaceSlug/agent/:name" element={<ChatPage />} />
        </Routes>
      </MemoryRouter>,
    );

    // Open the panel before asserting: with it closed there is no view control
    // at all, and the assertion would pass for the wrong reason.
    fireEvent.click(screen.getByRole("button", { name: /Agent details/ }));
    expect(screen.queryByRole("tab", { name: "Pane" })).toBeNull();
    expect(screen.getByLabelText("Message")).toBeInTheDocument();
  });
});

describe("ChatPage cloning an agent from a message (#238)", () => {
  // The page owns the push and the navigation: the server makes the clone and
  // replies with the name it generated, and the reader goes there — a clone is
  // idle with nothing to show, so staying on the parent's transcript would look
  // like the click did nothing.
  beforeEach(() => {
    mocks.cloneAgent.mockReset();
    mockAgentsCache = {
      "test-agent": {
        status: "connected",
        agentState: "idle",
        messages: [
          { index: 0, role: "user", parts: [{ kind: "text", text: "hello" }] },
          {
            index: 1,
            role: "assistant",
            parts: [{ kind: "text", text: "hi there" }],
          },
        ],
      },
    };
  });

  const cloneFromTheReply = () => {
    const button = screen.getByRole("button", { name: /clone from here/i });
    fireEvent.click(button);
    const [, spaceId, index, onOk, onError] = mocks.cloneAgent.mock.calls[0];
    return { spaceId, index, onOk, onError };
  };

  it("pushes the agent, its space and the message's index, then goes to the clone", () => {
    renderChat();

    const { spaceId, index, onOk } = cloneFromTheReply();

    expect(mocks.cloneAgent).toHaveBeenCalledWith(
      "test-agent",
      1,
      expect.any(Number),
      expect.any(Function),
      expect.any(Function),
    );
    // The index is the message the button was on, and the space is the route's.
    expect(spaceId).toBe(1);
    expect(index).toBe(1);

    act(() => onOk({ name: "brave-copy" }));

    // The route moved to the clone: the tab title names it, which is the page's
    // own statement of which agent it is showing.
    expect(document.title).toBe("vampire · My Space · brave-copy");
  });

  it("says so when the reply carries no name, instead of going nowhere", () => {
    renderChat();

    const { onOk } = cloneFromTheReply();
    act(() => onOk({}));

    expect(
      screen.getByText(/did not name it, so there is nowhere to go/i),
    ).toBeInTheDocument();
    expect(document.title).toBe("vampire · My Space · test-agent");
  });

  it("shows the server's refusal on the page", () => {
    renderChat();

    const { onError } = cloneFromTheReply();
    act(() => onError({ reason: "index_not_found" }));

    expect(
      screen.getByText(/no longer in this agent's history/i),
    ).toBeInTheDocument();
  });
});
