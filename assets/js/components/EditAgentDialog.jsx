/**
 * EditAgentDialog — modal form for editing an active agent.
 *
 * Replaces the old "Pick a model" picker. Lets the user change the
 * agent's model (with thinking level). A single Save emits one `edit_agent`
 * channel action; Reset reverts the form to the agent's current values.
 *
 * There is no working directory here: a workspace is a *space* property
 * (`spaces.workspace_path`), so it is edited on the space, not on one of its
 * agents.
 *
 * Used by:
 *   - ChatPage header chip (always available)
 *   - ChatPage :model_missing repair banner
 *
 * Props:
 *   - `open`      — show/hide the modal.
 *   - `onClose`   — close the modal (Escape / backdrop / X).
 *   - `current`   — `{ name, provider, thinking_level }` — the agent's saved
 *                    values, used to initialize the form and for Reset.
 *   - `onSave`    — `({ model }) => void`, called when the user clicks Save.
 */

import { useEffect, useState } from "react";
import { useStore } from "../store";
import { findModel, modelLabel, modelRef } from "../utils/modelRef";

const DEFAULT_THINKING_LEVELS = ["off", "low", "medium", "high", "xhigh"];

export function EditAgentDialog({ open, onClose, current, onSave }) {
  const models = useStore((state) => state.models);

  // The select's value is a model *reference* (`"provider/name"`): the same
  // model name can be served by two providers, and only the pair identifies one.
  const [selectedRef, setSelectedRef] = useState("");
  const [selectedThinking, setSelectedThinking] = useState("medium");
  const [saveError, setSaveError] = useState(null);

  // The agent's current values as primitives: `current` is a fresh object on
  // every parent render, and depending on its identity would re-run the effect
  // below and silently revert a selection the user just made.
  const currentName = current?.name ?? null;
  const currentProvider = current?.provider ?? null;
  const currentThinking = current?.thinking_level ?? "medium";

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
      setSaveError(null);
    }
  }, [open, currentName, currentProvider, currentThinking]);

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
  const thinkingOptions = selectedModel?.thinking_levels?.length
    ? selectedModel.thinking_levels
    : DEFAULT_THINKING_LEVELS;

  const handleReset = () => {
    setSelectedRef(
      currentName
        ? modelRef({ name: currentName, provider: currentProvider })
        : "",
    );
    setSelectedThinking(currentThinking);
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
    onSave({
      model: {
        name: selectedModel.name,
        provider: selectedModel.provider ?? null,
        thinking_level: selectedThinking,
      },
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
          <div>
            <label
              htmlFor="edit-model-select"
              className="block text-sm font-medium text-gray-700 mb-1"
            >
              Model
            </label>
            <select
              id="edit-model-select"
              value={selectValue}
              onChange={(e) => {
                setSelectedRef(e.target.value);
                // Reset the thinking level on a model change so a
                // stale choice isn't carried over.
                setSelectedThinking("medium");
              }}
              className="w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm"
            >
              <option value="">Choose a model...</option>
              {models.map((model) => (
                <option key={modelRef(model)} value={modelRef(model)}>
                  {modelLabel(model)}
                </option>
              ))}
            </select>
          </div>

          <div>
            <label
              htmlFor="edit-thinking-select"
              className="block text-sm font-medium text-gray-700 mb-1"
            >
              Thinking Level
            </label>
            <select
              id="edit-thinking-select"
              value={selectedThinking}
              onChange={(e) => setSelectedThinking(e.target.value)}
              className="w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm"
            >
              {thinkingOptions.map((level) => (
                <option key={level} value={level}>
                  {level}
                </option>
              ))}
            </select>
          </div>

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
