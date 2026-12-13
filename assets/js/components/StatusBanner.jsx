/**
 * StatusBanner component — shows a top-of-page banner for
 * connection states (connecting, error, disconnected) and for
 * the compaction failure/loop states (compaction_failed with
 * a Retry button, compaction_loop_detected with an OK button,
 * context_overflow with no action button).
 *
 * The in-progress `:compacting` state does NOT render a banner
 * here — the compactor's `compaction.ex` records the suffix +
 * a synthetic assistant message into the agent's message list
 * even on failure, so the user can see the compaction attempt
 * (and the failure) in the chat pane itself, no special
 * in-progress state required. Only the error/loop states
 * (which need an explicit user action — Retry or OK) warrant a
 * banner.
 *
 * Returns `null` for the connected/idle state — the chat input
 * is then the primary UI.
 */
export function StatusBanner({
  status,
  error,
  onRetry,
  onDismiss,
  onRetryCompaction,
  onCompactionLoopOk,
  compactionError,
  compactionLoop,
  lastError,
  retryAttempt,
  retryMax,
  onRetryTurn,
  onDismissTurnError,
}) {
  if (status === "connecting") {
    return (
      <div className="bg-blue-100 border-l-4 border-blue-500 p-4 mb-4">
        <div className="flex items-center">
          <div className="animate-spin rounded-full h-5 w-5 border-b-2 border-blue-600 mr-3" />
          <p className="text-blue-700">Connecting to agent...</p>
        </div>
      </div>
    );
  }

  if (status === "error") {
    return (
      <div className="bg-red-100 border-l-4 border-red-500 p-4 mb-4">
        <div className="flex items-center justify-between">
          <div>
            <p className="text-red-700 font-medium">Connection failed</p>
            <p className="text-red-600 text-sm">{error || "Unknown error"}</p>
          </div>
          <div className="flex gap-2">
            {onDismiss && (
              <button
                type="button"
                onClick={onDismiss}
                className="px-4 py-2 bg-white text-red-700 border border-red-300 rounded-lg hover:bg-red-50 transition-colors text-sm"
              >
                Dismiss
              </button>
            )}
            <button
              type="button"
              onClick={onRetry}
              className="px-4 py-2 bg-red-600 text-white rounded-lg hover:bg-red-700 transition-colors text-sm"
            >
              Retry
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (status === "disconnected") {
    return (
      <div className="bg-yellow-100 border-l-4 border-yellow-500 p-4 mb-4">
        <div className="flex items-center justify-between">
          <p className="text-yellow-700">Disconnected. Connection lost.</p>
          <button
            type="button"
            onClick={onRetry}
            className="px-4 py-2 bg-yellow-600 text-white rounded-lg hover:bg-yellow-700 transition-colors text-sm"
          >
            Reconnect
          </button>
        </div>
      </div>
    );
  }

  if (status === "llm_failed") {
    // A model call the agent cannot retry any further (issue #237). The agent
    // is jammed, and these two buttons are the way out: Retry re-sends the
    // same request with a fresh budget, Dismiss closes the turn.
    //
    // Deliberately not the "Connection failed" arm above: the socket is fine,
    // and that arm's Retry rejoins the channel — which is exactly the no-op
    // that made this button look broken.
    return (
      <div className="bg-red-100 border-l-4 border-red-500 p-4 mb-4">
        <div className="flex items-start justify-between gap-4">
          <div>
            <p className="text-red-700 font-medium">Model call failed</p>
            <p className="text-red-600 text-sm whitespace-pre-line">
              {lastError?.message || "The model call failed."}
            </p>
            <p className="text-red-600 text-sm mt-2">
              {attemptLine(retryAttempt, retryMax)} The failed attempt's
              streamed text was not kept — the request is re-sent as it was.
            </p>
          </div>
          <div className="flex shrink-0 gap-2">
            <button
              type="button"
              onClick={onRetryTurn}
              className="px-4 py-2 bg-red-600 text-white rounded-lg hover:bg-red-700 transition-colors text-sm"
            >
              Retry
            </button>
            <button
              type="button"
              onClick={onDismissTurnError}
              className="px-4 py-2 bg-white text-red-700 border border-red-300 rounded-lg hover:bg-red-50 transition-colors text-sm"
            >
              Dismiss
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (status === "retrying") {
    // Between attempts. No buttons: the agent is working, and the composer's
    // Stop is how a user abandons a long cycle. The attempt count is the whole
    // reason this is its own state instead of `streaming`.
    return (
      <div className="bg-amber-50 border-l-4 border-amber-400 p-4 mb-4">
        <div className="flex items-start">
          <div>
            <p className="text-amber-800 font-medium">
              {retryingTitle(retryAttempt, retryMax)}
            </p>
            <p className="text-amber-700 text-sm whitespace-pre-line">
              {lastError?.message || "The model call failed; trying again."}
            </p>
            <p className="text-amber-700 text-sm mt-2">
              The failed attempt's streamed text was not kept — the request is
              re-sent as it was.
            </p>
          </div>
        </div>
      </div>
    );
  }

  if (status === "compaction_failed") {
    return (
      <div className="bg-red-100 border-l-4 border-red-500 p-4 mb-4">
        <div className="flex items-center justify-between">
          <div>
            <p className="text-red-700 font-medium">Compaction failed</p>
            <p className="text-red-600 text-sm">
              {compactionError || "Click Retry to try again."}
            </p>
          </div>
          <button
            type="button"
            onClick={onRetryCompaction}
            className="px-4 py-2 bg-red-600 text-white rounded-lg hover:bg-red-700 transition-colors text-sm"
          >
            Retry compaction
          </button>
        </div>
      </div>
    );
  }

  if (status === "compaction_loop_detected") {
    // Distinct from compaction_failed: this is the loop-breaker
    // tripping (consecutive compactions without progress). The
    // recovery is "OK" — the user acknowledges and types a fresh
    // message; the next compaction cycle gets a clean counter.
    const loopText =
      compactionLoop?.content ||
      "Compaction is no longer reducing the conversation.";
    const attempts =
      compactionLoop &&
      typeof compactionLoop.attemptCount === "number" &&
      typeof compactionLoop.maxAttempts === "number"
        ? `Tried ${compactionLoop.attemptCount} of ${compactionLoop.maxAttempts} consecutive compactions.`
        : null;

    return (
      <div className="bg-yellow-100 border-l-4 border-yellow-500 p-4 mb-4">
        <div className="flex items-center justify-between">
          <div>
            <p className="text-yellow-800 font-medium">
              Compaction isn't reducing context
            </p>
            <p className="text-yellow-700 text-sm">{loopText}</p>
            {attempts && (
              <p className="text-yellow-700 text-xs mt-1">{attempts}</p>
            )}
          </div>
          <button
            type="button"
            onClick={onCompactionLoopOk}
            className="px-4 py-2 bg-yellow-600 text-white rounded-lg hover:bg-yellow-700 transition-colors text-sm"
          >
            OK
          </button>
        </div>
      </div>
    );
  }

  if (status === "context_overflow") {
    return (
      <div className="bg-red-100 border-l-4 border-red-500 p-4 mb-4">
        <div className="flex items-start">
          <div>
            <p className="text-red-700 font-medium">Context too small</p>
            <p className="text-red-600 text-sm whitespace-pre-line">
              {error ||
                "The model's context window cannot fit even the system prompt. Use a model with a larger context window, or start a new conversation."}
            </p>
            <p className="text-red-600 text-sm mt-2">
              Switching to a model with a larger context window is the only way
              forward — retrying will not help.
            </p>
          </div>
        </div>
      </div>
    );
  }

  return null;
}

// The retry counters are always on the wire while `llm_failed` / `retrying` is
// up (`retryAttempt`/`retryMax`), so a missing one is a contract violation. It
// renders as one rather than as a quietly shorter sentence: a banner that
// silently drops "attempt 2 of 4" would read as a normal failure.
function attemptLine(attempt, max) {
  if (typeof attempt !== "number" || typeof max !== "number") {
    return "Retry state missing from the server (reload the page and report this).";
  }
  return `${attempt} of ${max + 1} attempts failed.`;
}

function retryingTitle(attempt, max) {
  if (typeof attempt !== "number" || typeof max !== "number") {
    return "Retrying a failed model call";
  }
  return `Retrying a failed model call — attempt ${attempt + 1} of ${max + 1}`;
}
