/**
 * Tests for `EditSpaceDialog` — the one form that edits a space's environment.
 *
 * It pins the three environment fields (a save sends all of them, because they
 * are one decision) and the context-warnings toggle that rides the same save,
 * the consequence sentence (any change releases the container, which is not
 * something the user can discover afterwards), the per-backend help text it
 * borrows from the New Space form, and a refused save: the server's reason has
 * to reach the user with the dialog still open.
 */
import { describe, it, expect, vi, beforeEach } from "vitest";
import { fireEvent, render, screen } from "@testing-library/react";

import {
  EDIT_SPACE_CONSEQUENCE,
  EDIT_SPACE_STOPS_WORK,
  EditSpaceDialog,
} from "./EditSpaceDialog";
import { sandboxBackendHelp } from "../utils/newSpaceForm";

const mocks = vi.hoisted(() => ({
  editSpace: vi.fn(),
  cancelEditSpace: vi.fn(),
}));

vi.mock("../channels", () => ({
  editSpace: mocks.editSpace,
  cancelEditSpace: mocks.cancelEditSpace,
}));

const space = {
  id: 7,
  name: "My Space",
  workspace_path: "/home/nat/ws",
  network_access: true,
  sandbox_backend: "bwrap",
  context_warnings: false,
  max_agents: 5,
  default_max_tool_calls: null,
};

function setup(overrides = {}) {
  const onClose = vi.fn();
  const utils = render(
    <EditSpaceDialog open onClose={onClose} space={space} {...overrides} />,
  );
  return { onClose, ...utils };
}

beforeEach(() => {
  mocks.editSpace.mockReset();
  mocks.cancelEditSpace.mockReset();
});

// The plan the server answers the first push with: the edit would stop work, so
// it is holding the space paused while the user decides.
const STOPPING_PLAN = {
  reason: "confirmation_required",
  agents: [{ name: "alpha", status: "streaming", jobs: 1 }],
  jobs: 2,
};

