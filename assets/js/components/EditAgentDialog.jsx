/**
 * EditAgentDialog — modal form for editing an active agent.
 *
 * Replaces the old "Pick a model" picker. Lets the user change the agent's
 * model (with thinking level) and its max-tool-calls override. A single Save
 * emits one `edit_agent` channel action; Reset reverts the form to the agent's
 * current values.
 *
 * There is no working directory here: a workspace is a *space* property
 * (`spaces.workspace_path`), so it is edited on the space, not on one of its
 * agents.
 *
 * The agent fields themselves (model, thinking level, max tool calls) are
 * `AgentFields`, shared with the spawn form and the New Space page so the three
 * cannot drift apart.
 *
 * Used by:
 *   - ChatPage header chip (always available)
 *   - ChatPage :model_missing repair banner
 *
 * Props:
 *   - `open`      — show/hide the modal.
 *   - `onClose`   — close the modal (Escape / backdrop / X).
 *   - `current`   — `{ name, provider, thinking_level, max_tool_calls }` — the
 *                    agent's saved values, used to initialize the form and for
 *                    Reset.
 *   - `spaceDefaultMaxToolCalls` — the space's default cap (nullable), shown as
 *                    the max-tool-calls placeholder and help text.
 *   - `onSave`    — `({ model, max_tool_calls }) => void`, called on Save.
 */

import { useEffect, useState } from "react";
import { useStore } from "../store";
import { findModel, modelRef } from "../utils/modelRef";
import { parseMaxToolCalls, validateMaxToolCalls } from "../utils/agentForm";
import { AgentFields } from "./AgentFields";

export function EditAgentDialog({
  open,
  onClose,
  current,
  spaceDefaultMaxToolCalls = null,
  onSave,
}) {
  const models = useStore((state) => state.models);
  const serverDefaultMaxToolCalls = useStore(
    (state) => state.defaultMaxToolCalls ?? null,
  );

  // The select's value is a model *reference* (`"provider/name"`): the same
  // model name can be served by two providers, and only the pair identifies one.
  const [selectedRef, setSelectedRef] = useState("");
  const [selectedThinking, setSelectedThinking] = useState(null);
  const [maxToolCalls, setMaxToolCalls] = useState("");
  const [saveError, setSaveError] = useState(null);

  // The agent's current values as primitives: `current` is a fresh object on
  // every parent render, and depending on its identity would re-run the effect
  // below and silently revert a selection the user just made.
  const currentName = current?.name ?? null;
  const currentProvider = current?.provider ?? null;
  const currentThinking = current?.thinking_level ?? null;
  const currentMaxToolCalls = current?.max_tool_calls ?? null;

  // Initialize the form from the agent's current values whenever the
  // modal opens.
  useEffect(() => {
    if (open) {
      setSelectedRef(
        currentName
          ? modelRef({ name: currentName, provider: currentProvider })
          : "",
      );
      setSelectedThinking(currentThinking);
      setMaxToolCalls(
        Number.isInteger(currentMaxToolCalls)
          ? String(currentMaxToolCalls)
          : "",
      );
      setSaveError(null);
    }
  }, [
    open,
    currentName,
    currentProvider,
    currentThinking,
    currentMaxToolCalls,
  ]);

  if (!open) {
    return null;
  }

  const selectedModel = findModel(models, selectedRef);
  // The select's value must be the *entry's* reference. A row persisted before
  // the provider was part of the model's identity carries a bare name, and it
  // resolves through `findModel` to an entry whose canonical reference differs
  // (a provider plus that same slashed name). Holding the raw ref would leave
  // the select showing nothing while Save still worked.
  const selectValue = selectedModel ? modelRef(selectedModel) : selectedRef;
  const effectiveDefault =
    spaceDefaultMaxToolCalls ?? serverDefaultMaxToolCalls;

  const handleReset = () => {
    setSelectedRef(
      currentName
        ? modelRef({ name: currentName, provider: currentProvider })
        : "",
    );
    setSelectedThinking(currentThinking);
    setMaxToolCalls(
      Number.isInteger(currentMaxToolCalls) ? String(currentMaxToolCalls) : "",
    );
    setSaveError(null);
  };

  const handleSave = () => {
    // A reference that resolves to nothing is not a selection: the catalog may
    // serve that name from several providers (which is why `findModel` refuses
    // a bare name then), and guessing one would change the agent's endpoint
    // without the user saying so.
    if (!selectedModel) {
      setSaveError("Please select a model.");
      return;
    }
    const maxError = validateMaxToolCalls(maxToolCalls);
    if (maxError) {
      setSaveError(maxError);
      return;
    }
    onSave({
      model: {
        name: selectedModel.name,
        provider: selectedModel.provider ?? null,
        thinking_level: selectedThinking,
      },
      max_tool_calls: parseMaxToolCalls(maxToolCalls),
    });
  };

  const handleKeyDown = (e) => {
    if (e.key === "Escape") onClose();
  };

  return (
    <div
      role="dialog"
      aria-modal="true"
      aria-label="Edit agent"
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 backdrop-blur-sm"
      onKeyDown={handleKeyDown}
      onClick={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      {/* `max-h` + a scrolling body: a form taller than a phone's viewport must
          scroll inside the panel, not push its own buttons off the screen. */}
      <div className="bg-white rounded-2xl shadow-2xl w-full max-w-lg mx-4 overflow-hidden flex max-h-[90dvh] flex-col">
        <div className="px-6 py-4 border-b border-gray-200 flex items-center justify-between">
          <h2 className="text-lg font-semibold text-gray-900">Edit agent</h2>
          <button
            type="button"
            onClick={onClose}
            aria-label="Close"
            className="text-gray-400 hover:text-gray-600 transition-colors p-1"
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
          <AgentFields
            models={models}
            modelRef={selectValue}
            onModelChange={(ref) => {
              setSelectedRef(ref);
              // Reset the thinking level on a model change so a stale choice
              // isn't carried over.
              setSelectedThinking(null);
            }}
            thinking={selectedThinking}
            onThinkingChange={setSelectedThinking}
            maxToolCalls={maxToolCalls}
            onMaxToolCallsChange={setMaxToolCalls}
            maxToolCallsDefault={effectiveDefault}
            idPrefix="edit"
          />

          {saveError && (
            <p className="text-sm text-red-600" role="alert">
              {saveError}
            </p>
          )}
        </div>

        <div className="px-6 py-4 border-t border-gray-200 bg-gray-50 flex items-center justify-end gap-2">
          <button
            type="button"
            onClick={handleReset}
            className="px-4 py-2 rounded-lg text-sm font-medium text-gray-700 hover:bg-gray-200 transition-colors"
          >
            Reset
          </button>
          <button
            type="button"
            onClick={onClose}
            className="px-4 py-2 rounded-lg text-sm font-medium text-gray-600 hover:bg-gray-100 transition-colors"
          >
            Cancel
          </button>
          <button
            type="button"
            onClick={handleSave}
            className="px-4 py-2 rounded-lg text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 transition-colors"
          >
            Save
          </button>
        </div>
      </div>
    </div>
  );
}
