/**
 * CollapsedHistory — renders the archived message sequence an
 * agent moved to its `history` field via compaction.
 *
 * Renders the FULL sequence (`history ++ messages` in the agent's
 * in-memory partition, or `cache.history` on the client) in
 * original index order, with every message type rendered through
 * the same components the active message list uses:
 * `SystemMessageContent` (with line-count truncation) for
 * system messages, `MessageContent` + `ThinkingBlock` +
 * `ToolCalls` for assistant messages, `ToolResults` for tool
 * messages, and `ApiLogsBlock` for any message with API logs.
 * Compaction markers render inline via `CompactionMarkerBox`,
 * one per `role: "compaction"` entry, so the user can see every
 * boundary and read per-compaction stats. Earlier markers are no
 * longer filtered out.
 *
 * Long message content is rendered as-is (no truncation here
 * other than what `SystemMessageContent` does for system
 * messages). Tool calls and tool results are surfaced so the
 * reader can see what the agent did before compaction.
 */

import { MessageContent } from "./MessageContent.jsx";
import { UserMessageParts } from "./UserMessageParts.jsx";
import { ThinkingBlock } from "./ThinkingBlock.jsx";
import { ToolCalls } from "./ToolCalls.jsx";
import { ToolResults } from "./ToolResults.jsx";
import { ToolMedia } from "./ToolMedia.jsx";
import { ApiLogsBlock } from "./ApiLogsBlock.jsx";
import { SystemMessageContent } from "./SystemMessageContent.jsx";
import { CompactionMarkerBox } from "./CompactionMarker.jsx";
import {
  thinkingFor,
  messageContentPartsFor,
  toolCallsFromParts,
  toolResultsFromParts,
  mediaFromParts,
  isSyntheticAssistant,
} from "../utils/messageParts.js";
import { formatTimestamp } from "../utils/formatTimestamp";
import { rowAppearance } from "../utils/header.js";
import { ReplyRequiredChip } from "./SenderCaption.jsx";

// Non-user rows keep their role label. A user row's label, tint and avatar come
// from `rowAppearance` (its bodies' headers), because the role alone cannot say
// who spoke — a drained batch, a peer's note and a runtime notice are all user
// rows.
const ROLE_LABELS = {
  assistant: "Assistant",
  system: "System",
  tool: "Tool Result",
};

const ROLE_STYLES = {
  assistant: "bg-gray-50 border-gray-200",
  system: "bg-amber-50/60 border-amber-200/60",
  tool: "bg-green-50/60 border-green-200/60",
};

const AVATAR_STYLES = {
  assistant: "bg-gray-600 text-white",
  system: "bg-amber-500 text-white",
  tool: "bg-green-500 text-white",
};

const AVATAR_LETTER = {
  assistant: "AI",
  system: "S",
  tool: "T",
};

// The reasoning channel for an assistant message, the visible text
// parts, and the legacy tool_call/tool_result shapes. All four
// helpers come from `utils/messageParts.js` and are shared with
// the live-area ChatPage render so a re-broadcast message
// renders identically in both contexts — including which part of
// it is reasoning (`splitReasoning`).

