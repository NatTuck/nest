/**
 * Pure helpers for the New Space form, extracted from `NewSpacePage` to
 * keep the page component under the source-line cap.
 */

import { THINKING_LEVELS } from "../components/providerConstants";
import { findModel } from "./modelRef";

/**
 * The reasoning-effort levels to offer when a model's own list is unavailable.
 *
 * This is `providerConstants.js`'s `THINKING_LEVELS`, re-exported under the name
 * the forms use, rather than a second copy: one list is pinned to the server's
 * `Nest.DotConfig.thinking_levels/0` by
 * `test/nest/dot_config_js_defaults_test.exs`, and a second unpinned copy would
 * be free to drift from it while looking authoritative.
 *
 * The list is a *vocabulary*, not a constraint — the picker also accepts free
 * text (a provider may invent a level) and numbers (V4.1-Flash takes 1..100), so
 * a level missing from it is still selectable and still sent.
 */
export const DEFAULT_THINKING_LEVELS = THINKING_LEVELS;

/**
 * The reasoning-effort value a new agent starts with. The server's default is
 * the same (`Nest.DotConfig.default_thinking_effort/0`), and it is sent
 * explicitly rather than omitted so the UI never hides what it sends.
 */
export const DEFAULT_THINKING_LEVEL = "low";

/**
 * The sandbox backends a space can be created with, in the order the
 * `<select>` offers them. The *server* is the authority on which values
 * are valid (and on what each one does); this list exists only so the
 * page and its tests agree on one set and one ordering.
 */
export const SANDBOX_BACKENDS = ["bwrap", "docker", "none"];

/** The backend a space gets unless the user picks another. */
export const DEFAULT_SANDBOX_BACKEND = "bwrap";

const SANDBOX_BACKEND_HELP = {
  bwrap:
    "Commands run in a bubblewrap sandbox; the sandbox caps (network and filesystem limits) are enforced.",
  docker:
    "Commands run in a Docker container shared by the space; only the workspace and the explicit .nest mounts are visible.",
  none: "Commands run directly on the host with no sandbox. The sandbox caps (network and filesystem limits) cannot be enforced.",
};

/**
 * Help text for a sandbox backend, rendered under the `<select>`. The
 * `none` text states plainly that the sandbox caps are unenforceable
 * there, because the commands run directly on the host.
 *
 * An unrecognised backend renders an obvious error rather than an empty
 * line: the value is constrained by `SANDBOX_BACKENDS` and by
 * `validateNewSpaceForm`, so reaching the fallback means the list here and
 * the value the form holds have drifted apart, which must not be silent.
 */
export function sandboxBackendHelp(backend) {
  return (
    SANDBOX_BACKEND_HELP[backend] ??
    `Unknown sandbox backend ${JSON.stringify(backend)}: this is a bug in the form, not a choice you can make.`
  );
}

/**
 * Resolve the reasoning-effort options for the selected model.
 *
 * The server has already unioned the baseline list with whatever the model
 * advertised (`Nest.Models.ThinkingEffort.effective/2`), so its answer is used
 * as-is: re-unioning here would be the same rule computed twice, and a client
 * that quietly disagreed with the server would offer a level the server does
 * not know about. The local list is only the fallback for a model the store
 * has no entry for.
 *
 * `selectedModel` is the model `<select>`'s value, which is a `modelRef` —
 * `"provider/name"` — because the same model name can come from two providers
 * and only the pair identifies one.
 */
export function resolveThinkingOptions(models, selectedModel) {
  const selectedModelData = findModel(models, selectedModel);
  return selectedModelData?.thinking_levels?.length
    ? selectedModelData.thinking_levels
    : DEFAULT_THINKING_LEVELS;
}

/**
 * Validate the new-space form before firing the lobby push.
 * Returns a user-facing error message or `null` when submittable.
 *
 * @param {object} params
 * @param {string} params.name — the space name input.
 * @param {string} params.selectedBlueprint — the blueprint `<select>` value.
 * @param {string} params.selectedModel — the model `<select>` value, a
 *   `modelRef` (`"provider/name"`).
 * @param {string} params.sandboxBackend — the sandbox `<select>` value.
 * @param {boolean} params.requiresWorkspace — whether the selected
 *   blueprint's root vocation expects a workspace.
 * @param {string} params.workspacePath — the workspace path input.
 * @returns {string | null}
 */
export function validateNewSpaceForm({
  name,
  selectedBlueprint,
  selectedModel,
  sandboxBackend,
  requiresWorkspace,
  workspacePath,
}) {
  if (!name?.trim()) {
    return "Please enter a space name";
  }
  if (!selectedBlueprint) {
    return "Please select a blueprint";
  }
  if (!selectedModel) {
    return "Please select a model";
  }
  if (!SANDBOX_BACKENDS.includes(sandboxBackend)) {
    return "Please select a sandbox backend";
  }
  if (requiresWorkspace && !workspacePath?.trim()) {
    return "Please specify a workspace path";
  }
  return null;
}
