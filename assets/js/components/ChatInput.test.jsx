/**
 * ChatInput Component Tests
 *
 * Covers keyboard handling (Enter, Shift+Enter, Ctrl/Cmd+Enter, IME),
 * the send button, disabled state, controlled value handling, and
 * auto-resize behavior up to the max height.
 */

import { describe, it, expect, vi } from "vitest";
import { render, screen, fireEvent } from "@testing-library/react";
import { ChatComposer } from "./ChatComposer";
import { ChatInput } from "./ChatInput";

function setup(props = {}) {
  const onChange = vi.fn();
  const onSend = vi.fn();
  const onStop = vi.fn();
  const onModeChange = vi.fn();
  const utils = render(
    <ChatInput
      value={props.value ?? ""}
      onChange={props.onChange ?? onChange}
      onSend={props.onSend ?? onSend}
      onStop={props.onStop ?? onStop}
      isBusy={props.isBusy ?? false}
      stopping={props.stopping ?? false}
      disabled={props.disabled ?? false}
      frozen={props.frozen ?? false}
      placeholder={props.placeholder ?? "Type a message..."}
      modes={props.modes}
      mode={props.mode}
      onModeChange={props.onModeChange ?? onModeChange}
      commands={props.commands}
    />,
  );
  const textarea = props.frozen ? null : screen.getByLabelText("Message");
  // Send is always rendered (busy or not); Stop joins it while the
  // agent is busy. The Stop/Stopping button is looked up by aria-label.
  const sendButton = screen.queryByRole("button", { name: /send/i });
  const stopButton = screen.queryByRole("button", { name: /stop/i });
  return {
    ...utils,
    textarea,
    sendButton,
    stopButton,
    onChange: props.onChange ?? onChange,
    onSend: props.onSend ?? onSend,
    onStop: props.onStop ?? onStop,
    onModeChange: props.onModeChange ?? onModeChange,
  };
}

