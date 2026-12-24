/**
 * SpawnAgentDialog — the manual "spawn an agent in this space" form (#209).
 *
 * It creates a **top-level** agent: a peer of the space's root, not a child of
 * anything in the tree. That is what makes it a space-level action rather than
 * something an agent asks for, and it is why the control lives on the space's
 * own page.
 *
 * The agent fields — model, thinking level, max tool calls — are `AgentFields`,
 * shared with the edit dialog and the New Space page so the three cannot drift
 * apart. Nothing here invents a default for the *name*: a blank name is left out
 * of the payload, which is what tells the server to generate one. A blank max
 * tool calls field means "inherit" and is omitted from the payload.
 *
 * Nothing is added to the store when the push succeeds. The server broadcasts
 * `agent_created` and `channels.js` applies it, so the tree is the server's
 * statement rather than this dialog's guess; a spawn that the server refused
 * half-way cannot leave a phantom row behind.
 */

import { useEffect, useState } from "react";

import { spawnAgent } from "../channels";
import { describeCreateError } from "../utils/chatErrors";
import { findModel } from "../utils/modelRef";
import { parseMaxToolCalls, validateMaxToolCalls } from "../utils/agentForm";
import { AgentFields } from "./AgentFields";
import { useStore } from "../store";

/**
 * The reply's own words, for the refusals a spawn can actually receive.
 *
 * `describeCreateError` is the New Space form's, and two of its arms are wrong
 * here — its `vocation_not_found` names a blueprint, and its default says
 * "Failed to create space" — so this delegates the arms whose wording holds
 * (the `"none"`-backend collisions, where the payload carries the other space's
 * name or the path) and words the vocation ones for an agent. Anything else
 * falls back to what the server said.
 */
const SPAWN_REFUSALS = {
  scratch_name_in_use: (err) => describeCreateError(err),
  scratch_path_taken: (err) => describeCreateError(err),
  vocation_not_found: () =>
    "That agent vocation no longer exists. Pick another one.",
  missing_vocation: () => "No agent vocation is configured on the server.",
  model_required: () => "Choose a model — an agent with none cannot run.",
  invalid_max_tool_calls: () =>
    "Max tool calls must be a whole number of at least 1.",
  // The case the server's own comment names: a dialog left open while the
  // space is archived from another tab. The reply carries no message, so
  // without this the operator sees the raw code.
  space_archived: () => "This space is archived. Unarchive it to add an agent.",
  // The space is at its agent cap (#225). The reply carries the limit; the
  // fallback words the same refusal without it rather than rendering
  // "undefined" should a reply ever arrive without the detail.
  agent_limit: (err) =>
    Number.isInteger(err?.limit)
      ? `This space has reached its limit of ${err.limit} agents. Archive an agent you no longer need, then try again.`
      : "This space has reached its agent limit. Archive an agent you no longer need, then try again.",
};

function spawnErrorMessage(err) {
  const describe = SPAWN_REFUSALS[err?.reason];
  if (describe) return describe(err);
  return err?.message || err?.reason || "Failed to spawn the agent.";
}

