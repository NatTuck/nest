/**
 * What a finished model rescan owes the user when it did not learn everything.
 *
 * The server answers the `rescan_models` push once per scan, and the scan is
 * over either way — so the spinner clears and the button comes back. But a scan
 * can be finished without being complete, in two ways, and the reply names both:
 *
 * - `pending` — providers that never answered before the scan's budget expired.
 * - `failed` — providers whose `/models` fetch errored, so their models were
 *   dropped from the catalog rather than refreshed.
 *
 * Either list being non-empty means the list on screen may be missing a
 * provider's models. Without this line the client cannot tell that scan from one
 * where every provider answered, which is the same lie the probe budget fixed
 * for the common case (#239), left in place for the cases the budget cannot
 * cover — and a provider that is simply down would leave no trace at all.
 *
 * A reply with neither list is *not* a clean scan: it is a server that did not
 * say, and it gets its own wording rather than nothing — "we were not told" must
 * never render as "nothing is missing".
 *
 * The line describes one scan's outcome, so it is true for as long as it is
 * shown: nothing retracts it as a late answer arrives. It is cleared when the
 * next rescan starts.
 */

/**
 * The status line, mounted whether or not there is anything to say.
 *
 * `reply` is the `rescan_models` reply, or `null` before this view has seen one
 * finish. `className` is the caller's outer spacing: the two pages place this
 * line differently, and the wording must stay identical between them.
 */
export function ScanPendingNotice({ reply, className = "" }) {
  const message = describeOutcome(reply);

  // The element is always in the DOM and only its text changes: a live region
  // that mounts *with* its content is not announced by some screen readers. An
  // empty one has no text and takes the caller's spacing with it, so it is not
  // a blank line either.
  return (
    <p
      role="status"
      className={`text-xs text-amber-700 ${message ? className : ""}`.trim()}
    >
      {message}
    </p>
  );
}

/**
 * The line's wording: `""` when there is nothing to say (no reply yet, or every
 * provider answered), otherwise a short status — how many providers are missing
 * from the list, which ones, and in what way.
 */
function describeOutcome(reply) {
  if (!reply) return "";

  const { pending, failed } = reply;
  if (!Array.isArray(pending) || !Array.isArray(failed)) {
    return "The scan finished, but its reply did not say which providers answered — the model list may be incomplete.";
  }

  const missing = [];
  if (pending.length > 0) {
    missing.push(
      `${providerCount(pending)} did not answer in time (${pending.join(", ")})`,
    );
  }
  if (failed.length > 0) {
    missing.push(
      `${providerCount(failed)} failed to list their models (${failed.join(", ")})`,
    );
  }
  if (missing.length === 0) return "";

  return `The scan finished, but ${missing.join(
    " and ",
  )} — the model list may be incomplete.`;
}

function providerCount(names) {
  return names.length === 1 ? "1 provider" : `${names.length} providers`;
}
