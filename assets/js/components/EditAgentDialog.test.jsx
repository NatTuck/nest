import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";

import { EditAgentDialog } from "./EditAgentDialog";

let storeModels;
let storeDefaults;

vi.mock("../store", () => ({
  useStore: (selector) =>
    selector({ models: storeModels, ...(storeDefaults || {}) }),
}));

beforeEach(() => {
  storeDefaults = { defaultMaxToolCalls: 25, defaultThinkingEffort: "medium" };
  storeModels = [
    {
      name: "gpt-4o",
      provider: "openai",
      thinking_levels: ["off", "low", "medium", "high"],
      default_thinking_effort: "low",
    },
    { name: "claude-3-opus", provider: "anthropic-provider" },
  ];
});

const current = {
  name: "gpt-4o",
  provider: "openai",
  thinking_level: "high",
  max_tool_calls: null,
};

function setup(overrides = {}) {
  const onSave = vi.fn();
  const onClose = vi.fn();
  render(
    <EditAgentDialog
      open
      onClose={onClose}
      onSave={onSave}
      current={current}
      {...overrides}
    />,
  );
  return { onSave, onClose };
}

describe("EditAgentDialog", () => {
  it("offers both providers' copies of a model name, and saves the chosen one", () => {
    storeModels = [
      {
        name: "gpt-4o",
        provider: "openai",
        thinking_levels: ["off", "low", "medium", "high"],
      },
      { name: "gpt-4o", provider: "backup" },
    ];

    const { onSave } = setup();

    expect(
      screen.getByRole("option", { name: "gpt-4o (openai)" }),
    ).toBeInTheDocument();
    expect(
      screen.getByRole("option", { name: "gpt-4o (backup)" }),
    ).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "backup/gpt-4o" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    // The pair is the identity: the provider must be the chosen one, not the
    // agent's current one. Changing the model resets the thinking level to
    // default (`null`), so the stale choice is not carried onto the new model.
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "backup", thinking_level: null },
      max_tool_calls: null,
    });
  });

  it("selects a provider-less row whose model name contains a slash", () => {
    // A row persisted before the provider was part of the model's identity: the
    // reference is just the name, and a name with a slash looks like a
    // `provider/name` pair. The pair misses, the whole reference is tried as a
    // name, and the entry's own provider comes back with the save — so the
    // dialog neither shows nothing nor keeps the row provider-less.
    storeModels = [{ name: "vllm/Qwen3.5-35B", provider: "vllm" }];

    const { onSave } = setup({
      current: {
        name: "vllm/Qwen3.5-35B",
        provider: null,
        thinking_level: "medium",
      },
    });

    // The select holds the *entry's* reference, which for this entry is the
    // provider plus that slashed name — not the bare name the row carried.
    expect(screen.getByLabelText("Model").value).toBe("vllm/vllm/Qwen3.5-35B");

    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(onSave).toHaveBeenCalledWith({
      model: {
        name: "vllm/Qwen3.5-35B",
        provider: "vllm",
        thinking_level: "medium",
      },
      max_tool_calls: null,
    });
  });

  it("has no working-directory field", () => {
    // A workspace is a *space* property (`spaces.workspace_path`), so the agent
    // dialog neither shows nor sends one.
    setup();
    expect(screen.queryByLabelText("Working Directory")).toBeNull();
  });

  it("initializes from the current values", () => {
    setup({ current: { ...current, max_tool_calls: 12 } });
    expect(screen.getByLabelText("Thinking Level").value).toBe("high");
    expect(screen.getByLabelText("Model").value).toBe("openai/gpt-4o");
    expect(screen.getByLabelText("Max tool calls").value).toBe("12");
  });

  it("Reset reverts the form to the current values", () => {
    setup({ current: { ...current, max_tool_calls: 12 } });
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "low" },
    });
    fireEvent.change(screen.getByLabelText("Max tool calls"), {
      target: { value: "30" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Reset" }));
    expect(screen.getByLabelText("Thinking Level").value).toBe("high");
    expect(screen.getByLabelText("Max tool calls").value).toBe("12");
  });

  it("Save emits the model and the max tool calls override", () => {
    const { onSave } = setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "low" },
    });
    fireEvent.change(screen.getByLabelText("Max tool calls"), {
      target: { value: "37" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "openai", thinking_level: "low" },
      max_tool_calls: 37,
    });
  });

  it("sends null max tool calls when the field is left blank", () => {
    const { onSave } = setup({ current: { ...current, max_tool_calls: 12 } });
    fireEvent.change(screen.getByLabelText("Max tool calls"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).toHaveBeenCalledWith(
      expect.objectContaining({ max_tool_calls: null }),
    );
  });

  it("blocks Save with an invalid max tool calls value", () => {
    const { onSave } = setup();
    fireEvent.change(screen.getByLabelText("Max tool calls"), {
      target: { value: "0" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).not.toHaveBeenCalled();
    expect(screen.getByRole("alert")).toHaveTextContent(
      /whole number of at least 1/i,
    );
  });

  it("shows the resolved default as the placeholder and help text", () => {
    setup({ spaceDefaultMaxToolCalls: 40 });
    const field = screen.getByLabelText("Max tool calls");
    expect(field).toHaveAttribute("placeholder", "40");
    expect(
      screen.getByText("Leave blank to use the default of 40."),
    ).toBeInTheDocument();
  });

  it("falls back to the server default when the space names none", () => {
    setup({ spaceDefaultMaxToolCalls: null });
    expect(screen.getByLabelText("Max tool calls")).toHaveAttribute(
      "placeholder",
      "25",
    );
  });

  it("blocks Save when no model is selected", () => {
    setup({ current: { ...current, name: "", provider: null } });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByRole("alert")).toHaveTextContent(/select a model/i);
  });

  it("resets the thinking level to default when the model changes", () => {
    // A stale choice must not be carried across a model change: the control
    // goes back to the "default" option (value ""), which sends null.
    setup();
    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "anthropic-provider/claude-3-opus" },
    });
    expect(screen.getByLabelText("Thinking Level").value).toBe("");
  });

  it("offers the model's levels, the default option with the resolved level, and Other…", () => {
    setup();
    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "anthropic-provider/claude-3-opus" },
    });

    const select = screen.getByLabelText("Thinking Level");
    const options = [...select.querySelectorAll("option")].map((o) => o.value);

    // The model reports no `thinking_levels` and no per-model default, so the
    // fallback list is offered and the global default (store) labels the
    // default option.
    expect(options).toEqual(["", "off", "low", "high", "xhigh", "__other__"]);
    expect(
      screen.getByRole("option", { name: "default (medium)" }),
    ).toBeInTheDocument();

    // Choosing a level sends it.
    fireEvent.change(select, { target: { value: "high" } });
    expect(select.value).toBe("high");

    // "Other…" reveals the text field, and typed free text is carried through
    // verbatim rather than rejected.
    fireEvent.change(select, { target: { value: "__other__" } });
    const other = screen.getByLabelText("Thinking Level (other)");
    fireEvent.change(other, { target: { value: "adaptive" } });
    expect(other.value).toBe("adaptive");
  });

  it("uses the model's reported levels when the server sends them", () => {
    setup();
    const select = screen.getByLabelText("Thinking Level");
    const options = [...select.querySelectorAll("option")].map((o) => o.value);
    expect(options).toEqual(["", "off", "low", "medium", "high", "__other__"]);
    // gpt-4o's resolved default is low, so the default option states it.
    expect(
      screen.getByRole("option", { name: "default (low)" }),
    ).toBeInTheDocument();
  });

  it("closes an empty Other… input when the model changes", () => {
    // Picking Other… and typing nothing leaves the value at `null`; changing
    // the model must still reset the control so the stale text field does not
    // stay open over the new model's levels.
    setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "__other__" },
    });
    expect(screen.getByLabelText("Thinking Level (other)")).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "anthropic-provider/claude-3-opus" },
    });
    expect(screen.queryByLabelText("Thinking Level (other)")).toBeNull();
    expect(screen.getByLabelText("Thinking Level").value).toBe("");
  });

  it("shows Other… prefilled for a value not in the list", () => {
    // A saved numeric or free-text level must not be silently rewritten to a
    // listed level when the dialog opens and is saved unchanged.
    setup({
      current: { ...current, thinking_level: "50" },
    });
    expect(screen.getByLabelText("Thinking Level").value).toBe("__other__");
    expect(screen.getByLabelText("Thinking Level (other)").value).toBe("50");
  });

  it("passes a numeric level through as typed, for the server to normalise", () => {
    // The dialog sends what was typed; `Nest.DotConfig.ThinkingEffort.parse/1`
    // is what turns a digit-only string into the integer, and the number-ness on
    // the wire is pinned by `dot_config_thinking_test.exs` and
    // `providers_serialize_test.exs`. Asserting the string here is therefore the
    // honest claim: this test would pass with server-side normalisation deleted,
    // so it must not pretend to prove it.
    const { onSave } = setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "__other__" },
    });
    fireEvent.change(screen.getByLabelText("Thinking Level (other)"), {
      target: { value: "50" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "openai", thinking_level: "50" },
      max_tool_calls: null,
    });
  });

  it("renders nothing when closed", () => {
    setup({ open: false });
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("closes via the close button", () => {
    const { onClose } = setup();
    fireEvent.click(screen.getByRole("button", { name: "Close" }));
    expect(onClose).toHaveBeenCalled();
  });

  it("closes via the Escape key", () => {
    const { onClose } = setup();
    fireEvent.keyDown(screen.getByRole("dialog"), { key: "Escape" });
    expect(onClose).toHaveBeenCalled();
  });

  it("closes via a backdrop click", () => {
    const { onClose } = setup();
    const dialog = screen.getByRole("dialog");
    fireEvent.click(dialog, { target: dialog });
    expect(onClose).toHaveBeenCalled();
  });
});
