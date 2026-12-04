import { describe, it, expect, vi, beforeEach } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";

import { EditAgentDialog } from "./EditAgentDialog";

let storeModels;

vi.mock("../store", () => ({
  useStore: () => storeModels,
}));

beforeEach(() => {
  storeModels = [
    {
      name: "gpt-4o",
      provider: "openai",
      thinking_levels: ["off", "low", "medium", "high"],
    },
    { name: "claude-3-opus", provider: "anthropic-provider" },
  ];
});

const current = {
  name: "gpt-4o",
  provider: "openai",
  thinking_level: "high",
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
    // agent's current one.
    // Changing the model resets the thinking level to the documented default,
    // so the stale choice is not carried onto the new model.
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "backup", thinking_level: "low" },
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
    });
  });

  it("has no working-directory field", () => {
    // A workspace is a *space* property (`spaces.workspace_path`), so the agent
    // dialog neither shows nor sends one.
    setup();
    expect(screen.queryByLabelText("Working Directory")).toBeNull();
  });

  it("initializes from the current values", () => {
    setup();
    expect(screen.getByLabelText("Thinking Level").value).toBe("high");
    expect(screen.getByLabelText("Model").value).toBe("openai/gpt-4o");
  });

  it("Reset reverts the form to the current values", () => {
    setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "low" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Reset" }));
    expect(screen.getByLabelText("Thinking Level").value).toBe("high");
  });

  it("Save emits the model", () => {
    const { onSave } = setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "low" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "openai", thinking_level: "low" },
    });
  });

  it("blocks Save when no model is selected", () => {
    setup({ current: { ...current, name: "", provider: null } });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(screen.getByRole("alert")).toHaveTextContent(/select a model/i);
  });

  it("resets the thinking level to the documented default when the model changes", () => {
    // A stale choice must not be carried across a model change, and the value
    // it resets to is the server's default (`"low"`), not a hardcoded "medium"
    // — `dot_config_js_defaults_test` pins the two together.
    setup();
    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "anthropic-provider/claude-3-opus" },
    });
    expect(screen.getByLabelText("Thinking Level").value).toBe("low");
  });

  it("offers the model's levels as suggestions, and accepts a level it does not list", () => {
    setup();
    fireEvent.change(screen.getByLabelText("Model"), {
      target: { value: "anthropic-provider/claude-3-opus" },
    });

    // The control is a free-text input backed by a <datalist>, not a <select>:
    // a provider may accept a level the system has never been taught, and a
    // model may accept a number, so neither can be expressed by a closed list.
    const input = screen.getByLabelText("Thinking Level");
    const suggestions = [
      ...document.querySelectorAll(
        `#${CSS.escape(input.getAttribute("list"))} option`,
      ),
    ].map((o) => o.value);

    expect(suggestions.length).toBeGreaterThan(0);
    expect(suggestions).toContain("xhigh");

    // Typed free text is carried through verbatim rather than rejected.
    fireEvent.change(input, { target: { value: "adaptive" } });
    expect(input.value).toBe("adaptive");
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
      target: { value: "50" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    expect(onSave).toHaveBeenCalledWith({
      model: { name: "gpt-4o", provider: "openai", thinking_level: "50" },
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
