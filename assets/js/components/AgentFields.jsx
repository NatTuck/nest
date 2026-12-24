/**
 * AgentFields — the agent portion of every agent form: model, reasoning effort
 * and max tool calls.
 *
 * One component for all three forms (`EditAgentDialog`, `SpawnAgentDialog`, and
 * the root-agent portion of `NewSpacePage`) so the fields, their labels and
 * their semantics cannot drift apart. The form owns the state; this only renders
 * the controls and reports changes.
 *
 * The model `<select>`'s value is a model *reference* (`"provider/name"`): the
 * same model name can be served by two providers, and only the pair identifies
 * one.
 *
 * Props:
 *   - `models` — the catalog entries.
 *   - `modelRef` — the selected model reference, or `""`.
 *   - `onModelChange(ref)` — called with the chosen reference. The caller resets
 *     the thinking level on a model change.
 *   - `thinking` — the reasoning-effort value (`null` = default).
 *   - `onThinkingChange(value)`.
 *   - `maxToolCalls` — the max-tool-calls field's string state (`""` = inherit).
 *   - `onMaxToolCallsChange(string)`.
 *   - `maxToolCallsDefault` — the resolved default cap to show as the field's
 *     placeholder and help text, or `null` when unknown.
 *   - `disabled` — disable every control while a submit is in flight.
 *   - `className` — the full field class string, replacing the modal default.
 *   - `idPrefix` — prefix for the controls' ids (default `"agent"`).
 *   - `modelOptions` — optional explicit `{value, label}` options for the model
 *     `<select>`, for the New Space form's `gpt-4` fallback when the catalog is
 *     empty.
 *   - `modelLabelAction` — optional element rendered beside the Model label (the
 *     New Space form's rescan button).
 *   - `modelAfter` — optional element rendered under the Model select (the New
 *     Space form's scan-pending notice).
 */

import { modelLabel, modelRef } from "../utils/modelRef";
import { thinkingDefaultFor, thinkingOptionsFor } from "../utils/agentForm";
import { useStore } from "../store";
import { ThinkingEffortInput } from "./ThinkingEffortInput";

const DEFAULT_FIELD_CLASS =
  "w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm disabled:opacity-50";

export function AgentFields({
  models,
  modelRef: selectedRef,
  onModelChange,
  thinking,
  onThinkingChange,
  maxToolCalls,
  onMaxToolCallsChange,
  maxToolCallsDefault = null,
  disabled = false,
  className,
  idPrefix = "agent",
  modelOptions,
  modelLabelAction,
  modelAfter,
}) {
  const fieldClass = className ?? DEFAULT_FIELD_CLASS;
  const labelClass = className
    ? "block text-sm font-medium text-gray-700 mb-2"
    : "block text-sm font-medium text-gray-700 mb-1";
  const wrapClass = className ? "space-y-6 mb-6" : "space-y-4";

  const options =
    modelOptions ??
    (models || []).map((model) => ({
      value: modelRef(model),
      label: modelLabel(model),
    }));
  const globalDefault = useStore(
    (state) => state.defaultThinkingEffort ?? null,
  );
  const thinkingOptions = thinkingOptionsFor(models, selectedRef);
  const defaultValue = thinkingDefaultFor(models, selectedRef, globalDefault);

  return (
    <div className={wrapClass}>
      <div>
        {modelLabelAction ? (
          <div className="flex items-end justify-between mb-2 gap-3">
            <label
              htmlFor={`${idPrefix}-model-select`}
              className="block text-sm font-medium text-gray-700"
            >
              Model
            </label>
            {modelLabelAction}
          </div>
        ) : (
          <label htmlFor={`${idPrefix}-model-select`} className={labelClass}>
            Model
          </label>
        )}
        <select
          id={`${idPrefix}-model-select`}
          value={selectedRef}
          onChange={(e) => onModelChange(e.target.value)}
          disabled={disabled}
          className={fieldClass}
        >
          <option value="">Choose a model…</option>
          {options.map((option) => (
            <option key={option.value} value={option.value}>
              {option.label}
            </option>
          ))}
        </select>
        {modelAfter}
      </div>

      <div>
        <label htmlFor={`${idPrefix}-thinking-select`} className={labelClass}>
          Thinking Level
        </label>
        <ThinkingEffortInput
          // A model change is an external reset: remounting closes "Other…"
          // even when the previous value was already `null` (picked Other and
          // typed nothing), which no prop-value effect could observe.
          key={selectedRef}
          value={thinking}
          onChange={onThinkingChange}
          options={thinkingOptions}
          defaultValue={defaultValue}
          label="Thinking Level"
          inputId={`${idPrefix}-thinking-select`}
          disabled={disabled}
          className={fieldClass}
        />
      </div>

      <div>
        <label htmlFor={`${idPrefix}-max-tool-calls`} className={labelClass}>
          Max tool calls
        </label>
        <input
          id={`${idPrefix}-max-tool-calls`}
          type="number"
          min="1"
          step="1"
          value={maxToolCalls}
          onChange={(e) => onMaxToolCallsChange(e.target.value)}
          placeholder={
            maxToolCallsDefault == null ? "" : String(maxToolCallsDefault)
          }
          disabled={disabled}
          className={fieldClass}
        />
        <p className="mt-1 text-sm text-gray-500">
          {maxToolCallsDefault == null
            ? "Leave blank to use the server default."
            : `Leave blank to use the default of ${maxToolCallsDefault}.`}
        </p>
      </div>
    </div>
  );
}