function MessageBubble({ message }) {
  const role = message.role;
  const sender = role === "user" ? rowAppearance(message) : null;
  const label = sender?.label ?? ROLE_LABELS[role] ?? role;
  const className = sender
    ? `${sender.bubble} border`
    : (ROLE_STYLES[role] ?? "bg-gray-50 border-gray-200");
  const avatarClass =
    sender?.avatar ?? AVATAR_STYLES[role] ?? "bg-gray-600 text-white";
  const letter = sender?.avatarLabel ?? AVATAR_LETTER[role] ?? "?";

  return (
    <div
      data-testid="history-message"
      data-role={role}
      className={`flex gap-3 p-3 rounded-lg border ${className}`}
    >
      <div
        className={`w-6 h-6 rounded-full flex items-center justify-center flex-shrink-0 text-xs font-medium ${avatarClass}`}
      >
        {letter}
      </div>
      <div className="flex-1 min-w-0">
        <div className="flex items-baseline gap-2 mb-1">
          <span className="font-medium text-xs text-gray-700">{label}</span>
          {sender?.replyRequired && <ReplyRequiredChip />}
          {message.timestamp && (
            <span className="text-[10px] text-gray-400">
              {formatTimestamp(message.timestamp)}
            </span>
          )}
        </div>
        {role === "system" ? (
          <SystemMessageContent parts={message.parts} isPartial={false} />
        ) : role === "user" ? (
          // Same component the live list uses, so an archived row reads
          // exactly as it did before compaction — including a backgrounded
          // command's output, which is command output rather than prose.
          <UserMessageParts
            message={message}
            className="text-xs text-gray-700"
          />
        ) : (
          <>
            <ThinkingBlock thinking={thinkingFor(message)} isPartial={false} />
            <MessageContent
              parts={messageContentPartsFor(message)}
              isPartial={false}
              className="text-xs text-gray-700"
            />
            <ToolCalls toolCalls={toolCallsFromParts(message.parts)} />
            <ToolResults toolResults={toolResultsFromParts(message.parts)} />
            {/* The user branch above renders its own media
                (`UserMessageParts`); this branch's parts are filtered by
                `messageContentPartsFor`, so the media is rendered here —
                exactly once. */}
            <ToolMedia media={mediaFromParts(message.parts)} />
            <ApiLogsBlock
              apiLogs={message.apiLogs}
              messageRole={message.role}
              expectsResponseLog={
                message.role === "assistant" &&
                !message.metadata?.error &&
                !message.metadata?.stopped_by_user &&
                !isSyntheticAssistant(message)
              }
            />
          </>
        )}
      </div>
    </div>
  );
}

export function CollapsedHistory({ history, error, onLoadOlder, onRetry }) {
  // Empty while the first page is in flight — or after a failed fetch.
  // Neither is "there is no history", so show an explicit state rather
  // than a silent blank.
  if (!history || history.length === 0) {
    return (
      <div
        data-testid="collapsed-history"
        className="max-h-96 overflow-y-auto p-2 bg-amber-50/30 rounded-md border border-amber-200/40"
      >
        {error ? (
          <div
            data-testid="collapsed-history-error"
            className="flex items-center justify-between gap-2 text-xs text-red-700 p-2"
          >
            <span>Couldn't load archived messages: {error}</span>
            <button
              type="button"
              onClick={onRetry}
              data-testid="collapsed-history-retry"
              className="font-medium text-red-700 hover:text-red-800 underline"
            >
              Retry
            </button>
          </div>
        ) : (
          <div className="text-xs text-amber-700/80 p-2">
            Loading archived messages…
          </div>
        )}
      </div>
    );
  }

  // The archive is paged (newest page first). If the oldest loaded row
  // isn't index 0 there is more below it, so offer to walk back rather
  // than silently showing a truncated prefix.
  const hasOlder =
    typeof history[0]?.index === "number" && history[0].index > 0;

  // Render the full sequence in original index order. Each
  // entry is either a regular message (system / user /
  // assistant / tool) or a `{:compaction, _}` marker; markers
  // are rendered inline as `CompactionMarkerBox` so the user
  // sees every boundary, not just the most recent one.
  return (
    <div
      data-testid="collapsed-history"
      className="space-y-2 max-h-96 overflow-y-auto p-2 bg-amber-50/30 rounded-md border border-amber-200/40"
    >
      {hasOlder && (
        <button
          type="button"
          onClick={onLoadOlder}
          data-testid="collapsed-history-load-older"
          className="w-full text-xs font-medium text-amber-700 hover:text-amber-800 py-1"
        >
          Load older messages
        </button>
      )}
      {history.map((m, i) =>
        m?.role === "compaction" ? (
          <CompactionMarkerBox key={m.index ?? `marker-${i}`} marker={m} />
        ) : (
          <MessageBubble key={m.index ?? i} message={m} />
        ),
      )}
    </div>
  );
}
