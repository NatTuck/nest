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
    // The refusals this dialog can really receive, and what each one says. A
    // reason the client has no sentence for is rendered from the server's own
    // `message` rather than as a bare code.
    const cases = [
      [
        "shared_read_only",
        { reason: "shared_read_only" },
        /shared with you — you can read it, but not archive it/i,
      ],
      [
        "unknown_error",
        { reason: "unknown_error", message: "Something specific." },
        "Something specific.",
      ],
    ];

    for (const [label, reply, expected] of cases) {
      archiveAgent.mockImplementation((_name, _spaceId, _onOk, onError) =>
        onError(reply),
      );

      const { props, unmount } = renderDialog();
      confirm();

      expect(screen.getByRole("alert"), label).toHaveTextContent(expected);
      expect(props.onClose, label).not.toHaveBeenCalled();

      unmount();
    }
  });

  it("does not carry a refusal or an in-flight push into the next opening", () => {
    // The tree renders one of these per active row and keeps it mounted, so
    // nothing resets this state by itself. Both halves are covered here because
    // they are the same claim — a fresh opening starts clean — and they need
    // different replies to reach: an error reply clears `archiving` on its own,
    // while a push whose reply never arrived (a socket dropped mid-send) is the
    // only way `archiving` stays true, and while it is true Cancel, Escape and
    // the backdrop are all disabled.
    const { rerender, props } = renderDialog();

    const reopen = () => {
      rerender(<ConfirmArchiveAgentDialog {...props} open={false} />);
      rerender(<ConfirmArchiveAgentDialog {...props} open={true} />);
    };

    archiveAgent.mockImplementation((_name, _spaceId, _onOk, onError) =>
      onError({ reason: "shared_read_only" }),
    );

    confirm();
    expect(screen.getByRole("alert")).toBeInTheDocument();

    reopen();
    expect(screen.queryByRole("alert")).toBeNull();

    archiveAgent.mockImplementation(() => {});
    confirm();
    expect(screen.getByRole("button", { name: /archiving/i })).toBeDisabled();

    reopen();
    expect(screen.getByRole("button", { name: "Archive" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Cancel" })).toBeEnabled();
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
