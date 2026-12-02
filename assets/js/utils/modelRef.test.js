/**
 * Tests for the browser's model identity: the `"provider/name"` reference.
 *
 * Two providers may serve the same model name, so the name alone does not say
 * which endpoint — or which capability claim — a selection means.
 */

import { describe, it, expect } from "vitest";

import { findModel, modelLabel, modelNameFromRef, modelRef } from "./modelRef";

const MODELS = [
  { name: "shared", provider: "alpha" },
  { name: "shared", provider: "beta" },
  { name: "only-alpha", provider: "alpha" },
  { name: "vllm/Qwen3.5", provider: "alpha" },
  { name: "no-provider" },
  // A provider-less model whose name contains a slash: its reference is the
  // bare name, which parses as a pair, so `findModel` has to fall back.
  { name: "vllm/Qwen3.5-35B" },
];

describe("modelRef", () => {
  it("joins the provider and the name, keeping slashes in the name", () => {
    expect(modelRef({ name: "shared", provider: "beta" })).toBe("beta/shared");
    expect(modelRef({ name: "vllm/Qwen3.5", provider: "alpha" })).toBe(
      "alpha/vllm/Qwen3.5",
    );
  });

  it("is the bare name without a provider, and empty with no model", () => {
    expect(modelRef({ name: "no-provider" })).toBe("no-provider");
    expect(modelRef({ name: "vllm/Qwen3.5-35B" })).toBe("vllm/Qwen3.5-35B");
    expect(modelRef(null)).toBe("");
    expect(modelRef({})).toBe("");
  });
});

describe("findModel", () => {
  it("finds the entry a provider/name reference names", () => {
    expect(findModel(MODELS, "beta/shared")).toEqual({
      name: "shared",
      provider: "beta",
    });
    // Split on the first slash, so a model name may contain slashes.
    expect(findModel(MODELS, "alpha/vllm/Qwen3.5")).toEqual({
      name: "vllm/Qwen3.5",
      provider: "alpha",
    });
    // ...and a provider-less model with a slashed name round-trips through
    // `modelRef` even though the reference looks like a pair.
    expect(findModel(MODELS, modelRef({ name: "vllm/Qwen3.5-35B" }))).toEqual({
      name: "vllm/Qwen3.5-35B",
    });
  });

  it("does not fall back to another provider's copy of the name", () => {
    expect(findModel(MODELS, "gamma/shared")).toBeUndefined();
  });

  it("resolves a bare name only when exactly one entry has it", () => {
    expect(findModel(MODELS, "only-alpha")).toEqual({
      name: "only-alpha",
      provider: "alpha",
    });

    // Two providers serve it: picking one silently is the bug the identity
    // exists to remove, so nothing is selected and the user has to choose.
    expect(findModel(MODELS, "shared")).toBeUndefined();
  });

  it("is undefined for an empty reference or a missing list", () => {
    expect(findModel(MODELS, "")).toBeUndefined();
    expect(findModel(MODELS, undefined)).toBeUndefined();
    expect(findModel(undefined, "alpha/only-alpha")).toBeUndefined();
  });
});

describe("modelNameFromRef", () => {
  it("returns the name half of a reference, and a bare name unchanged", () => {
    expect(modelNameFromRef("beta/shared")).toBe("shared");
    expect(modelNameFromRef("alpha/vllm/Qwen3.5")).toBe("vllm/Qwen3.5");
    expect(modelNameFromRef("gpt-4")).toBe("gpt-4");
    expect(modelNameFromRef("")).toBe("");
  });
});

describe("modelLabel", () => {
  it("names the provider so two entries with one name tell themselves apart", () => {
    expect(modelLabel({ name: "shared", provider: "alpha" })).toBe(
      "shared (alpha)",
    );
    expect(modelLabel({ name: "shared", provider: "beta" })).toBe(
      "shared (beta)",
    );
  });

  it("is the bare name without a provider, and empty with no name", () => {
    expect(modelLabel({ name: "no-provider" })).toBe("no-provider");
    expect(modelLabel(null)).toBe("");
  });
});
