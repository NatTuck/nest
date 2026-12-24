/**
 * Pure helpers for the agent fields shared by every form that creates or edits
 * an agent: the model picker, the reasoning-effort control and the max-tool-calls
 * override.
 *
 * They live here rather than in a component so the three forms
 * (`EditAgentDialog`, `SpawnAgentDialog`, `NewSpacePage`) compute the same
 * answer from the same server data and cannot drift apart.
 */

import { findModel } from "./modelRef";

/**
 * The reasoning-effort levels to offer when the selected model's catalog entry
 * reports none.
 *
 * The server is the authority on which levels a model accepts
 * (`thinking_levels` on each catalog entry); this short list is only the
 * fallback for a model the catalog has no entry for. Every value here is in
 * `Nest.DotConfig.thinking_levels/0` — `dot_config_js_defaults_test.exs` pins
 * that — so the fallback can never offer a level the server refuses by name.
 */
export const FALLBACK_THINKING_LEVELS = ["off", "low", "high", "xhigh"];

/**
 * The reasoning-effort levels to offer for the selected model.
 *
 * The server has already unioned the baseline list with whatever the model
 * advertised (`Nest.Models.ThinkingEffort.effective/2`), so its answer is used
 * as-is: re-unioning here would be the same rule computed twice, and a client
 * that quietly disagreed with the server would offer a level the server does
 * not know about.
 */
export function thinkingOptionsFor(models, modelRef) {
  const entry = findModel(models, modelRef);
  return entry?.thinking_levels?.length
    ? entry.thinking_levels
    : FALLBACK_THINKING_LEVELS;
}

/**
 * The resolved default reasoning-effort level for the selected model, or `null`
 * when nothing says. Shown as the `default (<level>)` option label so the UI
 * states the level that will actually be sent when the user leaves the choice
 * on "default".
 *
 * The catalog entry's `default_thinking_effort` is per-model (config.toml may
 * set it per model); when the entry is missing or names none, `globalDefault`
 * (the lobby `init` payload's `default_thinking_effort`) answers.
 */
export function thinkingDefaultFor(models, modelRef, globalDefault = null) {
  const entry = findModel(models, modelRef);
  return entry?.default_thinking_effort ?? globalDefault ?? null;
}

/**
 * Validate the max-tool-calls form field (string state, `""` = inherit).
 * Returns a user-facing error message or `null` when submittable.
 */
export function validateMaxToolCalls(value) {
  const trimmed = String(value ?? "").trim();
  if (trimmed === "") return null;

  const n = Number(trimmed);
  if (!Number.isInteger(n) || n < 1) {
    return "Max tool calls must be a whole number of at least 1.";
  }
  return null;
}

/**
 * The value to send for the max-tool-calls field: `null` for blank (inherit),
 * otherwise the whole number.
 */
export function parseMaxToolCalls(value) {
  const trimmed = String(value ?? "").trim();
  return trimmed === "" ? null : Number(trimmed);
}
