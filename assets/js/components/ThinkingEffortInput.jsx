/**
 * The reasoning-effort control: a `<select>` of the levels the server reports
 * for the selected model, plus an "Other…" option that reveals a text field.
 *
 * Three kinds of value are legal:
 *
 *   * a level from the model's list (the server has already unioned the
 *     baseline with whatever the model advertised);
 *   * `null` — "default": the server's configured default applies, and the
 *     option's label states the resolved level (`default (low)`) so the UI
 *     never hides what will be sent;
 *   * anything else — a level nobody has taught the system (a provider may
 *     invent one), or a number, for a model that takes a numeric range
 *     (V4.1-Flash: 1..100). Those are reached through "Other…".
 *
 * A value that is not in the option list selects "Other…" and prefills the
 * text field, so opening a form holding `50` or `"adaptive"` and saving it
 * unchanged cannot silently rewrite it to a listed level.
 *
 * The typed value is passed through as a string and normalised by the server
 * (`Nest.DotConfig.ThinkingEffort.parse/1`), which is the one place that decides
 * a digit-only string means the integer it spells. That is what keeps `"50"` and
 * `50` from meaning different things: the number reaches the wire as a JSON
 * number, which is the only form V4.1-Flash accepts.
 */

import { useEffect, useRef, useState } from "react";

/** The modal-field size (`EditAgentDialog`). */
const FIELD_CLASS =
  "w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm";

/** The dense row size (the provider editor's model row). */
const ROW_CLASS =
  "w-32 px-2 py-1 text-sm border border-gray-300 rounded-md outline-none focus:ring-2 focus:ring-blue-500";

const VARIANT_CLASS = { field: FIELD_CLASS, row: ROW_CLASS };

/** The option value that switches the control into free-text mode. */
const OTHER = "__other__";

/**
 * @param {object} props
 * @param {string|number|null} props.value — the current level, or `null` for
 *   "default".
 * @param {(value: string|number|null) => void} props.onChange — called with a
 *   chosen level, the raw text from "Other…", or `null` when cleared; the
 *   server normalises it.
 * @param {string[]} props.options — the levels to offer.
 * @param {string|number|null} [props.defaultValue] — the resolved level the
 *   "default" option stands for; its label is `default (<value>)` when known.
 * @param {string} props.label — accessible name.
 * @param {string} [props.inputId] — id for the `<select>`, for a `<label for>`.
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
  defaultValue = null,
  label,
  inputId,
  variant = "field",
  disabled = false,
  className,
}) {
  // "Other…" mode is local: it can be on while the value is still `null` (the
  // user just picked the option and has not typed yet). `ownNull` marks a `null`
  // that this control itself produced, so the effect below can tell it from an
  // external reset (a model change, which the caller answers by setting the
  // value to `null`) and only closes the text field for the external one.
  const [otherMode, setOtherMode] = useState(false);
  const ownNull = useRef(false);

  const optionValues = (options || []).map(String);
  const strValue = value == null || value === "" ? "" : String(value);
  const isOption = strValue !== "" && optionValues.includes(strValue);
  const isOtherValue = strValue !== "" && !isOption;
  const showOther = otherMode || isOtherValue;
  // While "Other…" mode is on the select shows it even though the value may
  // still be `null` (the user picked the option and has not typed yet).
  const selectValue = otherMode
    ? OTHER
    : strValue === ""
      ? ""
      : isOption
        ? strValue
        : OTHER;

  useEffect(() => {
    if (isOption) {
      setOtherMode(false);
      ownNull.current = false;
      return;
    }
    if (strValue === "" && otherMode) {
      if (ownNull.current) {
        ownNull.current = false;
        return;
      }
      setOtherMode(false);
    }
  }, [strValue, isOption, otherMode]);

  const defaultLabel =
    defaultValue == null ? "default" : `default (${defaultValue})`;

  const handleSelect = (next) => {
    if (next === OTHER) {
      ownNull.current = true;
      setOtherMode(true);
      onChange(null);
      return;
    }
    setOtherMode(false);
    ownNull.current = false;
    onChange(next === "" ? null : next);
  };

  const handleOtherText = (text) => {
    if (text === "") {
      ownNull.current = true;
      onChange(null);
    } else {
      ownNull.current = false;
      onChange(text);
    }
  };

  const fieldClass = className ?? VARIANT_CLASS[variant];

  return (
    <>
      <select
        id={inputId}
        value={selectValue}
        onChange={(e) => handleSelect(e.target.value)}
        aria-label={label}
        disabled={disabled}
        className={fieldClass}
      >
        <option value="">{defaultLabel}</option>
        {optionValues.map((level) => (
          <option key={level} value={level}>
            {level}
          </option>
        ))}
        <option value={OTHER}>Other…</option>
      </select>
      {showOther && (
        <input
          type="text"
          value={value == null ? "" : String(value)}
          onChange={(e) => handleOtherText(e.target.value)}
          aria-label={`${label} (other)`}
          placeholder="e.g. 37 or adaptive"
          autoComplete="off"
          spellCheck={false}
          disabled={disabled}
          className={
            className ??
            (variant === "row"
              ? "w-32 px-2 py-1 text-sm border border-gray-300 rounded-md outline-none focus:ring-2 focus:ring-blue-500"
              : "mt-1 w-full px-3 py-2 border border-gray-300 rounded-lg focus:ring-2 focus:ring-blue-500 focus:border-transparent outline-none text-sm")
          }
        />
      )}
    </>
  );
}
