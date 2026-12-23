import { describe, it, expect } from "vitest";

import {
  FALLBACK_THINKING_LEVELS,
  parseMaxToolCalls,
  thinkingDefaultFor,
  thinkingOptionsFor,
  validateMaxToolCalls,
} from "./agentForm";

const MODELS = [
  {
    name: "gpt-4o",
    provider: "openai",
    thinking_levels: ["off", "low", "high"],
    default_thinking_effort: "low",
  },
  { name: "claude-3", provider: "anthropic" },
];

describe("thinkingOptionsFor", () => {
  it("uses the model's reported levels when present", () => {
    expect(thinkingOptionsFor(MODELS, "openai/gpt-4o")).toEqual([
      "off",
      "low",
      "high",
    ]);
  });

  it("falls back to the short list when the model reports none or is unknown", () => {
    expect(thinkingOptionsFor(MODELS, "anthropic/claude-3")).toEqual(
      FALLBACK_THINKING_LEVELS,
    );
    expect(thinkingOptionsFor(MODELS, "missing/model")).toEqual(
      FALLBACK_THINKING_LEVELS,
    );
  });
});

describe("thinkingDefaultFor", () => {
  it("uses the model's default, then the global default, then null", () => {
    expect(thinkingDefaultFor(MODELS, "openai/gpt-4o", "medium")).toBe("low");
    expect(thinkingDefaultFor(MODELS, "anthropic/claude-3", "medium")).toBe(
      "medium",
    );
    expect(thinkingDefaultFor(MODELS, "anthropic/claude-3", null)).toBeNull();
  });
});

describe("validateMaxToolCalls", () => {
  it("accepts blank and positive whole numbers, rejects everything else", () => {
    expect(validateMaxToolCalls("")).toBeNull();
    expect(validateMaxToolCalls("   ")).toBeNull();
    expect(validateMaxToolCalls("1")).toBeNull();
    expect(validateMaxToolCalls("37")).toBeNull();

    expect(validateMaxToolCalls("0")).toMatch(/at least 1/);
    expect(validateMaxToolCalls("-3")).toMatch(/at least 1/);
    expect(validateMaxToolCalls("1.5")).toMatch(/whole number/);
    expect(validateMaxToolCalls("abc")).toMatch(/whole number/);
  });
});

describe("parseMaxToolCalls", () => {
  it("returns null for blank and the number otherwise", () => {
    expect(parseMaxToolCalls("")).toBeNull();
    expect(parseMaxToolCalls("  ")).toBeNull();
    expect(parseMaxToolCalls("12")).toBe(12);
  });
});
