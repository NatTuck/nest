/**
 * What a finished model rescan owes the user when it did not learn everything.
 *
 * The server answers the `rescan_models` push once per scan, and the scan is
 * over either way — so the spinner clears and the button comes back. But a scan
 * whose budget expired is finished with providers still silent, and the catalog
 * it produced is missing whatever they would have said. The reply carries that
 * list as `pending`; without this line the client cannot tell that scan from one
 * where every provider answered, which is the same lie the probe budget fixed
 * for the common case (#239), left in place for the case the budget cannot
 * cover.
 *
 * A reply with no `pending` at all is *not* a clean scan: it is a server that
 * did not say, and it gets its own wording rather than nothing — "we were not
 * told" must never render as "nothing is missing".
 */

/**
 * The status line, or nothing at all.
 *
 * `reply` is the `rescan_models` reply, or `null` before this view has seen one
 * finish. `className` is the caller's outer spacing: the two pages place this
 * line differently, and the wording must stay identical between them.
 */
export function ScanPendingNotice({ reply, className = "" }) {
  const message = describePending(reply);
  if (!message) return null;

  return (
    <p role="status" className={`text-xs text-amber-700 ${className}`.trim()}>
      {message}
    </p>
  );
}

/**
 * The line's wording: `null` when there is nothing to say (no reply yet, or
 * every provider answered), otherwise a short status — how many providers did
 * not answer, which ones, and what that means for the list on screen.
 */
function describePending(reply) {
  if (!reply) return null;

  const pending = reply.pending;
  if (!Array.isArray(pending)) {
    return "The scan finished, but its reply did not say which providers answered — the model list may be incomplete.";
  }
  if (pending.length === 0) return null;

  const providers =
    pending.length === 1 ? "1 provider" : `${pending.length} providers`;

  return `The scan finished, but ${providers} did not answer in time (${pending.join(
    ", ",
  )}) — the model list may be incomplete. Late answers will still arrive.`;
}
