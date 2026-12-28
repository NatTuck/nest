/**
 * CollapsedHistory Component Tests
 *
 * Covers:
 * - Renders nothing when history is empty / null / undefined
 * - Renders EVERY compaction marker inline, in order (not just
 *   the last one — that filter was removed when the renderer
 *   was rewritten to show the full sequence)
 * - Renders a bubble per non-marker message with the correct
 *   role label and avatar letter
 * - System messages render via SystemMessageContent (20-line
 *   truncation + "Expand N more lines" toggle), NOT as the
 *   untruncated raw text the previous version showed
 * - User messages read from `parts` (the wire format), not
 *   from a flat `content` field, and strip the `[mode: X]\n`
 *   prefix
 * - A user message's backgrounded command output renders as command
 *   output, not as markdown (issue #139)
 * - Assistant messages extract thinking from `parts` and
 *   render a ThinkingBlock; tool_use parts render via
 *   ToolCalls; apiLogs render via ApiLogsBlock
 * - Tool messages render via ToolResults with full content
 * - A tool message's `media` part renders its image exactly once
 *   (issue #115), not once from `MessageContent` and again from the
 *   explicit `ToolMedia` beside it
 * - Tolerates missing timestamps / unknown roles
 * - Interleaved messages + markers render in original order
 */

import { describe, it, expect, afterEach, vi } from "vitest";
import { render, screen, fireEvent, cleanup } from "@testing-library/react";
import { CollapsedHistory } from "./CollapsedHistory";

afterEach(() => cleanup());

function buildHistory(items) {
  return items.map((m, i) => ({
    index: i,
    timestamp: "2024-01-01T00:00:00Z",
    apiLogs: [],
    ...m,
  }));
}