describe("ChatInput", () => {
  describe("rendering", () => {
    it("renders a one-row textarea that the desktop holds at two rows", () => {
      const { textarea, sendButton } = setup();
      expect(textarea.tagName).toBe("TEXTAREA");
      // One row on a phone — the composer is the biggest fixed block on a 640px
      // screen — and it grows as the reader types. From `lg` up `min-h` keeps the
      // two-row height the desktop has always had, so the field's box there is
      // the same 68px it was when `rows` was 2.
      expect(textarea).toHaveAttribute("rows", "1");
      expect(textarea.className).toContain("lg:min-h-[68px]");
      expect(sendButton).toBeInTheDocument();
    });

    it("uses the provided placeholder", () => {
      setup({ placeholder: "Connect to send messages..." });
      expect(
        screen.getByPlaceholderText("Connect to send messages..."),
      ).toBeInTheDocument();
    });

    it("reflects the controlled value", () => {
      const { textarea } = setup({ value: "hello there" });
      expect(textarea.value).toBe("hello there");
    });

    it("shows a Ctrl+Enter reminder on the Send button", () => {
      setup();
      expect(screen.getByText("Ctrl+Enter")).toBeInTheDocument();
    });
  });

  describe("typing", () => {
    it("calls onChange with the new value when the user types", () => {
      const { textarea, onChange } = setup();
      fireEvent.change(textarea, { target: { value: "hi" } });
      expect(onChange).toHaveBeenCalledWith("hi");
    });
  });

  describe("keyboard handling", () => {
    it("inserts a newline on Enter (no modifier) and does not send", () => {
      const { textarea, onSend } = setup({ value: "line 1" });
      fireEvent.keyDown(textarea, { key: "Enter", shiftKey: false });
      expect(onSend).not.toHaveBeenCalled();
      // The default newline insertion is a browser behavior; jsdom may not
      // actually mutate .value for textarea via keyDown, so we just verify
      // onSend was not called and preventDefault was not called.
    });

    it("inserts a newline on Shift+Enter and does not send", () => {
      const { textarea, onSend } = setup({ value: "line 1" });
      fireEvent.keyDown(textarea, { key: "Enter", shiftKey: true });
      expect(onSend).not.toHaveBeenCalled();
    });

    it("sends on Ctrl+Enter and does not insert a newline", () => {
      const { textarea, onSend } = setup({ value: "hello" });
      const event = fireEvent.keyDown(textarea, {
        key: "Enter",
        ctrlKey: true,
      });
      expect(onSend).toHaveBeenCalledTimes(1);
      expect(event).toBe(false);
    });

    it("sends on Meta+Enter (Cmd on macOS)", () => {
      const { textarea, onSend } = setup({ value: "hello" });
      fireEvent.keyDown(textarea, { key: "Enter", metaKey: true });
      expect(onSend).toHaveBeenCalledTimes(1);
    });

    it("does not send on Ctrl+Enter when the value is blank", () => {
      const { textarea, onSend } = setup({ value: "   " });
      fireEvent.keyDown(textarea, { key: "Enter", ctrlKey: true });
      expect(onSend).not.toHaveBeenCalled();
    });

    it("does not send on Ctrl+Enter when disabled", () => {
      const { textarea, onSend } = setup({ value: "hello", disabled: true });
      fireEvent.keyDown(textarea, { key: "Enter", ctrlKey: true });
      expect(onSend).not.toHaveBeenCalled();
    });

    it("does not send on Enter while an IME composition is in progress", () => {
      const { textarea, onSend } = setup({ value: "compose" });
      const event = new KeyboardEvent("keydown", {
        key: "Enter",
        ctrlKey: true,
        bubbles: true,
      });
      Object.defineProperty(event, "isComposing", { value: true });
      textarea.dispatchEvent(event);
      expect(onSend).not.toHaveBeenCalled();
    });

    it("does not send on non-Enter keys even with modifiers", () => {
      const { textarea, onSend } = setup({ value: "hello" });
      fireEvent.keyDown(textarea, { key: "a", ctrlKey: true });
      fireEvent.keyDown(textarea, { key: " ", ctrlKey: true });
      expect(onSend).not.toHaveBeenCalled();
    });

    it("cycles to next mode on Ctrl+M", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan", "act"],
        mode: "plan",
        onModeChange,
      });
      fireEvent.keyDown(textarea, { key: "m", ctrlKey: true });
      expect(onModeChange).toHaveBeenCalledWith("act");
    });

    it("cycles to next mode on Meta+M (Cmd on macOS)", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan", "act"],
        mode: "act",
        onModeChange,
      });
      fireEvent.keyDown(textarea, { key: "m", metaKey: true });
      expect(onModeChange).toHaveBeenCalledWith("plan");
    });

    it("wraps around to first mode on Ctrl+M at last mode", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan", "act"],
        mode: "act",
        onModeChange,
      });
      fireEvent.keyDown(textarea, { key: "m", ctrlKey: true });
      expect(onModeChange).toHaveBeenCalledWith("plan");
    });

    it("does not cycle on Ctrl+M when only one mode", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan"],
        mode: "plan",
        onModeChange,
      });
      fireEvent.keyDown(textarea, { key: "m", ctrlKey: true });
      expect(onModeChange).not.toHaveBeenCalled();
    });

    it("does not cycle on Ctrl+M when disabled", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan", "act"],
        mode: "plan",
        onModeChange,
        disabled: true,
      });
      fireEvent.keyDown(textarea, { key: "m", ctrlKey: true });
      expect(onModeChange).not.toHaveBeenCalled();
    });

    it("cycles on Ctrl+M while the agent is busy (the composer stays interactive)", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["plan", "act"],
        mode: "plan",
        onModeChange,
        isBusy: true,
      });
      fireEvent.keyDown(textarea, { key: "m", ctrlKey: true });
      expect(onModeChange).toHaveBeenCalledWith("act");
    });

    it("does not cycle on plain m without modifier", () => {
      const onModeChange = vi.fn();
      const { textarea } = setup({
        value: "hello",
        modes: ["chat", "build"],
        mode: "chat",
        onModeChange,
      });
      fireEvent.keyDown(textarea, { key: "m" });
      expect(onModeChange).not.toHaveBeenCalled();
    });
  });

  describe("send button", () => {
    it("calls onSend when clicked with non-empty value", () => {
      const { sendButton, onSend } = setup({ value: "hello" });
      fireEvent.click(sendButton);
      expect(onSend).toHaveBeenCalledTimes(1);
    });

    it("is disabled when the value is empty or whitespace", () => {
      const { sendButton, rerender } = setup({ value: "" });
      expect(sendButton).toBeDisabled();
      rerender(
        <ChatInput
          value="   "
          onChange={vi.fn()}
          onSend={vi.fn()}
          disabled={false}
          placeholder="Type a message..."
        />,
      );
      expect(screen.getByRole("button", { name: /send/i })).toBeDisabled();
    });

    it("is disabled when the input is disabled", () => {
      const { sendButton } = setup({ value: "hello", disabled: true });
      expect(sendButton).toBeDisabled();
      fireEvent.click(sendButton);
      // Clicking a disabled button is a no-op; onSend should not fire.
    });

    it("does not call onSend when clicked with blank value", () => {
      const { sendButton, onSend } = setup({ value: "  " });
      fireEvent.click(sendButton);
      expect(onSend).not.toHaveBeenCalled();
    });
  });

  describe("disabled state", () => {
    it("disables the textarea and applies disabled styling", () => {
      const { textarea } = setup({ disabled: true });
      expect(textarea).toBeDisabled();
      expect(textarea.className).toContain("disabled:bg-gray-100");
      expect(textarea.className).toContain("disabled:cursor-not-allowed");
    });
  });

  describe("frozen state", () => {
    it("renders nothing when frozen (compaction_failed/compaction_loop_detected/context_overflow)", () => {
      const { container, textarea } = setup({ frozen: true });
      expect(container.firstChild).toBeNull();
      expect(textarea).toBeNull();
    });
  });

  describe("auto-resize", () => {
    // jsdom has no layout, so both numbers the effect reads are mocked: the
    // content's height and the box the stylesheet's `max-height` leaves it.
    function mockHeights(textarea, { content, box }) {
      Object.defineProperty(textarea, "scrollHeight", {
        configurable: true,
        get: () => content,
      });
      Object.defineProperty(textarea, "clientHeight", {
        configurable: true,
        get: () => box,
      });
    }

    const resizeTo = (rerender, onChange, value) =>
      rerender(
        <ChatInput
          value={value}
          onChange={onChange}
          onSend={vi.fn()}
          disabled={false}
          placeholder="Type a message..."
        />,
      );

    it("grows to the content's height and scrolls once the stylesheet clamps it", () => {
      const { textarea, rerender, onChange } = setup();
      // 9999px of content in a box the cap holds at 240px.
      mockHeights(textarea, { content: 9999, box: 240 });
      resizeTo(rerender, onChange, "x");

      // The height is the content's own; `max-height` is what clamps it, and
      // the effect never names a cap — a phone's four lines and a desktop's
      // 240px are both decided in the stylesheet.
      expect(textarea.style.height).toBe("9999px");
      expect(textarea.style.maxHeight).toBe("");
      expect(textarea.style.overflowY).toBe("auto");
    });

    it("does not scroll while the content fits", () => {
      const { textarea, rerender, onChange } = setup();
      mockHeights(textarea, { content: 72, box: 72 });
      resizeTo(rerender, onChange, "hi");

      expect(textarea.style.height).toBe("72px");
      expect(textarea.style.overflowY).toBe("hidden");
    });

    it("re-asks whether the field overflows when the box is re-clamped", () => {
      // A breakpoint crossing changes the cap *without* changing the value, so
      // the resize effect does not re-run: without this, a draft that fitted a
      // wide window keeps the wide cap's `overflow-y: hidden` after the window
      // narrows, and the extra lines are clipped with no scrollbar. jsdom has no
      // `ResizeObserver`, so this installs one and fires it the way the browser
      // would — the element's own box changed.
      let fire;
      const original = global.ResizeObserver;
      global.ResizeObserver = class {
        constructor(callback) {
          fire = callback;
        }
        observe() {}
        disconnect() {}
      };

      try {
        const { textarea, rerender, onChange } = setup();
        mockHeights(textarea, { content: 300, box: 300 });
        resizeTo(rerender, onChange, "a\nb\nc\nd\ne");
        expect(textarea.style.overflowY).toBe("hidden");

        // The window narrows: the same content now overflows the four-line cap.
        mockHeights(textarea, { content: 300, box: 114 });
        fire();

        expect(textarea.style.overflowY).toBe("auto");
      } finally {
        global.ResizeObserver = original;
      }
    });

    it("carries both caps as classes, so the phone's four lines are the stylesheet's", () => {
      // The phone's cap is four lines: 4 x 22px at `leading-snug`, plus `py-3`
      // and the borders, in a border-box. A composer that grew to ten lines on
      // a phone was most of the screen.
      const { textarea } = setup();
      expect(textarea.className).toContain("max-lg:max-h-[7.125rem]");
      expect(textarea.className).toContain("max-h-[240px]");
    });
  });

  describe("mode selector", () => {
    it("does not render the mode selector when modes is undefined", () => {
      render(<ChatInput value="" onChange={() => {}} onSend={() => {}} />);
      expect(screen.queryByLabelText("Mode")).toBeNull();
    });

    it("does not render the mode selector when modes has only one entry", () => {
      render(
        <ChatInput
          value=""
          onChange={() => {}}
          onSend={() => {}}
          modes={["plan"]}
          mode="plan"
        />,
      );
      expect(screen.queryByLabelText("Mode")).toBeNull();
    });

    it("renders the mode selector when modes has multiple entries", () => {
      render(
        <ChatInput
          value=""
          onChange={() => {}}
          onSend={() => {}}
          modes={["plan", "act"]}
          mode="plan"
          onModeChange={() => {}}
        />,
      );
      expect(screen.getByLabelText("Mode")).toBeInTheDocument();
      // The phone's toggle sits in the same 30px row as Send and Stop.
      expect(screen.getByRole("button", { name: "plan" }).className).toContain(
        "max-lg:py-1",
      );
    });

    it("calls onModeChange when the user picks a different mode", () => {
      const onModeChange = vi.fn();
      render(
        <ChatInput
          value=""
          onChange={() => {}}
          onSend={() => {}}
          modes={["plan", "act"]}
          mode="plan"
          onModeChange={onModeChange}
        />,
      );
      fireEvent.change(screen.getByLabelText("Mode"), {
        target: { value: "act" },
      });
      expect(onModeChange).toHaveBeenCalledWith("act");
    });

    it("disables the mode selector when the input is disabled", () => {
      render(
        <ChatInput
          value=""
          onChange={() => {}}
          onSend={() => {}}
          modes={["chat", "build"]}
          mode="chat"
          onModeChange={() => {}}
          disabled={true}
        />,
      );
      expect(screen.getByLabelText("Mode")).toBeDisabled();
    });
  });

  describe("action button (Send / Stop / Stopping...)", () => {
    it("renders a Send button when the agent is idle", () => {
      const { sendButton, stopButton } = setup({ value: "hello" });
      expect(sendButton).toBeInTheDocument();
      expect(stopButton).toBeNull();
      // 30px on a phone, not 44: the controls row is the composer's second line
      // there, and the conversation needs the height more than the button needs
      // the padding. A deliberate exception to the 44px phone targets elsewhere
      // in this file.
      expect(sendButton.className).toContain("max-lg:py-0.5");
    });

    it("keeps the composer interactive while busy: Send alongside Stop, textarea enabled", () => {
      const { sendButton, stopButton, textarea } = setup({
        value: "hello",
        isBusy: true,
      });
      // Send stays available so the human can queue a message for the
      // next turn boundary, and the textarea stays typeable.
      expect(sendButton).toBeInTheDocument();
      expect(sendButton).not.toBeDisabled();
      expect(stopButton).toBeInTheDocument();
      expect(stopButton).toHaveTextContent(/stop/i);
      expect(stopButton).not.toBeDisabled();
      expect(textarea).not.toBeDisabled();
    });

    it("calls onStop when the Stop button is clicked", () => {
      const { stopButton, onStop } = setup({ value: "hello", isBusy: true });
      fireEvent.click(stopButton);
      expect(onStop).toHaveBeenCalledTimes(1);
    });

    it("renders a disabled 'Stopping...' button alongside Send when isBusy && stopping", () => {
      const { sendButton, stopButton } = setup({
        value: "hello",
        isBusy: true,
        stopping: true,
      });
      // Send is unaffected by the in-flight stop: a message typed
      // during the stop is queued like any other busy-state send.
      expect(sendButton).toBeInTheDocument();
      expect(stopButton).toBeInTheDocument();
      expect(stopButton).toHaveTextContent(/stopping/i);
      expect(stopButton).toBeDisabled();
    });

    it("does not call onStop when the Stopping... button is clicked (it's disabled)", () => {
      const { stopButton, onStop } = setup({
        value: "hello",
        isBusy: true,
        stopping: true,
      });
      fireEvent.click(stopButton);
      expect(onStop).not.toHaveBeenCalled();
    });

    it("sends while busy through every path, but not when not connected", () => {
      const { textarea, sendButton, onSend, rerender } = setup({
        value: "hello",
        isBusy: true,
      });

      // Form submit, the Send button and Ctrl+Enter all reach onSend:
      // the message is queued for the next turn boundary.
      fireEvent.submit(document.querySelector("form"));
      expect(onSend).toHaveBeenCalledTimes(1);
      fireEvent.click(sendButton);
      expect(onSend).toHaveBeenCalledTimes(2);
      fireEvent.keyDown(textarea, { key: "Enter", ctrlKey: true });
      expect(onSend).toHaveBeenCalledTimes(3);

      // "Not connected" wins over "busy": nothing is queued.
      rerender(
        <ChatInput
          value="hello"
          onChange={vi.fn()}
          onSend={onSend}
          isBusy={true}
          disabled={true}
          placeholder="Type a message..."
        />,
      );
      fireEvent.click(screen.getByRole("button", { name: /send/i }));
      fireEvent.keyDown(screen.getByLabelText("Message"), {
        key: "Enter",
        ctrlKey: true,
      });
      expect(onSend).toHaveBeenCalledTimes(3);
    });
  });

  describe("history navigation", () => {
    // Helper: build a history prop with three most-recent-first entries,
    // each tagged with a different mode so we can verify mode restoration.
    const sampleHistory = [
      { content: "third sent", mode: "plan" },
      { content: "second sent", mode: "act" },
      { content: "first sent", mode: "plan" },
    ];

    function setupWithHistory(props = {}) {
      const onChange = vi.fn();
      const onModeChange = vi.fn();
      const utils = render(
        <ChatInput
          value={props.value ?? ""}
          onChange={props.onChange ?? onChange}
          onSend={vi.fn()}
          onStop={vi.fn()}
          isBusy={props.isBusy ?? false}
          stopping={false}
          disabled={props.disabled ?? false}
          placeholder="Type a message..."
          history={props.history ?? sampleHistory}
          modes={["plan", "act"]}
          mode={props.mode ?? "plan"}
          onModeChange={props.onModeChange ?? onModeChange}
        />,
      );
      const textarea = screen.getByLabelText("Message");
      return {
        ...utils,
        textarea,
        onChange: props.onChange ?? onChange,
        onModeChange: props.onModeChange ?? onModeChange,
      };
    }

    it("Ctrl+Up loads the most recent entry, then walks to older entries, and never touches the mode", () => {
      const { textarea, onChange, onModeChange } = setupWithHistory();

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("third sent");

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("second sent");

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("first sent");

      // Walking the history changes the text and nothing else. The entries were
      // sent under "plan", "act" and "plan", so a restore would be visible — and
      // it is not: the mode is the user's choice (the selector, or Ctrl+M), and
      // recalling an old prompt is not a request to change it.
      expect(onModeChange).not.toHaveBeenCalled();

      // Pressing Up again at the oldest entry is a no-op — onChange
      // should not have been called a fourth time.
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenCalledTimes(3);
    });

    it("Ctrl+Down restores the saved draft, then walks forward through history", () => {
      const { textarea, onChange } = setupWithHistory({
        value: "draft typing",
      });

      // Up -> Up: cursor at second-oldest
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("second sent");

      // Down: cursor at most recent
      fireEvent.keyDown(textarea, { key: "ArrowDown", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("third sent");

      // Down again: back to draft
      fireEvent.keyDown(textarea, { key: "ArrowDown", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("draft typing");

      // Down once more at the draft is a no-op (cursor === -1).
      fireEvent.keyDown(textarea, { key: "ArrowDown", ctrlKey: true });
      // Total onChange calls: 2 ups + 2 downs = 4.
      expect(onChange).toHaveBeenCalledTimes(4);
    });

    it("Cmd+Up / Cmd+Down work on macOS (Meta modifier)", () => {
      const { textarea, onChange } = setupWithHistory();

      fireEvent.keyDown(textarea, { key: "ArrowUp", metaKey: true });
      expect(onChange).toHaveBeenLastCalledWith("third sent");

      fireEvent.keyDown(textarea, { key: "ArrowDown", metaKey: true });
      // cursor was 0, so Down returns to draft (empty string).
      expect(onChange).toHaveBeenLastCalledWith("");
    });

    it("plain Up/Down without a modifier does NOT navigate history", () => {
      const { textarea, onChange } = setupWithHistory();

      fireEvent.keyDown(textarea, { key: "ArrowUp" });
      fireEvent.keyDown(textarea, { key: "ArrowDown" });
      expect(onChange).not.toHaveBeenCalled();
    });

    it("manually editing the loaded entry resets the cursor to draft mode", () => {
      const { textarea, onChange } = setupWithHistory({ value: "" });

      // Up -> loads "third sent"
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("third sent");

      // User diverges by typing something different.
      fireEvent.change(textarea, { target: { value: "my new edit" } });
      expect(onChange).toHaveBeenLastCalledWith("my new edit");

      // Down should now restore "my new edit" (the new draft), not
      // "third sent" again.
      fireEvent.keyDown(textarea, { key: "ArrowDown", ctrlKey: true });
      // value was already "my new edit" before Down, so we expect
      // onChange to be called with that exact string.
      expect(onChange).toHaveBeenLastCalledWith("my new edit");
    });

    it("swapping in a new history array resets the cursor", () => {
      const firstHistory = [
        { content: "old A", mode: "plan" },
        { content: "old B", mode: "plan" },
      ];
      const secondHistory = [{ content: "new A", mode: "plan" }];

      const { textarea, onChange, rerender } = setupWithHistory({
        history: firstHistory,
      });

      // Navigate into first history.
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("old A");

      // Parent swaps to a new history (e.g. agent switch).
      rerender(
        <ChatInput
          value=""
          onChange={onChange}
          onSend={vi.fn()}
          onStop={vi.fn()}
          history={secondHistory}
          placeholder="Type a message..."
        />,
      );

      // Up should now load from the new array, not the old one.
      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("new A");
    });

    it("is a no-op when history is empty", () => {
      const { textarea, onChange } = setupWithHistory({ history: [] });

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      fireEvent.keyDown(textarea, { key: "ArrowDown", ctrlKey: true });
      expect(onChange).not.toHaveBeenCalled();
    });

    it("is a no-op while an IME composition is in progress", () => {
      const { textarea, onChange } = setupWithHistory();

      const event = new KeyboardEvent("keydown", {
        key: "ArrowUp",
        ctrlKey: true,
        bubbles: true,
        cancelable: true,
      });
      Object.defineProperty(event, "isComposing", { value: true });
      textarea.dispatchEvent(event);
      expect(onChange).not.toHaveBeenCalled();
    });

    it("navigates history while isBusy is true (the composer stays interactive)", () => {
      const { textarea, onChange } = setupWithHistory({ isBusy: true });

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).toHaveBeenLastCalledWith("third sent");
    });

    it("is a no-op when disabled", () => {
      const { textarea, onChange } = setupWithHistory({ disabled: true });

      fireEvent.keyDown(textarea, { key: "ArrowUp", ctrlKey: true });
      expect(onChange).not.toHaveBeenCalled();
    });
  });

  describe("discoverability hints", () => {
    function getHint() {
      return screen.queryByText(/walk previous prompts/i);
    }

    it("advertises the keybinding via title on the textarea", () => {
      setup();
      const textarea = screen.getByLabelText("Message");
      expect(textarea.getAttribute("title")).toMatch(/Ctrl\/Cmd\+Up\/Down/);
      expect(textarea.getAttribute("title")).toMatch(/Ctrl\/Cmd\+M/);
    });

    it("exposes the keybinding to assistive tech via aria-keyshortcuts", () => {
      setup();
      const textarea = screen.getByLabelText("Message");
      const shortcuts = textarea.getAttribute("aria-keyshortcuts") || "";
      // Should advertise both Up and Down, plus Enter to send, plus M to cycle.
      expect(shortcuts).toMatch(/ArrowUp/);
      expect(shortcuts).toMatch(/ArrowDown/);
      expect(shortcuts).toMatch(/Enter/);
      expect(shortcuts.toLowerCase()).toMatch(/\bm\b/);
    });

    it("always renders a visible hint when the input is interactive", () => {
      setup();
      const hint = getHint();
      expect(hint).toBeInTheDocument();
      expect(hint?.textContent).toMatch(/walk previous prompts/i);
      expect(hint?.textContent).toMatch(/Ctrl\/Cmd\+M to cycle modes/i);
    });

    it("renders the hint even with no history", () => {
      render(<ChatInput value="" onChange={() => {}} onSend={() => {}} />);
      expect(getHint()).toBeInTheDocument();
    });

    it("renders the hint even when disabled", () => {
      render(
        <ChatInput value="" onChange={() => {}} onSend={() => {}} disabled />,
      );
      expect(getHint()).toBeInTheDocument();
    });

    it("renders the hint even while the agent is busy", () => {
      render(
        <ChatInput value="" onChange={() => {}} onSend={() => {}} isBusy />,
      );
      expect(getHint()).toBeInTheDocument();
    });
  });

  describe("slash command autocomplete", () => {
    const commands = [
      { name: "compact", description: "Compact the conversation." },
    ];

    it("shows a click-selectable suggestion menu for a slash partial", () => {
      const { onChange, onSend, textarea } = setup({ value: "/", commands });

      expect(
        screen.getByRole("listbox", { name: "Slash command suggestions" }),
      ).toBeInTheDocument();
      const suggestion = screen.getByRole("option", { name: /\/compact/ });
      // Selection is click-only, so no option is ever the selected one.
      expect(suggestion).toHaveAttribute("aria-selected", "false");

      // Selecting fills the input, returns focus to the textarea, and
      // never sends.
      fireEvent.click(suggestion);
      expect(onChange).toHaveBeenCalledWith("/compact");
      expect(textarea).toHaveFocus();
      expect(onSend).not.toHaveBeenCalled();
    });

    it("hides the menu for non-command text and once a command is complete", () => {
      const { rerender, onChange } = setup({ value: "hello", commands });
      expect(screen.queryByRole("listbox")).toBeNull();

      rerender(
        <ChatInput
          value="/compact"
          onChange={onChange}
          onSend={vi.fn()}
          commands={commands}
        />,
      );
      expect(screen.queryByRole("listbox")).toBeNull();
    });

    it("hides the menu when the input is disabled", () => {
      setup({ value: "/", commands, disabled: true });
      expect(screen.queryByRole("listbox")).toBeNull();
    });

    it("shows the menu while the agent is busy (the menu never sends)", () => {
      // A slash draft is a command whether or not the agent is busy — the
      // server decides whether it can run — so the hint is not conditional on
      // the agent's status.
      setup({ value: "/", commands, isBusy: true });
      expect(
        screen.getByRole("listbox", { name: "Slash command suggestions" }),
      ).toBeInTheDocument();
    });

    it("shows no menu when no commands are registered", () => {
      setup({ value: "/" });
      expect(screen.queryByRole("listbox")).toBeNull();
    });
  });
});

describe("ChatInput focus across a re-render", () => {
  it("keeps the same field, and its focus, when the composer's pill state flips", () => {
    // The keyboard's resize scrolls the conversation, which flips the composer's
    // `isAtBottom`/`hasNewContent` and re-renders it. A re-render must not replace
    // the textarea: on a phone, removing the focused node takes the caret — and
    // the IME — with it. jsdom cannot raise a keyboard, but it can tell a
    // re-render from a re-mount, which is the half of this the app controls.
    const props = {
      inputValue: "",
      onChange: () => {},
      onSend: () => {},
      onStop: () => {},
      isBusy: false,
      stopping: false,
      disabled: false,
      frozen: false,
      placeholder: "Type a message...",
      history: undefined,
      commands: undefined,
      jumpToBottom: () => {},
    };
    const { rerender } = render(
      <ChatComposer {...props} hasNewContent={false} isAtBottom />,
    );

    const field = screen.getByLabelText("Message");
    field.focus();
    expect(field).toHaveFocus();

    rerender(<ChatComposer {...props} hasNewContent isAtBottom={false} />);

    expect(screen.getByLabelText("Message")).toBe(field);
    expect(field).toHaveFocus();
  });
});