export function SpawnAgentDialog({
  open,
  onClose,
  spaceId,
  blueprint,
  spaceDefaultMaxToolCalls = null,
  onSpawned,
}) {
  const vocations = useStore((state) => state.vocations) ?? [];
  const models = useStore((state) => state.models) ?? [];
  const serverDefaultMaxToolCalls = useStore(
    (state) => state.defaultMaxToolCalls ?? null,
  );

  const [name, setName] = useState("");
  const [vocation, setVocation] = useState("");
  // The select's value is a model *reference* (`"provider/name"`): the same
  // model name can be served by two providers, and only the pair identifies one.
  const [selectedModel, setSelectedModel] = useState("");
  const [thinking, setThinking] = useState(null);
  const [maxToolCalls, setMaxToolCalls] = useState("");
  const [error, setError] = useState(null);
  const [spawning, setSpawning] = useState(false);

  // Each opening starts from a clean form: the previous spawn's name, error and
  // in-flight flag are not this one's. Keyed on `open` alone — a lobby frame that
  // replaces `vocations` or `blueprints` while the form is open must not wipe what
  // the operator has typed.
  useEffect(() => {
    if (!open) return;
    setName("");
    setVocation("");
    setSelectedModel("");
    setThinking(null);
    setMaxToolCalls("");
    setError(null);
    setSpawning(false);
  }, [open]);

  if (!open) {
    return null;
  }

  // The vocation's default is derived, not stored: a space spawned by hand is
  // almost always the same kind of agent as its root, so the blueprint's root
  // vocation is what the select shows until the operator picks another — and it
  // is what gets sent, because the server is told what the select displays. An
  // empty store (the lobby's `init` has not landed) falls back to nothing, and
  // then the payload omits the field rather than inventing one.
  const chosenVocation =
    vocation || blueprint?.root_vocation || vocations[0]?.slug || "";

  // A model is required: an agent created without one starts blocked on
  // `:model_missing`, which is a state to recover from, not a way to spawn — the
  // server refuses the push, and the button says so before it is pressed.
  const chosenModel = findModel(models, selectedModel);
  const effectiveDefault =
    spaceDefaultMaxToolCalls ?? serverDefaultMaxToolCalls;

  const submit = () => {
    // No double submit: the push is in flight and the reply is what closes the
    // dialog, so a second click would spawn a second agent.
    if (spawning || !chosenModel) return;

    const maxError = validateMaxToolCalls(maxToolCalls);
    if (maxError) {
      setError(maxError);
      return;
    }
    const parsedMax = parseMaxToolCalls(maxToolCalls);

    const payload = {
      space_id: spaceId,
      // Omitted, not empty: a blank name means "generate one".
      ...(name.trim() ? { name: name.trim() } : {}),
      ...(chosenVocation ? { vocation: chosenVocation } : {}),
      model: {
        name: chosenModel.name,
        provider: chosenModel.provider ?? null,
        thinking_level: thinking,
      },
      ...(parsedMax !== null ? { max_tool_calls: parsedMax } : {}),
    };

    setSpawning(true);
    setError(null);

    spawnAgent(
      payload,
      (reply) => {
        setSpawning(false);
        if (onSpawned) onSpawned(reply?.name ?? null);
        onClose();
      },
      (err) => {
        setSpawning(false);
        setError(spawnErrorMessage(err));
      },
    );
  };

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label="Spawn agent"
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 backdrop-blur-sm"
      onKeyDown={(event) => {
        if (event.key === "Escape" && !spawning) onClose();
      }}
      onClick={(event) => {
        if (event.target === event.currentTarget && !spawning) onClose();
      }}
    >
      <div className="bg-white rounded-2xl shadow-2xl w-full max-w-lg mx-4 overflow-hidden flex max-h-[90dvh] flex-col">
        <div className="px-6 py-4 border-b border-gray-200 flex items-center justify-between">
          <h2 className="text-lg font-semibold text-gray-900">Spawn agent</h2>
          <button
            type="button"
            onClick={onClose}
            disabled={spawning}
            aria-label="Close"
            className="text-gray-400 hover:text-gray-600 transition-colors p-1 disabled:opacity-50"
          >
            <svg
              className="w-5 h-5"
              fill="none"
              stroke="currentColor"
              viewBox="0 0 24 24"
              aria-hidden="true"
            >
              <path
                strokeLinecap="round"
                strokeLinejoin="round"
                strokeWidth={2}
                d="M6 18L18 6M6 6l12 12"
              />
            </svg>
          </button>
        </div>

        <div className="px-6 py-4 space-y-4 min-h-0 flex-1 overflow-y-auto">
          <p className="text-sm text-gray-600">
            A new top-level agent in this space, alongside its root.
          </p>

          <div>
            <label
              htmlFor="spawn-name"
              className="block text-sm font-medium text-gray-700 mb-1"
            >
              Name <span className="font-normal text-gray-500">(optional)</span>
            </label>
            <input
              id="spawn-name"
              type="text"
              value={name}
              onChange={(event) => setName(event.target.value)}
              placeholder="Leave blank to generate one"
              disabled={spawning}
              className="w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm disabled:opacity-50"
            />
          </div>

          <div>
            <label
              htmlFor="spawn-vocation"
              className="block text-sm font-medium text-gray-700 mb-1"
            >
              Vocation
            </label>
            <select
              id="spawn-vocation"
              value={chosenVocation}
              onChange={(event) => setVocation(event.target.value)}
              disabled={spawning}
              className="w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm disabled:opacity-50"
            >
              {vocations.length === 0 && (
                <option value="">No vocations available</option>
              )}
              {vocations.map((held) => (
                <option key={held.slug} value={held.slug}>
                  {held.name}
                </option>
              ))}
            </select>
          </div>

          <AgentFields
            models={models}
            modelRef={selectedModel}
            onModelChange={(ref) => {
              setSelectedModel(ref);
              setThinking(null);
            }}
            thinking={thinking}
            onThinkingChange={setThinking}
            maxToolCalls={maxToolCalls}
            onMaxToolCallsChange={setMaxToolCalls}
            maxToolCallsDefault={effectiveDefault}
            disabled={spawning}
            idPrefix="spawn"
          />

          {!chosenModel && (
            <p className="text-xs text-gray-500">
              A model is required — an agent with none cannot run.
            </p>
          )}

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
            disabled={spawning}
            className="px-4 py-2 rounded-lg text-sm font-medium text-gray-600 hover:bg-gray-100 transition-colors disabled:opacity-50"
          >
            Cancel
          </button>
          <button
            type="button"
            onClick={submit}
            disabled={spawning || !chosenModel}
            className="px-4 py-2 rounded-lg text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 transition-colors disabled:opacity-50"
          >
            {spawning ? "Spawning…" : "Spawn"}
          </button>
        </div>
      </div>
    </div>
  );
}

export default SpawnAgentDialog;
