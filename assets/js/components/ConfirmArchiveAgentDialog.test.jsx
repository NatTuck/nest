/**
 * ConfirmArchiveAgentDialog tests (#238).
 *
 * Archiving is not just a hide, so what this dialog owes the reader is the three
 * consequences before they agree to it: it stops the agent *and everything below
 * it*, it deletes the agent's `/tmp/<name>/` scratch directory irreversibly, and
 * everything else is undone with Restore. Those sentences are the contract, so
 * they are asserted rather than assumed, and the agent's name has to be in them.
 *
 * The rest is the dialog's own behaviour: a success closes it, an error reply
 * stays on screen with the dialog open, and a second click while the push is in
 * flight is not a second archive.
 */

import { describe, it, expect, beforeEach, vi } from "vitest";
import { fireEvent, render, screen } from "@testing-library/react";

import { ConfirmArchiveAgentDialog } from "./ConfirmArchiveAgentDialog";
import { archiveAgent } from "../channels";

vi.mock("../channels", () => ({
  archiveAgent: vi.fn(),
}));

const NAME = "grumpy-pinniped";
const SPACE_ID = 7;

function renderDialog(overrides = {}) {
  const props = {
    open: true,
    name: NAME,
    spaceId: SPACE_ID,
    onClose: vi.fn(),
    ...overrides,
  };
  return { ...render(<ConfirmArchiveAgentDialog {...props} />), props };
}

const confirm = () =>
  fireEvent.click(screen.getByRole("button", { name: "Archive" }));

beforeEach(() => {
  vi.clearAllMocks();
});

describe("ConfirmArchiveAgentDialog", () => {
  it("names the agent and the three consequences of archiving it", () => {
    renderDialog();

    expect(screen.getByRole("dialog")).toHaveAccessibleName(`Archive ${NAME}`);
    expect(
      screen.getByRole("heading", { name: `Archive ${NAME}?` }),
    ).toBeInTheDocument();

    // It stops the agent *and everything below it*.
    expect(
      screen.getByText(/stops the agent, and everything below it/),
    ).toBeInTheDocument();

    // The scratch directory is the one irreversible part, and it is named with
    // the path the user's own agent sees.
    expect(screen.getByText(`/tmp/${NAME}/`)).toBeInTheDocument();
    expect(screen.getByText(/irreversibly/)).toBeInTheDocument();

    // ...and the rest is not, which is the half that makes "irreversibly" mean
    // something: the agent and its children come back with Restore.
    expect(screen.getByText(/Restore/)).toBeInTheDocument();
    expect(screen.getByText(/Archived/)).toBeInTheDocument();
  });

  it("archives the named agent in its space, and closes on success", () => {
    archiveAgent.mockImplementation((_name, _spaceId, onOk) => onOk({}));

    const { props } = renderDialog();
    confirm();

    expect(archiveAgent).toHaveBeenCalledWith(
      NAME,
      SPACE_ID,
      expect.any(Function),
      expect.any(Function),
    );
    expect(props.onClose).toHaveBeenCalled();
  });

  it("keeps the dialog open with the server's refusal on screen", () => {
    archiveAgent.mockImplementation((_name, _spaceId, _onOk, onError) =>
      onError({ reason: "shared_read_only" }),
    );

    const { props } = renderDialog();
    confirm();

    // A shared agent can be read but not disposed of; the sentence says which.
    expect(screen.getByRole("alert")).toHaveTextContent(
      /shared with you — you can read it, but not archive it/i,
    );
    expect(props.onClose).not.toHaveBeenCalled();
  });

  it("words a refusal it has no sentence for from the server's own message", () => {
    archiveAgent.mockImplementation((_name, _spaceId, _onOk, onError) =>
      onError({ reason: "unknown_error", message: "Something specific." }),
    );

    renderDialog();
    confirm();

    expect(screen.getByRole("alert")).toHaveTextContent("Something specific.");
  });

  it("does not archive twice while the first push is in flight", () => {
    // The reply is what closes the dialog, so a second click would archive an
    // agent that is already gone and report a refusal for it.
    archiveAgent.mockImplementation(() => {});

    renderDialog();
    confirm();

    const inFlight = screen.getByRole("button", { name: /archiving/i });
    expect(inFlight).toBeDisabled();
    fireEvent.click(inFlight);

    expect(archiveAgent).toHaveBeenCalledTimes(1);
  });

  it("closes without archiving on Cancel", () => {
    const { props } = renderDialog();

    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));

    expect(archiveAgent).not.toHaveBeenCalled();
    expect(props.onClose).toHaveBeenCalled();
  });

  it("renders nothing while it is closed", () => {
    renderDialog({ open: false });

    expect(screen.queryByRole("dialog")).toBeNull();
  });
});
