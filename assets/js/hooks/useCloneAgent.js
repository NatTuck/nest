/**
 * The clone action (#238): "copy this agent as it was at this message", as a
 * callback the message list can call.
 *
 * Extracted from `ChatPage` for the source-file cap, and because the two
 * decisions it makes are its own:
 *
 *   * **Where the reader goes.** The server generates the clone's name and
 *     replies with it, and the page navigates there. A clone is idle with
 *     nothing to show, so leaving the reader on the parent's transcript would
 *     look like the click did nothing. A reply with no name is a server bug with
 *     nowhere to go, and it says so rather than doing nothing.
 *   * **Where a refusal goes.** The page's inline error banner, worded by
 *     `describeCloneError`, because a message row has no room for one and a
 *     silent failure is indistinguishable from a click that missed.
 */

import { useCallback } from "react";
import { useNavigate } from "react-router-dom";

import { cloneAgent } from "../channels";
import { describeCloneError } from "../utils/chatErrors.js";

/**
 * @param {object} options
 * @param {string} options.name the agent being cloned
 * @param {number|null} options.spaceId the space it is in, from the route
 * @param {string} options.spaceSlug the route's space slug, for the clone's URL
 * @param {(message: string|null) => void} options.setError the page's error
 *   banner setter
 * @returns {(index: number) => void} the handler a message row calls with its
 *   own index — the message the clone forks at
 */
export function useCloneAgent({ name, spaceId, spaceSlug, setError }) {
  const navigate = useNavigate();

  return useCallback(
    (index) => {
      setError(null);

      cloneAgent(
        name,
        spaceId,
        index,
        (reply) => {
          if (!reply?.name) {
            setError(
              "The server created the clone but did not name it, so there is nowhere to go.",
            );
            return;
          }

          navigate(
            `/space/${spaceSlug}/agent/${encodeURIComponent(reply.name)}`,
          );
        },
        (err) => setError(describeCloneError(err)),
      );
    },
    [name, spaceId, spaceSlug, navigate, setError],
  );
}
