/**
 * Chat Page - Interface for chatting with an agent.
 *
 * Uses URL as source of truth for which agent to display.
 * Cache is independent of what's shown - we show the cached data
 * for the agent in the URL, if any exists.
 */

import { useEffect, useMemo, useState, useCallback } from "react";
import { useParams } from "react-router-dom";
import { useShallow } from "zustand/shallow";
import { useStore } from "../store";
import {
  joinAgent,
  leaveAgent,
  sendMessage,
  stopMessage,
  retryTurn,
  dismissTurnError,
  retryCompaction,
  compactionLoopOk,
  sendCommand,
  reloadAgent,
  editAgent,
  requestHistory,
  killShellJob,
  fetchShellLog,
  refreshShellJobs,
} from "../channels";
import { ChatPane } from "./ChatPane";
import { ChatLoading } from "../components/ChatLoading";
import { PaneContent } from "../components/Pane/PaneContent";
import { outstandingCount } from "../store/slices/pane";
import { PanePanel } from "../components/Pane/PanePanel";
import { PaneToggle } from "../components/Pane/PaneToggle";
import { ChatChrome } from "../components/ChatChrome";
import { CHAT_TAB, JOBS_TAB, PANE_TAB } from "../components/ChatTabs";
import { AgentEditModal } from "../components/AgentEditModal";
import { ShellJobsPanel } from "../components/ShellJobsPanel";
import { useScrollToBottom } from "../hooks/useScrollToBottom";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import { useOnDesktop } from "../hooks/useOnDesktop";
import { useAgentMode } from "../hooks/useAgentMode";
import { useCloneAgent } from "../hooks/useCloneAgent";
import { buildChatHistory } from "../utils/chatHistory.js";
import { describeEditError, getStatusLabel } from "../utils/chatErrors.js";
import { errorText } from "../utils/errorText";
import { runningJobCount } from "../utils/shellJobs.js";

// Stable empty fallbacks so selector return values are
// reference-stable across renders when the underlying slice
// is missing. Otherwise `?? []` would yield a fresh `[]`
// literal each call and trip zustand's `Object.is` check.
const EMPTY_MESSAGES = [];
const EMPTY_HISTORY = [];
const EMPTY_JOBS = [];
const EMPTY_MODES = [];

/**
 * Chat Page component
 */
