/**
 * ChatPane — the conversation's view: the transcript, the typing indicator, the
 * inbox, and the composer.
 *
 * Split out of `ChatPage` (which owns the state machine and the handlers, and is
 * at the source-file cap) for the same reason `ChatChrome` is: this block is
 * presentational. The one thing it reads for itself is the slash-command list
 * (`SLASH_COMMANDS`, a code constant) and the inbox refetch push
 * (`requestInbox`, a channel function) — neither is page state.
 *
 * It renders a **fragment** on purpose. The column's children are the page's
 * layout contract (issue #86): the message area is the column's one `flex-1`
 * scroll region, and the composer and the tab bar sit outside it, so a wrapper
 * element here would break the layout.
 */

import { ChatMessages } from "../components/ChatMessages";
import { ChatTypingIndicator } from "../components/ChatTypingIndicator";
import { ChatComposer } from "../components/ChatComposer";
import { InboxPanel } from "../components/InboxPanel";
import { requestInbox } from "../channels";
import { SLASH_COMMANDS } from "../utils/slashCommands";

export function ChatPane({
  name,
  messages,
  partial,
  archivedHistory,
  lastCompactionIndex,
  lastCompactionMarker,
  historyError,
  onLoadHistory,
  onLoadOlder,
  onClone,
  loading,
  setScrollContainerEl,
  setMessagesEndEl,
  waitingForResponse,
  streaming,
  executingTools,
  agentState,
  status,
  inputValue,
  onChangeInput,
  onSend,
  onStop,
  isBusy,
  stopping,
  modes,
  mode,
  onModeChange,
  history,
  hasNewContent,
  isAtBottom,
  jumpToBottom,
}) {
  // Input is disabled only when the connection is down. While the agent is
  // busy the composer stays interactive: the message is queued on the server
  // and delivered at the next turn boundary.
  const isInputDisabled = status !== "connected";

  // The blocked phases the composer refuses to accept a message from: each one
  // needs an operator action first (repair, model change, compaction retry,
  // a jammed model call's Retry or Dismiss).
  const frozen =
    agentState === "compaction_failed" ||
    agentState === "compaction_loop_detected" ||
    agentState === "context_overflow" ||
    agentState === "model_missing" ||
    agentState === "needs_repair";

  return (
    <>
      <ChatMessages
        messages={messages}
        partial={partial}
        archivedHistory={archivedHistory}
        lastCompactionIndex={lastCompactionIndex}
        lastCompactionMarker={lastCompactionMarker}
        historyError={historyError}
        onLoadHistory={onLoadHistory}
        onLoadOlder={onLoadOlder}
        onClone={onClone}
        name={name}
        loading={loading}
        setScrollContainerEl={setScrollContainerEl}
        setMessagesEndEl={setMessagesEndEl}
      />

      <ChatTypingIndicator
        waitingForResponse={waitingForResponse}
        streaming={streaming}
        executingTools={executingTools}
      />

      {/* Async agent-to-agent messages queued while the agent is busy. */}
      <InboxPanel name={name} onFetch={() => requestInbox(name)} />

      <ChatComposer
        inputValue={inputValue}
        onChange={onChangeInput}
        onSend={onSend}
        onStop={onStop}
        isBusy={isBusy}
        stopping={stopping}
        disabled={isInputDisabled}
        frozen={frozen}
        placeholder={
          status === "connected"
            ? "Type a message..."
            : "Connect to send messages..."
        }
        modes={modes}
        mode={mode}
        onModeChange={onModeChange}
        history={history}
        commands={SLASH_COMMANDS}
        hasNewContent={hasNewContent}
        isAtBottom={isAtBottom}
        jumpToBottom={jumpToBottom}
      />
    </>
  );
}
