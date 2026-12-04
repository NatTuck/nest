/**
 * The reasoning-effort control: a free-text input backed by a `<datalist>`.
 *
 * Three kinds of value are legal, and a single `<select>` cannot express all of
 * them, which is why this is an input rather than a dropdown:
 *
 *   * a level from the model's list (the datalist offers them, and the server
 *     has already unioned the baseline with whatever the model advertised);
 *   * a level nobody has taught the system — a provider may invent one, and
 *     refusing to send it would make that model unreachable;
 *   * a number, for a model that takes a numeric range (V4.1-Flash: 1..100).
 *
 * The typed value is passed through as a string and normalised by the server
 * (`Nest.DotConfig.ThinkingEffort.parse/1`), which is the one place that decides
 * a digit-only string means the integer it spells. That is what keeps `"50"` and
 * `50` from meaning different things: the number reaches the wire as a JSON
 * number, which is the only form V4.1-Flash accepts.
 *
 * An empty field means "not stated" and is sent as `null`, letting the server's
 * configured default apply — it is not the same as `"none"`, which is a level
 * meaning "no thinking".
 */

import { useId } from "react";

/** The modal-field size (`EditAgentDialog`). */
const FIELD_CLASS =
  "w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm";

/** The dense row size (the provider editor's model row). */
const ROW_CLASS =
  "w-32 px-2 py-1 text-sm border border-gray-300 rounded-md outline-none focus:ring-2 focus:ring-blue-500";

const VARIANT_CLASS = { field: FIELD_CLASS, row: ROW_CLASS };

/**
 * @param {object} props
 * @param {string|number|null} props.value — the current level, or `null`.
 * @param {(value: string|number|null) => void} props.onChange — called with the
 *   raw text, or `null` when cleared; the server normalises it.
 * @param {string[]} props.options — levels to offer as suggestions.
 * @param {string} props.label — accessible name.
 * @param {string} [props.inputId] — id for the `<input>`, for a `<label for>`.
 * @param {"field"|"row"} [props.variant] — which size to render.
 * @param {boolean} [props.disabled] — disable the control while a submit is in
 *   flight. A host that disables its other fields must disable this one too, or
 *   the form can change underneath the request it already sent.
 * @param {string} [props.className] — replaces the variant's classes entirely.
 *   A host whose fields are a different size (the New Space page's `px-4 py-3`
 *   fields) passes its own full class string; it *replaces* rather than merges,
 *   because two overlapping Tailwind sizes resolve by stylesheet order rather
 *   than by attribute order, which is not something a caller can reason about.
 */
export function ThinkingEffortInput({
  value,
  onChange,
  options,
  label,
  inputId,
  variant = "field",
  disabled = false,
  className,
}) {
  const listId = useId();

  return (
    <>
      <input
        id={inputId}
        type="text"
        list={listId}
        value={value ?? ""}
        onChange={(e) =>
          onChange(e.target.value === "" ? null : e.target.value)
        }
        aria-label={label}
        placeholder={variant === "row" ? "thinking-effort" : "default"}
        autoComplete="off"
        spellCheck={false}
        disabled={disabled}
        className={className ?? VARIANT_CLASS[variant]}
      />
      <datalist id={listId}>
        {options.map((level) => (
          <option key={level} value={level} />
        ))}
      </datalist>
    </>
  );
}