export function ChatPage() {
  const { spaceSlug, name } = useParams();
  const spaces = useStore((state) => state.spaces) ?? [];
  // Resolve the current space from the route's slug. The
  // sidebar and channel joins all key off the integer space id.
  const space = spaces.find((s) => s.slug === spaceSlug);
  const spaceId = space?.id ?? null;
  // The tab names the host, the space, and the agent. The space name
  // falls back to the slug when the store hasn't loaded it yet (a hard
  // load of a deep URL) -- the slug is real information, so it beats a
  // blank or a placeholder.
  useDocumentTitle([space?.name ?? spaceSlug, name]);
  const [scrollContainerEl, setScrollContainerEl] = useState(null);
  const [messagesEndEl, setMessagesEndEl] = useState(null);
  // Which chat-page view is showing: the conversation or the agent's
  // background shell jobs. They are separate tabs so a long job list
  // cannot push the message list off screen.
  const [tab, setTab] = useState(CHAT_TAB);
  // The draft is the store's, not this component's: the route keeps this page
  // mounted when `:name` changes, so state held here would follow the reader to
  // the next agent — and would be gone after a visit to another page.
  const inputValue = useStore((state) => state.drafts[name] ?? "");
  const setDraft = useStore((state) => state.setDraft);
  const clearDraftIfUnchanged = useStore(
    (state) => state.clearDraftIfUnchanged,
  );
  const setInputValue = useCallback(
    (value) => setDraft(name, value),
    [setDraft, name],
  );
  const [sendError, setSendError] = useState(null);
  // Backing state for the model picker modal. Open the
  // picker either from the header chip (always available)
  // or from the prominent :model_missing banner (the
  // recovery flow). Both paths funnel through the same
  // `handleChangeModel` callback to keep the wire push
  // uniform.
  const [modelPickerOpen, setModelPickerOpen] = useState(false);
  const [changeModelError, setChangeModelError] = useState(null);
  // Backing state for the `:needs_repair` banner: the last reload push
  // failure (e.g. the agent could not be restarted).
  const [reloadError, setReloadError] = useState(null);
  // Tracks the optimistic "stop in flight" state. Flips to `true`
  // immediately when the user clicks Stop, then back to `false`
  // when the next `chat:status` push arrives (which carries the
  // `idle` status that flips `isAgentBusy` to false). The
  // optimistic flip avoids a brief window where the button
  // reverts to Send before the stop takes effect.
  const [stopping, setStopping] = useState(false);

  // Get agent cache from store. The bundle below contains
  // the "header/footer" fields ChatPage renders directly
  // (status, agentState, usage, etc.). These change rarely
  // — only on init, status transitions, token-usage updates,
  // and notifications. Streaming deltas update `partial`,
  // `streaming`, and `waitingForResponse` (NOT in this
  // bundle), so they don't re-trigger ChatPage.
  //
  // `useShallow` does a shallow `Object.is` on each field
  // of the returned object. When the agent's `cache` is
  // replaced (every store update), the selector runs again
  // and returns a new object literal — but every field is
  // either a stable primitive (string, number, boolean) or
  // a reference-stable object (the usage object is replaced
  // only when the server broadcasts a new one), so the
  // shallow comparison short-circuits.
  const {
    status,
    messageCount,
    agentState,
    availableModes,
    defaultMode,
    contextLimit,
    usage,
    descendantUsage,
    totalUsage,
    parentName,
    depth,
    model,
    maxToolCalls,
    vocation,
    currentMode: currentModeFromCache,
    waitingForResponse,
    error,
    compactionError,
    compactionLoop,
    lastError,
    retryAttempt,
    retryMax,
    notification,
    sequenceViolations,
    repairCommand,
  } = useStore(
    useShallow((state) => {
      const cache = state.agentsCache[name];
      return {
        status: cache?.status ?? "disconnected",
        // The active row count the server last reported, which the transcript's
        // loading window compares against the cache. `null` means no payload
        // has reported one, which is not the same as zero.
        messageCount: cache?.messageCount ?? null,
        agentState: cache?.agentState ?? "idle",
        // Both from the server (`Nest.Modes`): the UI does not decide which
        // modes exist, and a fallback of its own would show a mode the agent
        // cannot be in.
        availableModes: cache?.modes ?? EMPTY_MODES,
        defaultMode: cache?.defaultMode ?? null,
        contextLimit: cache?.contextLimit ?? null,
        usage: cache?.usage ?? null,
        descendantUsage: cache?.descendantUsage ?? null,
        totalUsage: cache?.totalUsage ?? null,
        parentName: cache?.parentName ?? null,
        depth: cache?.depth ?? 0,
        model: cache?.model ?? null,
        maxToolCalls: cache?.maxToolCalls ?? null,
        vocation: cache?.vocation ?? null,
        currentMode: cache?.currentMode ?? null,
        waitingForResponse: cache?.waitingForResponse ?? false,
        error: cache?.error ?? null,
        compactionError: cache?.compactionError ?? null,
        compactionLoop: cache?.compactionLoop ?? null,
        // The provider failure the agent is showing (issue #237), phase-gated
        // server-side, and the retry counters its banner needs. `null` means
        // "no failure is current", which is why the banner renders from
        // `agentState` and reads these only while that state is up.
        lastError: cache?.lastError ?? null,
        retryAttempt: cache?.retryAttempt ?? null,
        retryMax: cache?.retryMax ?? null,
        notification: cache?.notification ?? null,
        sequenceViolations: cache?.sequenceViolations ?? null,
        repairCommand: cache?.repairCommand ?? null,
      };
    }),
  );
  const isUnknown = useStore((state) => !state.agentsCache[name]);
  // Streaming + busy state. `agentState` is from the shallow
  // bundle above; the derived booleans are just string equality.
  const streaming = agentState === "streaming";
  const executingTools = agentState === "executing_tools";
  const compacting = agentState === "compacting";
  // `isAgentBusy` is true whenever the agent is doing work that
  // can be interrupted: streaming an LLM response, or executing
  // a tool call between LLM turns. While busy the composer stays
  // interactive and the Stop button is rendered alongside Send,
  // so a message can be queued for the next turn boundary. We
  // deliberately exclude `waitingForResponse` here — that's a
  // transient client-side flag that flips on for a few
  // milliseconds right after `chat:message` push and before the
  // first `chat:status` arrives; showing Stop during that window
  // would flicker the button.
  const isAgentBusy = streaming || executingTools;

  // Sub-agent identity. `parentName` is the readable id of
  // the agent that spawned this one via `agents-spawn` (with
  // `clone_context`), or `null` for root agents. Surfaced as
  // a "back to parent" link in the agent header (a child can
  // navigate back to its parent's chat without an extra
  // round-trip).
  // `_parentId` is intentionally not used in the render but
  // is kept here so future code that wants the numeric id has
  // it available without re-subscribing.
  const _parentId = useStore(
    (state) => state.agentsCache[name]?.parentId ?? null,
  );

  // Subscriptions for the message list and the in-flight
  // partial. These are reference-stable across deltas
  // (`messages` is replaced only on a `chat:message` append;
  // `partial` is replaced only on `chat:delta` updates), so
  // the granular selectors below do not re-render ChatPage
  // when the other slice changes. The `MessagesList` and
  // `StreamingMessage` components each subscribe to one of
  // these slices directly.
  const messages = useStore(
    (state) => state.agentsCache[name]?.messages ?? EMPTY_MESSAGES,
  );
  const partial = useStore((state) => state.agentsCache[name]?.partial ?? null);
  const jobs = useStore((state) => state.agentsCache[name]?.jobs ?? EMPTY_JOBS);
  // The pane's frame for this space, if one has arrived. Its presence decides
  // whether the tab bar offers the pane's phone tab at all — the same test
  // `PanePanel` and `PaneToggle` make before rendering anything, because a tab
  // that opens an empty view is a control over nothing — and its outstanding
  // questions are the notification the phone's tab carries in place of the
  // desktop's toggle.
  const pane = useStore((state) => state.panes?.[spaceId]);
  const hasPane = Boolean(pane);
  const waitingQuestions = outstandingCount(pane);
  // The pane is a view only below `lg`, and only while it has a frame: a tab
  // that outlives its pane (a space switch, say) falls back to the conversation
  // rather than leaving the column with nothing in it.
  const activeTab = tab === PANE_TAB && !hasPane ? CHAT_TAB : tab;
  // ...and it is only a view while the phone layout is the one on screen. The
  // pane tab is `lg:hidden`, so a window widened while it is selected would
  // otherwise leave a tab bar with no tab selected; the hook puts the selection
  // back on the conversation as the window crosses over. See its doc for why
  // this is state retirement and not a layout branch.
  const selectChatTab = useCallback(() => setTab(CHAT_TAB), []);
  useOnDesktop(selectChatTab);
  // The archive is paged in lazily. `archivedHistory` holds the pages
  // loaded so far (empty until the card is expanded), `historyPrompts`
  // the recent user prompts behind the Ctrl/Cmd+Up recall list, and
  // `lastCompactionIndex` / `lastCompactionMarker` the boundary and
  // latest marker fetched at connect time.
  const archivedHistory = useStore(
    (state) => state.agentsCache[name]?.history ?? EMPTY_HISTORY,
  );
  const historyPrompts = useStore(
    (state) => state.agentsCache[name]?.historyPrompts ?? EMPTY_HISTORY,
  );
  const lastCompactionIndex = useStore(
    (state) => state.agentsCache[name]?.lastCompactionIndex ?? -1,
  );
  const lastCompactionMarker = useStore(
    (state) => state.agentsCache[name]?.lastCompactionMarker ?? null,
  );
  const historyError = useStore(
    (state) => state.agentsCache[name]?.historyError ?? null,
  );

  // History navigation list for ChatInput's Ctrl/Cmd+Up / Down support.
  const history = useMemo(
    () => buildChatHistory(messages, historyPrompts),
    [messages, historyPrompts],
  );

  // Lazy archive loaders. The first expand asks for the newest page;
  // "Load older" pages back from the oldest loaded index. Both merge
  // into the cache, so the components stay presentational.
  const loadHistoryPage = useCallback(() => {
    requestHistory(name);
  }, [name]);

  const loadOlderHistory = useCallback(() => {
    const oldest = archivedHistory[0];
    if (!oldest || typeof oldest.index !== "number") return;
    requestHistory(name, { before: oldest.index });
  }, [name, archivedHistory]);

  // The mode the next message will ask for. A draft: the selector configures
  // the message, it does not push a setting — the mode rides the message and
  // the server learns it then. The server's `currentMode` seeds the draft and
  // re-seeds it only when it actually moves.
  const { currentMode, handleModeChange } = useAgentMode({
    name,
    currentModeFromCache,
    defaultMode,
  });

  // When the agent transitions out of "busy" (the server's
  // `chat:status: idle` push has arrived), clear the optimistic
  // "stopping" flag. The transition is driven by the same
  // `chat:status` event that flips `agentState` to `idle`, so
  // there's no race: the order of state updates within React
  // guarantees `isAgentBusy` becomes false in the same render
  // (or the one after) as `stopping` is reset.
  useEffect(() => {
    if (!isAgentBusy && stopping) {
      setStopping(false);
    }
  }, [isAgentBusy, stopping]);

  // Determine status label
  const statusLabel = getStatusLabel(
    status,
    streaming,
    executingTools,
    waitingForResponse,
    compacting,
  );

  // The transcript's loading window: the channel is joined (or joining) and the
  // cache is still short of what the server says it holds, so the conversation
  // is on its way rather than absent. For a cold agent that window spans the
  // join, the process start, and every sync batch of the drain. Claiming the
  // conversation is empty during it is what makes a slow switch read as a click
  // that did nothing.
  //
  // The server's `messageCount` is what separates the two, and an absent one
  // (no payload has reported it) means "unknown", not "none": an empty cache is
  // evidence of an empty conversation only once the server has counted zero
  // rows. The active list usually holds at least its system row, but not always
  // — an agent whose whole sequence is archived and whose archive has no system
  // row reports 0 — and keying off `messages.length === 0` alone left that
  // transcript on "Loading conversation..." forever.
  const conversationLoading =
    (status === "connecting" || status === "connected") &&
    !partial &&
    (typeof messageCount !== "number" || messages.length < messageCount);

  // The hook only uses the `trigger` value as a dependency
  // for its `useEffect` (it doesn't render the text), so we
  // pass the raw refs (`partial` or `messages`) instead of
  // reconstituting the streaming text on every render. The
  // previous form called `streamingText(partial)` here, which
  // allocated a string of up to ~100KB of the full stream
  // contents on every ChatPage render — multiplied by the
  // delta rate during streaming, that's hundreds of MB/sec of
  // garbage. The reference identity of `partial` is enough:
  // when the store replaces `partial` on `chat:delta`, the
  // hook's `useEffect` re-runs and scrolls if appropriate.
  const { isAtBottom, hasNewContent, jumpToBottom } = useScrollToBottom(
    scrollContainerEl,
    messagesEndEl,
    name,
    partial ?? messages,
  );

  // Join agent channel on mount/name/space change. The topic
  // is `agent:<space_id>:<name>`, so the space must be resolved
  // before joining.
  useEffect(() => {
    if (!name || !spaceId) return;

    // Idempotent: joinAgent handles already-connected case
    joinAgent(name, spaceId);

    return () => {
      leaveAgent(name);
    };
  }, [name, spaceId]);

  const handleSendMessage = () => {
    const text = inputValue.trim();
    if (!text) {
      return;
    }

    // A slash-prefixed draft is a control-plane message. The client forwards it
    // verbatim, the control plane answers, and the client reports: the command
    // set, the parsing and every refusal are the server's
    // (`Nest.Agents.Commands`). Nothing here may turn one into chat text or
    // invent a refusal of its own — an agent that is busy is the server's to
    // refuse, and a command it refuses must stay a command, because a chat
    // message would hand the model an instruction it cannot run.
    //
    // The draft survives a refusal, so it is cleared only once the server has
    // accepted the command — and only while it still holds what was sent.
    if (text.startsWith("/")) {
      setSendError(null);

      sendCommand(name, text, {
        onOk: () => clearDraftIfUnchanged(name, inputValue),
        onError: (err) => {
          setSendError(errorText(err, "Failed to run the command"));
        },
      });

      return;
    }

    // The draft the selector holds is what this message asks for; the server
    // applies it on delivery and states it back in the message's own prefix.
    const mode = currentMode ?? defaultMode;
    setInputValue("");
    setSendError(null);

    sendMessage(name, text, mode, (err) => {
      // A channel `error` reply is `{reason, path?, type?}` and has no
      // `.message`, so the shared helper is what turns the workspace's
      // config-file refusal into its sentence (with the path) instead of the
      // generic fallback below.
      setSendError(errorText(err, "Failed to send message"));
    });
  };

  // User clicked Stop. Optimistically flip `stopping` to true
  // (the button now shows "Stopping..."), then issue the
  // `chat:stop` push to the channel. The push completes
  // immediately (`{:ok, %{}}`); the actual stop finalization
  // happens asynchronously on the server and arrives as a
  // `chat:status: idle` push, which clears `stopping` via the
  // effect above.
  const handleStopMessage = () => {
    setStopping(true);
    stopMessage(name, (err) => {
      // The push failed (e.g. agent not in the registry).
      // Clear the optimistic flag so the UI doesn't get stuck
      // in the "Stopping..." state.
      setStopping(false);
      setSendError(err.message || "Failed to stop");
    });
  };

  const handleRetry = () => {
    setSendError(null);
    joinAgent(name, spaceId);
  };

  // Push model/thinking/max-tool-calls edits to the server. Reset any previous
  // error first so a bad provider doesn't lock the user out of a retry.
  const handleSaveAgentEdits = (draft) => {
    setChangeModelError(null);
    setModelPickerOpen(false);

    editAgent(
      name,
      spaceId,
      draft.model,
      draft.max_tool_calls,
      undefined,
      (err) => {
        setChangeModelError(describeEditError(err));
      },
    );
  };

  // Dismiss a chat-task error without re-joining the channel.
  // Useful when the LLM call crashed but the WS channel is
  // still alive (the companion `chat:status: idle` already
  // arrived, so `agentState === "idle"`). Calling
  // `clearAgentError` re-enables the textarea locally; the
  // user can then send a fresh message without a page reload.
  // For genuine channel-join failures (where `agentState` is
  // null), this is a no-op on `status` and the user must Retry.
  const handleDismissError = () => {
    setSendError(null);
    useStore.getState().clearAgentError(name);
  };

  // Re-run the compactor after a `:compaction_failed` banner.
  // The server validates the agent is in `:compaction_failed`
  // status; otherwise the push is rejected with an error reason
  // that we surface via `setSendError` for visibility.
  const handleRetryCompaction = () => {
    retryCompaction(name, (err) => {
      setSendError(err?.reason || "Failed to retry compaction");
    });
  };

  // Retry a jammed model call (issue #237). The server re-sends the same
  // request; a refusal (the agent moved on while the banner was up) is surfaced
  // the same way every other control-plane refusal is.
  const handleRetryTurn = () => {
    retryTurn(name, (err) => {
      setSendError(err?.reason || "Failed to retry the model call");
    });
  };

  // Dismiss a jammed model call: the server closes the turn and returns the
  // agent to idle.
  const handleDismissTurnError = () => {
    dismissTurnError(name, (err) => {
      setSendError(err?.reason || "Failed to dismiss the model call failure");
    });
  };

  // Acknowledge a `:compaction_loop_detected` banner. The
  // server transitions the agent back to `:idle` and clears the
  // loop-breaker counter; the user can then send a new message
  // that may trigger fresh compaction.
  const handleCompactionLoopOk = () => {
    compactionLoopOk(name, (err) => {
      setSendError(err?.reason || "Failed to clear compaction loop");
    });
  };

  // Restart the agent after an offline `mix nest.repair_messages` run.
  // The channel rejoins with a reset cache, so the fresh `init` status
  // (idle when repaired) replaces the `:needs_repair` banner.
  const handleReloadAgent = () => {
    setReloadError(null);
    reloadAgent(name, spaceId, (err) => {
      setReloadError(err?.reason || err?.message || "Failed to reload agent");
    });
  };

  // Clone the agent as it was at one of its messages (#238). The push, the
  // navigation to the new agent and the wording of a refusal are the hook's.
  const handleClone = useCloneAgent({
    name,
    spaceId,
    spaceSlug,
    setError: setSendError,
  });

  // Show initial loading state while we attempt first join
  if (isUnknown) {
    return <ChatLoading name={name} />;
  }

  // The conversation's view of the page: the transcript, the typing indicator,
  // the inbox and the composer. Extracted to `ChatPane` so the page keeps the
  // state machine and the pane keeps the layout — the column's children are the
  // page's layout contract (issue #86), so the pane is a fragment of siblings,
  // not a wrapper.
  const chatPane = (
    <ChatPane
      name={name}
      messages={messages}
      partial={partial}
      archivedHistory={archivedHistory}
      lastCompactionIndex={lastCompactionIndex}
      lastCompactionMarker={lastCompactionMarker}
      historyError={historyError}
      onLoadHistory={loadHistoryPage}
      onLoadOlder={loadOlderHistory}
      onClone={handleClone}
      loading={conversationLoading}
      setScrollContainerEl={setScrollContainerEl}
      setMessagesEndEl={setMessagesEndEl}
      waitingForResponse={waitingForResponse}
      streaming={streaming}
      executingTools={executingTools}
      agentState={agentState}
      status={status}
      inputValue={inputValue}
      onChangeInput={setInputValue}
      onSend={handleSendMessage}
      onStop={handleStopMessage}
      isBusy={isAgentBusy}
      stopping={stopping}
      modes={availableModes}
      mode={currentMode ?? defaultMode}
      onModeChange={handleModeChange}
      history={history}
      hasNewContent={hasNewContent}
      isAtBottom={isAtBottom}
      jumpToBottom={jumpToBottom}
    />
  );

  return (
    <div className="relative flex h-full max-w-6xl mx-auto overflow-hidden">
      {/* The pane (#119/#120) is a sibling column: it squishes this one, never takes its height. */}
      <div className="flex flex-col h-full min-w-0 flex-1 overflow-hidden">
        {/* Issue #86: this column is the page's whole height, and `overflow-hidden`
          keeps it that way — `main` in `Layout` scrolls for every other page and
          scrolled this one's header and composer away. The chrome region below is
          the only thing allowed to scroll; the composer sits outside it, so the
          banners can never carry it off screen. */}
        <ChatChrome
          paneToggle={<PaneToggle spaceId={spaceId} />}
          name={name}
          vocation={vocation}
          model={model}
          agentState={agentState}
          changeModelError={changeModelError}
          parentName={parentName}
          depth={depth}
          spaceSlug={spaceSlug}
          usage={usage}
          descendantUsage={descendantUsage}
          totalUsage={totalUsage}
          contextLimit={contextLimit}
          status={status}
          streaming={streaming}
          statusLabel={statusLabel}
          error={error}
          compactionError={compactionError}
          compactionLoop={compactionLoop}
          lastError={lastError}
          retryAttempt={retryAttempt}
          retryMax={retryMax}
          notification={notification}
          sendError={sendError}
          sequenceViolations={sequenceViolations}
          repairCommand={repairCommand}
          reloadError={reloadError}
          spaceId={spaceId}
          spaceName={space?.name}
          tab={activeTab}
          jobCount={runningJobCount(jobs)}
          hasPane={hasPane}
          waitingCount={waitingQuestions}
          onSelectTab={setTab}
          onModelPickerOpen={() => setModelPickerOpen(true)}
          onRetry={handleRetry}
          onDismiss={handleDismissError}
          onRetryCompaction={handleRetryCompaction}
          onRetryTurn={handleRetryTurn}
          onDismissTurnError={handleDismissTurnError}
          onCompactionLoopOk={handleCompactionLoopOk}
          onReload={handleReloadAgent}
          onClearNotification={() =>
            useStore.getState().clearNotification(name)
          }
        />

        {activeTab === JOBS_TAB ? (
          <div className="mb-4 flex-1 min-h-0 overflow-y-auto">
            {jobs.length === 0 ? (
              <p className="py-12 text-center text-sm text-gray-400">
                No shell jobs.
              </p>
            ) : (
              <ShellJobsPanel
                jobs={jobs}
                onKill={(id) => killShellJob(name, id)}
                onOpenLog={(id) => fetchShellLog(name, id)}
                onRefresh={() => refreshShellJobs(name)}
                showTitle={false}
              />
            )}
          </div>
        ) : activeTab === PANE_TAB ? (
          // The pane as a phone view (#169): below `lg` the tab is the pane's
          // control, so its content takes the main column the conversation would
          // have had. It is only ever rendered on a phone — the tab is
          // `lg:hidden` and `useOnDesktop` clears the selection as the window
          // widens — so no second copy of the conversation is mounted behind it,
          // and there is no `lg:` guard that would leave the column empty if
          // this ever disagreed with the stylesheet.
          <div className="flex min-h-0 flex-1 flex-col overflow-hidden">
            <PaneContent name={name} spaceId={spaceId} />
          </div>
        ) : (
          chatPane
        )}

        {/* Model picker modal — opens from the header chip
          (any state) or the :model_missing banner (repair
          flow). The picker's `onSelect` pushes
          `"change_model"` over the lobby channel. The agent
          broadcasts `agent:updated` back, which
          `applyAgentModelUpdate` propagates into the cache
          and `agents` list. If the new model fails to
          resolve (provider removed, etc.) the server
          replies `agent_busy` or `invalid_model` and we
          surface the message inline below the picker. */}
        <AgentEditModal
          open={modelPickerOpen}
          onClose={() => setModelPickerOpen(false)}
          onSave={handleSaveAgentEdits}
          model={model}
          maxToolCalls={maxToolCalls}
          spaceDefaultMaxToolCalls={space?.default_max_tool_calls ?? null}
        />
      </div>
      <PanePanel name={name} spaceId={spaceId} />
    </div>
  );
}

// `thinkingFor` and `textPartsFor` (used by the per-message
// `MessageBubble` component) come from `utils/messageParts.js`
// so the same logic is shared with the archived-history pane.
