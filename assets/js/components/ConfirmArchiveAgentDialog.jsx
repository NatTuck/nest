/**
 * ConfirmArchiveAgentDialog — the confirmation before an agent is archived
 * (#238).
 *
 * Archiving is not just a hide, so it is not a one-click action and not an
 * "are you sure?" with nothing to read: it stops the agent (and everything
 * below it), and the stop removes the agent's `/tmp/<name>/` scratch directory
 * with the process. Restore brings the rows back — the directory is made again,
 * empty, the next time the agent runs — which is why exactly one of the three
 * consequences below says "irreversibly" and the other two do not.
 *
 * The dialog owns its own push, like `SpawnAgentDialog`: the caller says which
 * agent, and the server's reply is what closes it. Nothing is applied to the
 * store here — `Supervisor.archive_agent/2` broadcasts `agent:archived` for
 * every agent it archived, and the lobby channel forwards it, so the tree moves
 * the rows whether or not this dialog is still open.
 */

import { useEffect, useState } from "react";

import { archiveAgent } from "../channels";
import { describeArchiveError } from "../utils/chatErrors";

export function ConfirmArchiveAgentDialog({ open, name, spaceId, onClose }) {
  const [archiving, setArchiving] = useState(false);
  const [error, setError] = useState(null);

  // Each opening starts from a clean slate. The tree renders one of these per
  // active row and keeps it mounted — `open` only decides what it returns — so
  // without this a refusal would still be on screen the next time the dialog is
  // opened, attributed to an attempt the user has not made yet. `archiving` is
  // the worse half: a push whose reply never arrived (a socket dropped mid-send)
  // leaves it `true`, and while it is true Cancel, Escape and the backdrop are
  // all disabled, so the modal cannot be dismissed at all.
  //
  // Keyed on `open` alone: a lobby frame that replaces this row's agent while
  // the dialog is open must not wipe a refusal the user is reading.
  useEffect(() => {
    if (!open) return;

    setArchiving(false);
    setError(null);
  }, [open]);

  if (!open) {
    return null;
  }

  const confirm = () => {
    // No double submit: the reply is what closes the dialog, so a second click
    // would archive an agent that is already gone and report a refusal.
    if (archiving) return;

    setArchiving(true);
    setError(null);

    archiveAgent(
      name,
      spaceId,
      () => {
        setArchiving(false);
        onClose();
      },
      (err) => {
        setArchiving(false);
        setError(describeArchiveError(err));
      },
    );
  };

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label={`Archive ${name}`}
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 backdrop-blur-sm"
      onKeyDown={(event) => {
        if (event.key === "Escape" && !archiving) onClose();
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget && !archiving) onClose();
      }}
    >
      <div className="bg-white rounded-2xl shadow-2xl w-full max-w-md mx-4 overflow-hidden flex max-h-[90dvh] flex-col">
        <div className="px-6 py-4 border-b border-gray-200">
          <h2 className="text-lg font-semibold text-gray-900">
            Archive {name}?
          </h2>
        </div>

        <div className="px-6 py-4 space-y-3 min-h-0 flex-1 overflow-y-auto">
          <ul className="space-y-2 text-sm text-gray-700">
            <li>
              It <strong>stops the agent, and everything below it</strong>. No
              turn of theirs runs again until they are restored.
            </li>
            <li>
              It <strong>deletes the agent&apos;s scratch directory</strong>{" "}
              <code className="rounded bg-gray-100 px-1 py-0.5 text-xs">
                /tmp/{name}/
              </code>{" "}
              — irreversibly. Anything left there is gone.
            </li>
            <li>
              Everything else can be undone: the agent, and its children, move
              to the space&apos;s <strong>Archived</strong> group, where{" "}
              <strong>Restore</strong> brings them back with their history.
            </li>
          </ul>

          {error && (
            <p className="text-sm text-red-600" role="alert">
              {error}
            </p>
          )}
        </div>

        <div className="px-6 py-4 border-t border-gray-200 bg-gray-50 flex items-center justify-end gap-2">
          <button
            type="button"
            onClick={onClose}
            disabled={archiving}
            className="px-4 py-2 rounded-lg text-sm font-medium text-gray-600 hover:bg-gray-100 transition-colors disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="button"
            onClick={confirm}
            disabled={archiving}
            className="px-4 py-2 rounded-lg text-sm font-medium text-white bg-red-600 hover:bg-red-700 transition-colors disabled:opacity-50"
          >
            {archiving ? "Archiving…" : "Archive"}
          </button>
        </div>
      </div>
    </div>
  );
}

export default ConfirmArchiveAgentDialog;