describe("EditSpaceDialog", () => {
  it("initializes every field from the space", () => {
    setup();

    expect(screen.getByLabelText("Workspace Path").value).toBe("/home/nat/ws");
    expect(screen.getByLabelText("Network access").checked).toBe(true);
    expect(screen.getByLabelText("Sandbox").value).toBe("bwrap");
    expect(screen.getByLabelText("Context warnings").checked).toBe(false);
    expect(screen.getByLabelText("Agent limit").value).toBe("5");
    expect(screen.getByLabelText("Default max tool calls").value).toBe("");
  });

  it("initializes the default max tool calls from the space", () => {
    setup({ space: { ...space, default_max_tool_calls: 12 } });
    expect(screen.getByLabelText("Default max tool calls").value).toBe("12");
  });

  it("flags a missing default max tool calls rather than silently editing a default", () => {
    // `undefined` is a row from a server that does not carry the key — a bug
    // to surface. `null` is the legitimate "use the server default".
    setup({ space: { ...space, default_max_tool_calls: undefined } });

    expect(screen.getByRole("alert").textContent).toMatch(
      /default max tool calls is missing from its record/,
    );
  });

  it("starts the context-warnings toggle off when the space has never set it", () => {
    // The column is off by default (issue #176), and a row from a server that
    // does not carry the key at all must read as off rather than as checked.
    setup({ space: { ...space, context_warnings: undefined } });

    expect(screen.getByLabelText("Context warnings").checked).toBe(false);
  });

  it("saves every field in one push and closes on success", () => {
    mocks.editSpace.mockImplementation((_id, _values, onOk) => onOk({}));
    const { onClose } = setup();

    fireEvent.change(screen.getByLabelText("Workspace Path"), {
      target: { value: "/home/nat/other" },
    });
    fireEvent.click(screen.getByLabelText("Network access"));
    fireEvent.change(screen.getByLabelText("Sandbox"), {
      target: { value: "docker" },
    });
    fireEvent.click(screen.getByLabelText("Context warnings"));
    fireEvent.change(screen.getByLabelText("Agent limit"), {
      target: { value: "12" },
    });
    fireEvent.change(screen.getByLabelText("Default max tool calls"), {
      target: { value: "30" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(mocks.editSpace).toHaveBeenCalledWith(
      7,
      {
        workspace_path: "/home/nat/other",
        network_access: false,
        sandbox_backend: "docker",
        context_warnings: true,
        max_agents: 12,
        default_max_tool_calls: 30,
      },
      expect.any(Function),
      expect.any(Function),
    );
    expect(onClose).toHaveBeenCalled();
  });

  it("states what a save does, including what a change costs", () => {
    setup();

    expect(screen.getByText(EDIT_SPACE_CONSEQUENCE)).toBeInTheDocument();
    // The two facts the user cannot discover afterwards.
    expect(EDIT_SPACE_CONSEQUENCE).toMatch(/every agent here is told/);
    expect(EDIT_SPACE_CONSEQUENCE).toMatch(
      /A change to a docker space releases its container.*\/tmp offloads, background-job logs and any running background job are lost/,
    );
  });

  it("reuses the New Space form's per-backend help text", () => {
    setup();

    expect(screen.getByText(sandboxBackendHelp("bwrap"))).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("Sandbox"), {
      target: { value: "none" },
    });

    expect(screen.getByText(sandboxBackendHelp("none"))).toBeInTheDocument();
    expect(sandboxBackendHelp("none")).toMatch(/cannot be enforced/);
  });

  it("shows the reason a save was refused, and stays open", () => {
    mocks.editSpace.mockImplementation((_id, _values, _onOk, onError) =>
      onError({ reason: "workspace_missing" }),
    );
    const { onClose } = setup();

    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(screen.getByRole("alert").textContent).toMatch(
      /working directory doesn't exist on the server/,
    );
    expect(onClose).not.toHaveBeenCalled();
  });

  it("blocks a save with no workspace path", () => {
    setup();

    fireEvent.change(screen.getByLabelText("Workspace Path"), {
      target: { value: "   " },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(mocks.editSpace).not.toHaveBeenCalled();
    expect(screen.getByRole("alert").textContent).toMatch(
      /Please enter a workspace path/,
    );
  });

  it("sends null default max tool calls when the field is left blank", () => {
    mocks.editSpace.mockImplementation((_id, _values, onOk) => onOk({}));
    setup({ space: { ...space, default_max_tool_calls: 12 } });

    fireEvent.change(screen.getByLabelText("Default max tool calls"), {
      target: { value: "" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(mocks.editSpace.mock.calls[0][1].default_max_tool_calls).toBeNull();
  });

  it("blocks a save with a non-positive default max tool calls", () => {
    setup();

    fireEvent.change(screen.getByLabelText("Default max tool calls"), {
      target: { value: "0" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(mocks.editSpace).not.toHaveBeenCalled();
    expect(screen.getByRole("alert").textContent).toMatch(
      /Default max tool calls must be a whole number of at least 1/,
    );
  });

  it("blocks a save with a non-positive agent limit", () => {
    setup();

    fireEvent.change(screen.getByLabelText("Agent limit"), {
      target: { value: "0" },
    });
    fireEvent.click(screen.getByRole("button", { name: "Save" }));

    expect(mocks.editSpace).not.toHaveBeenCalled();
    expect(screen.getByRole("alert").textContent).toMatch(
      /agent limit must be a whole number of at least 1/,
    );
  });

  it("flags a missing agent limit rather than silently editing a default", () => {
    // The column is NOT NULL and the payload always carries it; a row without
    // it is a bug, and the form says so instead of pretending the row had 5.
    setup({ space: { ...space, max_agents: undefined } });

    expect(screen.getByRole("alert").textContent).toMatch(
      /agent limit is missing from its record/,
    );
  });

  it("takes focus on open, so Escape reaches it without a click", () => {
    const { onClose } = setup();

    // The dialog is a modal; without this the keyboard only reaches it after a
    // click lands inside, which is what the Escape test below would otherwise
    // hide.
    expect(screen.getByLabelText("Workspace Path")).toHaveFocus();

    fireEvent.keyDown(document.activeElement, { key: "Escape" });

    expect(onClose).toHaveBeenCalled();
  });

  it("keeps what the user typed when the store replaces the space's row", () => {
    // The store swaps the whole object on every `space:updated` frame (another
    // session's edit, or a rejoin's `init`). The seed is keyed on the space's
    // *identity*, so a frame must not discard a form in progress.
    const { rerender } = render(
      <EditSpaceDialog open onClose={vi.fn()} space={space} />,
    );

    fireEvent.change(screen.getByLabelText("Workspace Path"), {
      target: { value: "/home/nat/typed" },
    });

    rerender(
      <EditSpaceDialog
        open
        onClose={vi.fn()}
        space={{ ...space, workspace_path: "/home/nat/elsewhere" }}
      />,
    );

    expect(screen.getByLabelText("Workspace Path").value).toBe(
      "/home/nat/typed",
    );

    // ...and a *different* space does re-seed.
    rerender(
      <EditSpaceDialog
        open
        onClose={vi.fn()}
        space={{ ...space, id: 8, workspace_path: "/home/nat/other-space" }}
      />,
    );

    expect(screen.getByLabelText("Workspace Path").value).toBe(
      "/home/nat/other-space",
    );
  });

  it("closes via a click on the backdrop, but not inside the panel", () => {
    const { onClose } = setup();
    const dialog = screen.getByRole("dialog", { name: "Edit space" });

    fireEvent.click(screen.getByLabelText("Workspace Path"));
    expect(onClose).not.toHaveBeenCalled();

    fireEvent.click(dialog);
    expect(onClose).toHaveBeenCalled();
  });

  it("renders nothing when closed", () => {
    const { container } = render(
      <EditSpaceDialog open={false} onClose={vi.fn()} space={space} />,
    );

    expect(container).toBeEmptyDOMElement();
  });

  it("says so, loudly, when it is opened without a space", () => {
    // The page only opens this for a space it found, so a missing one is a bug
    // in the caller — and an empty form would look like a real space with an
    // empty workspace, which a save would then write.
    setup({ space: null });

    expect(screen.getByRole("alert").textContent).toMatch(
      /opened without a space.*bug in the page/,
    );
    expect(screen.queryByLabelText("Workspace Path")).not.toBeInTheDocument();
  });
});

describe("EditSpaceDialog's confirmation step", () => {
  // Put the dialog into the state the server's `confirmation_required` answer
  // leaves it in: the plan on screen, the space paused on this session's behalf.
  function askFirst() {
    mocks.editSpace.mockImplementation((_id, _values, _onOk, onError) =>
      onError(STOPPING_PLAN),
    );
    const { onClose } = setup();
    fireEvent.click(screen.getByRole("button", { name: "Save" }));
    return { onClose };
  }

  it("asks before stopping work, and names what it would stop", () => {
    const { onClose } = askFirst();

    expect(screen.getByText(EDIT_SPACE_STOPS_WORK)).toBeInTheDocument();
    expect(screen.getByText("alpha")).toBeInTheDocument();
    expect(screen.getByText("(streaming)")).toBeInTheDocument();
    expect(
      screen.getByText(/2 background shell jobs will be stopped/),
    ).toBeInTheDocument();
    // The save did not happen, and the dialog stayed open.
    expect(onClose).not.toHaveBeenCalled();
  });

  it("continues with the confirmation flag, and only then", () => {
    askFirst();
    mocks.editSpace.mockImplementation((_id, _values, onOk) => onOk({}));

    fireEvent.click(screen.getByRole("button", { name: "Stop and save" }));

    expect(mocks.editSpace).toHaveBeenLastCalledWith(
      7,
      expect.objectContaining({ confirm: true }),
      expect.any(Function),
      expect.any(Function),
    );
  });

  it("cancels by releasing the pause, so the space is not left held", () => {
    const { onClose } = askFirst();

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));

    expect(mocks.cancelEditSpace).toHaveBeenCalledWith(7);
    expect(onClose).toHaveBeenCalled();
    // Nothing was written.
    expect(mocks.editSpace).toHaveBeenCalledTimes(1);
  });

  it("releases the pause when the dialog is dismissed without an answer", () => {
    // Closing the X, the backdrop or with Escape while the space is held has to
    // tell the server too, or the space stays paused until the claim expires.
    const { onClose } = askFirst();

    fireEvent.click(screen.getByRole("button", { name: "Close" }));

    expect(mocks.cancelEditSpace).toHaveBeenCalledWith(7);
    expect(onClose).toHaveBeenCalled();
  });
});
