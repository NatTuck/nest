import { useState } from "react";
import { describe, it, expect, vi } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";

import { ThinkingEffortInput } from "./ThinkingEffortInput";

const OPTIONS = ["off", "low", "high", "xhigh"];

function setup(props = {}) {
  const onChange = vi.fn();
  const utils = render(
    <ThinkingEffortInput
      value={null}
      onChange={onChange}
      options={OPTIONS}
      label="Thinking Level"
      {...props}
    />,
  );
  return { onChange, ...utils };
}

describe("ThinkingEffortInput", () => {
  it("renders the default option, every reported level, and Other…", () => {
    setup({ defaultValue: "low" });

    const select = screen.getByLabelText("Thinking Level");
    const options = [...select.querySelectorAll("option")].map((o) => o.value);

    expect(options).toEqual(["", "off", "low", "high", "xhigh", "__other__"]);
    expect(
      screen.getByRole("option", { name: "default (low)" }),
    ).toBeInTheDocument();
  });

  it("labels the default option just 'default' when the resolved value is unknown", () => {
    setup({ defaultValue: null });
    expect(screen.getByRole("option", { name: "default" })).toBeInTheDocument();
  });

  it("shows the current level selected", () => {
    setup({ value: "high" });
    expect(screen.getByLabelText("Thinking Level").value).toBe("high");
  });

  it("reports null when the default option is chosen", () => {
    const { onChange } = setup({ value: "high" });
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "" },
    });
    expect(onChange).toHaveBeenCalledWith(null);
  });

  it("reports the chosen level", () => {
    const { onChange } = setup();
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "xhigh" },
    });
    expect(onChange).toHaveBeenCalledWith("xhigh");
  });

  it("reveals a text field for Other…, and reports the raw text", () => {
    function Stateful() {
      const [value, setValue] = useState(null);
      return (
        <ThinkingEffortInput
          value={value}
          onChange={setValue}
          options={OPTIONS}
          label="Thinking Level"
        />
      );
    }
    render(<Stateful />);
    const select = screen.getByLabelText("Thinking Level");

    expect(screen.queryByLabelText("Thinking Level (other)")).toBeNull();
    fireEvent.change(select, { target: { value: "__other__" } });
    expect(select.value).toBe("__other__");

    const other = screen.getByLabelText("Thinking Level (other)");
    fireEvent.change(other, { target: { value: "37" } });
    expect(other.value).toBe("37");

    // Clearing the text field is "not stated" again.
    fireEvent.change(other, { target: { value: "" } });
    expect(other.value).toBe("");
  });

  it("shows Other… prefilled when the value is not in the option list", () => {
    setup({ value: 50 });
    expect(screen.getByLabelText("Thinking Level").value).toBe("__other__");
    expect(screen.getByLabelText("Thinking Level (other)").value).toBe("50");
  });

  it("closes Other… when the value moves back to a listed level", () => {
    const { rerender } = render(
      <ThinkingEffortInput
        value={50}
        onChange={() => {}}
        options={OPTIONS}
        label="Thinking Level"
      />,
    );
    expect(screen.getByLabelText("Thinking Level (other)")).toBeInTheDocument();

    rerender(
      <ThinkingEffortInput
        value="low"
        onChange={() => {}}
        options={OPTIONS}
        label="Thinking Level"
      />,
    );
    expect(screen.queryByLabelText("Thinking Level (other)")).toBeNull();
    expect(screen.getByLabelText("Thinking Level").value).toBe("low");
  });

  it("disables both the select and the Other text field when disabled", () => {
    setup({ value: 50, disabled: true });
    expect(screen.getByLabelText("Thinking Level")).toBeDisabled();
    expect(screen.getByLabelText("Thinking Level (other)")).toBeDisabled();
  });

  it("closes Other… when the caller remounts the control for a new model", () => {
    // `AgentFields` keys the control on the selected model reference, so a
    // model change remounts it. Without the remount, a value that was already
    // `null` (picked Other… and typed nothing) would not change, so no
    // value-driven effect could observe the external reset.
    function Host({ modelRef, value, onValue }) {
      return (
        <ThinkingEffortInput
          key={modelRef}
          value={value}
          onChange={onValue}
          options={OPTIONS}
          label="Thinking Level"
        />
      );
    }

    function Stateful() {
      const [modelRef, setModelRef] = useState("a");
      const [value, setValue] = useState(null);
      return (
        <>
          <button type="button" onClick={() => setModelRef("b")}>
            switch model
          </button>
          <Host modelRef={modelRef} value={value} onValue={setValue} />
        </>
      );
    }

    render(<Stateful />);
    fireEvent.change(screen.getByLabelText("Thinking Level"), {
      target: { value: "__other__" },
    });
    expect(screen.getByLabelText("Thinking Level (other)")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "switch model" }));
    expect(screen.queryByLabelText("Thinking Level (other)")).toBeNull();
    expect(screen.getByLabelText("Thinking Level").value).toBe("");
  });
});