describe("CollapsedHistory", () => {
  describe("empty states", () => {
    it("renders an explicit placeholder when no page has loaded yet", () => {
      // The parent only renders CollapsedHistory after expanding the
      // card, so an empty history means a page is in flight. A blank
      // would read as "no archived messages", which is a lie.
      render(<CollapsedHistory history={null} />);
      expect(screen.getByTestId("collapsed-history")).toHaveTextContent(
        "Loading archived messages…",
      );
    });

    it("renders the placeholder for undefined and empty arrays", () => {
      const { rerender } = render(<CollapsedHistory />);
      expect(screen.getByTestId("collapsed-history")).toHaveTextContent(
        "Loading archived messages…",
      );
      rerender(<CollapsedHistory history={[]} />);
      expect(screen.getByTestId("collapsed-history")).toHaveTextContent(
        "Loading archived messages…",
      );
    });

    it("renders an error indicator with a retry when the page fetch failed", () => {
      const onRetry = vi.fn();
      render(
        <CollapsedHistory
          history={[]}
          error="invalid_role"
          onRetry={onRetry}
        />,
      );

      const error = screen.getByTestId("collapsed-history-error");
      expect(error).toHaveTextContent("invalid_role");
      expect(
        screen.queryByText("Loading archived messages…"),
      ).not.toBeInTheDocument();

      fireEvent.click(screen.getByTestId("collapsed-history-retry"));
      expect(onRetry).toHaveBeenCalledTimes(1);
    });
  });

  describe("paging older", () => {
    it("offers Load older when the oldest loaded row is not index 0", () => {
      const history = buildHistory([
        { role: "user", parts: [{ kind: "text", text: "a" }] },
        { role: "assistant", parts: [{ kind: "text", text: "b" }] },
      ]).map((m, i) => ({ ...m, index: i + 5 }));
      const onLoadOlder = vi.fn();

      render(<CollapsedHistory history={history} onLoadOlder={onLoadOlder} />);

      fireEvent.click(screen.getByTestId("collapsed-history-load-older"));
      expect(onLoadOlder).toHaveBeenCalledTimes(1);
    });

    it("hides Load older once index 0 is loaded", () => {
      const history = buildHistory([
        { role: "user", parts: [{ kind: "text", text: "a" }] },
      ]);

      render(<CollapsedHistory history={history} onLoadOlder={vi.fn()} />);

      expect(
        screen.queryByTestId("collapsed-history-load-older"),
      ).not.toBeInTheDocument();
    });
  });

  describe("rendering messages", () => {
    it("renders a bubble for each non-marker message", () => {
      const history = buildHistory([
        { role: "user", parts: [{ kind: "text", text: "Hello" }] },
        { role: "assistant", parts: [{ kind: "text", text: "Hi" }] },
        { role: "user", parts: [{ kind: "text", text: "How are you?" }] },
      ]);
      render(<CollapsedHistory history={history} />);
      expect(screen.getAllByTestId("history-message")).toHaveLength(3);
    });

    it("uses the correct role label per message", () => {
      const history = buildHistory([
        { role: "user", origin: "human", parts: [{ kind: "text", text: "u" }] },
        { role: "assistant", parts: [{ kind: "text", text: "a" }] },
        { role: "system", parts: [{ kind: "text", text: "s" }] },
        {
          role: "tool",
          parts: [{ kind: "tool_result", toolCallId: "1", content: "t" }],
        },
      ]);
      render(<CollapsedHistory history={history} />);

      expect(screen.getByText("You")).toBeInTheDocument();
      expect(screen.getByText("Assistant")).toBeInTheDocument();
      expect(screen.getByText("System")).toBeInTheDocument();
      expect(screen.getByText("Tool Result")).toBeInTheDocument();
    });

    it("sets data-role on each bubble", () => {
      const history = buildHistory([
        { role: "user", parts: [{ kind: "text", text: "u" }] },
        {
          role: "tool",
          parts: [{ kind: "tool_result", toolCallId: "1", content: "t" }],
        },
      ]);
      render(<CollapsedHistory history={history} />);

      const bubbles = screen.getAllByTestId("history-message");
      expect(bubbles[0].getAttribute("data-role")).toBe("user");
      expect(bubbles[1].getAttribute("data-role")).toBe("tool");
    });

    it("renders every compaction marker inline, in order, when interleaved with messages", () => {
      // Three compactions, three messages between them. Every
      // marker renders inline in the order it appears in the
      // history array.
      const history = [
        { index: 0, role: "user", parts: [{ kind: "text", text: "Hello" }] },
        {
          index: 1,
          role: "compaction",
          archivedCount: 1,
          tokensCompacted: 1000,
          tokensCompactedTo: 500,
        },
        {
          index: 2,
          role: "user",
          parts: [{ kind: "text", text: "After first compaction" }],
        },
        {
          index: 3,
          role: "compaction",
          archivedCount: 2,
          tokensCompacted: 2000,
          tokensCompactedTo: 800,
        },
        {
          index: 4,
          role: "user",
          parts: [{ kind: "text", text: "After second compaction" }],
        },
        {
          index: 5,
          role: "compaction",
          archivedCount: 1,
          tokensCompacted: 500,
          tokensCompactedTo: 250,
        },
      ];
      render(<CollapsedHistory history={history} />);

      // Three bubbles (one per non-marker message)
      const bubbles = screen.getAllByTestId("history-message");
      expect(bubbles).toHaveLength(3);
      expect(bubbles[0].textContent).toContain("Hello");
      expect(bubbles[1].textContent).toContain("After first compaction");
      expect(bubbles[2].textContent).toContain("After second compaction");

      // Three marker boxes (every marker, not just the last)
      const markerBoxes = screen.getAllByTestId("history-compaction-marker");
      expect(markerBoxes).toHaveLength(3);
      expect(markerBoxes[0].getAttribute("data-marker-index")).toBe("1");
      expect(markerBoxes[1].getAttribute("data-marker-index")).toBe("3");
      expect(markerBoxes[2].getAttribute("data-marker-index")).toBe("5");
    });
  });

  describe("user message content", () => {
    it("reads user content from parts (the wire format), not from a flat content field", () => {
      // The wire format has no flat `content` field; the user
      // text lives in `parts: [{kind: "text", text: "..."}]`.
      // The history bubble reads from parts, not content, so
      // the message renders with its text.
      const history = buildHistory([
        {
          role: "user",
          parts: [{ kind: "text", text: "Hello there" }],
          mode: "plan",
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("Hello there");
    });

    it("strips the header from an archived user message, matching its mode", () => {
      // Every user-role row states its sender and the recipient's mode in a
      // header (`Nest.Messages.Header`). Archived (post-compaction) rows carry
      // the same wire form, so the history view strips it on render — and only
      // when the clause agrees with the row's own `mode`.
      const history = buildHistory([
        {
          role: "user",
          parts: [
            { kind: "text", text: "[From user | mode: act]\nHello there" },
          ],
          mode: "act",
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("Hello there");
      expect(bubble.textContent).not.toContain("[From user");
    });

    it("strips the [mode: X]\\n prefix from archived user messages", () => {
      // Server-side ChatPipeline.build_user_messages/3
      // intentionally prefixes every persisted user message
      // with `[mode: <name>]\n`. Archived (post-compaction)
      // user messages carry the same wire form, so the
      // history view strips the prefix on render.
      const history = buildHistory([
        {
          role: "user",
          parts: [{ kind: "text", text: "[mode: act]\nHello there" }],
          mode: "act",
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("Hello there");
      expect(bubble.textContent).not.toContain("[mode: act]");
    });
    it("renders a backgrounded command's output as command output", () => {
      // Issue #139: the archived row carries the same parts as the live one, so
      // the history pane must render the command's output verbatim rather than
      // as markdown.
      const history = buildHistory([
        {
          role: "user",
          mode: "act",
          parts: [
            {
              kind: "text",
              text: "[From nest runtime | mode: act]\nYour backgrounded command (shell-cmd) finished. Its result:\n\n",
            },
            { kind: "text", text: "# a shell comment\n\n**not bold**" },
          ],
          commandOutputParts: [1],
        },
      ]);
      render(<CollapsedHistory history={history} />);

      const bubble = screen.getByTestId("history-message");
      expect(bubble.querySelector("pre").textContent).toBe(
        "# a shell comment\n\n**not bold**",
      );
      expect(bubble.querySelector("h1")).toBeNull();
      expect(bubble.querySelector("strong")).toBeNull();
      expect(bubble.textContent).not.toContain("[From nest runtime");
    });
  });

  describe("system message rendering", () => {
    it("renders system message text via SystemMessageContent", () => {
      // SystemMessageContent truncates at 20 lines + adds an
      // "Expand N more lines" toggle. Short system messages
      // render as plain markdown.
      const history = buildHistory([
        {
          role: "system",
          parts: [{ kind: "text", text: "You are a helpful assistant." }],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("You are a helpful assistant.");
    });

    it("truncates long system messages and renders the Expand button", () => {
      // Build a 25-line system message; SystemMessageContent
      // shows the first 20 lines and a "Expand 5 more lines"
      // button.
      const longText = Array.from(
        { length: 25 },
        (_, i) => `line ${i + 1}`,
      ).join("\n");
      const history = buildHistory([
        { role: "system", parts: [{ kind: "text", text: longText }] },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      // First 20 lines visible
      expect(bubble.textContent).toContain("line 1");
      expect(bubble.textContent).toContain("line 20");
      // Last 5 lines hidden
      expect(bubble.textContent).not.toContain("line 25");
      // Expand button is present with the right count
      expect(bubble.textContent).toContain("Expand 5 more lines");
    });
  });

  describe("assistant message rendering", () => {
    it("extracts thinking from parts and renders ThinkingBlock", () => {
      // The wire format puts thinking in `parts`; the
      // history bubble extracts it and renders a ThinkingBlock.
      const history = buildHistory([
        {
          role: "assistant",
          parts: [
            { kind: "thinking", thinking: "Let me think about this." },
            { kind: "text", text: "Here is the answer." },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("Let me think about this.");
      expect(bubble.textContent).toContain("Here is the answer.");
    });

    it("renders an assistant's leading <think> block as reasoning", () => {
      // The one shape the display still reads: a build with no `Part.Thinking`
      // wrote the reasoning as a leading matched block.
      const history = buildHistory([
        {
          role: "assistant",
          parts: [{ kind: "text", text: "<think>reasoning here</think>after" }],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      // The block's content is in the ThinkingBlock...
      expect(bubble.textContent).toContain("reasoning here");
      // ...and the body is what followed it, with no markers left behind.
      expect(bubble.textContent).toContain("after");
      expect(bubble.textContent).not.toContain("<think>");
      expect(bubble.textContent).not.toContain("</think>");
    });

    it("renders a mid-text <think> as prose and invents no ThinkingBlock", () => {
      // A marker is framing only when the row has a home for the fact it
      // carries. This row has none, so the tag is something the model wrote.
      const history = buildHistory([
        {
          role: "assistant",
          parts: [
            {
              kind: "text",
              text: "Use `<think>` to mark reasoning, as in this sentence.",
            },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain(
        "Use <think> to mark reasoning, as in this sentence.",
      );
      expect(bubble.textContent).not.toContain("Thinking");
    });

    it("renders a stray </think> as prose", () => {
      // A closing tag with no opener is text; the old splitter deleted it and
      // moved the rest of the body into the thinking channel.
      const history = buildHistory([
        {
          role: "assistant",
          parts: [
            { kind: "text", text: "the model wrote </think> here, as prose" },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain(
        "the model wrote </think> here, as prose",
      );
    });

    it("renders tool_use parts via ToolCalls", () => {
      const history = buildHistory([
        {
          role: "assistant",
          parts: [
            { kind: "text", text: "Running a tool" },
            {
              kind: "tool_use",
              id: "call_1",
              name: "shell-cmd",
              arguments: { command: "ls" },
            },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      // ToolCalls renders the tool name + a JSON preview of
      // the arguments
      expect(screen.getByText(/Using tool: shell-cmd/)).toBeInTheDocument();
      expect(screen.getByText(/"command"/)).toBeInTheDocument();
    });
  });

  describe("tool message rendering", () => {
    it("renders tool_result parts via ToolResults (full content, not just a count)", () => {
      // The previous version only showed a "1 tool result"
      // count; the new version renders the full content via
      // ToolResults.
      const history = buildHistory([
        {
          role: "tool",
          parts: [
            {
              kind: "tool_result",
              toolCallId: "call_1",
              name: "shell-cmd",
              content: "file1.txt\nfile2.txt",
              isError: false,
            },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);
      const bubble = screen.getByTestId("history-message");
      expect(bubble.textContent).toContain("Success: shell-cmd");
      expect(bubble.textContent).toContain("file1.txt");
      expect(bubble.textContent).toContain("file2.txt");
    });

    it("renders a tool message's attached image once, not twice", () => {
      // Issue #115: `textPartsFor` passes the `media` part through, so
      // `MessageContent` rendered it while the explicit `ToolMedia` beside it
      // rendered it again — the pane showed the attachment twice.
      const history = buildHistory([
        {
          role: "tool",
          parts: [
            {
              kind: "tool_result",
              toolCallId: "call_1",
              name: "file-read",
              content: "Read 68 B image/png from shot.png; attached below.",
              isError: false,
            },
            {
              kind: "media",
              toolCallId: "call_1",
              modality: "image",
              mediaType: "image/png",
              bytes: 68,
              data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==",
              path: "shot.png",
            },
          ],
        },
      ]);
      render(<CollapsedHistory history={history} />);

      expect(screen.getAllByTestId("tool-media-image")).toHaveLength(1);
    });
  });

  describe("api logs", () => {
    it("renders apiLogs via ApiLogsBlock when present", () => {
      const apiLogs = [
        {
          id: "0.000",
          timestamp: "2024-01-01T00:00:00Z",
          type: "request",
          payload: { model: "gpt-4" },
        },
      ];
      const history = buildHistory([
        { role: "assistant", parts: [{ kind: "text", text: "Hi" }], apiLogs },
      ]);
      render(<CollapsedHistory history={history} />);
      expect(screen.getByText("API Logs (1)")).toBeInTheDocument();
    });

    it("does not report a missing response log for a runtime-synthesized row", () => {
      // A synthetic assistant row (a notice ack, a bridge) has no API response
      // by construction, so the archived view must not show the missing-log
      // indicator for it either.
      const history = buildHistory([
        {
          role: "assistant",
          parts: [{ kind: "text", text: "Okay, continuing from here." }],
          metadata: { synthetic: true },
        },
      ]);
      render(<CollapsedHistory history={history} />);
      expect(screen.queryByText(/API response log missing/i)).toBeNull();
    });
  });

  describe("edge cases", () => {
    it("tolerates unknown roles by using a fallback label", () => {
      const history = buildHistory([{ role: "alien", parts: [] }]);
      render(<CollapsedHistory history={history} />);
      // The bubble still renders; the role label falls back to
      // the role string itself.
      expect(screen.getByText("alien")).toBeInTheDocument();
    });

    it("tolerates missing timestamps", () => {
      const history = [
        { index: 0, role: "user", parts: [{ kind: "text", text: "no ts" }] },
      ];
      render(<CollapsedHistory history={history} />);
      // No crash; the message still renders
      expect(screen.getByText("no ts")).toBeInTheDocument();
    });
  });

  describe("compaction marker box", () => {
    it("renders a marker box for every role:compaction entry in order", () => {
      const history = [
        {
          index: 0,
          role: "compaction",
          archivedCount: 5,
          tokensCompacted: 18_432,
          tokensCompactedTo: 4_096,
        },
        {
          index: 1,
          role: "compaction",
          archivedCount: 3,
          tokensCompacted: 12_345,
          tokensCompactedTo: 6_789,
        },
      ];
      render(<CollapsedHistory history={history} />);
      // Both markers render (not just the last).
      const boxes = screen.getAllByTestId("history-compaction-marker");
      expect(boxes).toHaveLength(2);
      expect(boxes[0].getAttribute("data-marker-index")).toBe("0");
      expect(boxes[1].getAttribute("data-marker-index")).toBe("1");
    });

    it("renders the marker box's token-stats line when set", () => {
      const history = [
        {
          index: 0,
          role: "compaction",
          archivedCount: 4,
          tokensCompacted: 18_432,
          tokensCompactedTo: 4_096,
        },
      ];
      render(<CollapsedHistory history={history} />);
      const stats = screen.getByTestId("history-compaction-stats");
      expect(stats.textContent).toContain("18,432");
      expect(stats.textContent).toContain("4,096");
    });

    it("renders the saved delta when tokensCompacted > tokensCompactedTo", () => {
      const history = [
        {
          index: 0,
          role: "compaction",
          archivedCount: 3,
          tokensCompacted: 12_345,
          tokensCompactedTo: 6_789,
        },
      ];
      render(<CollapsedHistory history={history} />);
      const box = screen.getByTestId("history-compaction-marker");
      // saved = 12_345 - 6_789 = 5_556
      expect(box.textContent).toContain("5,556");
    });
  });
});
