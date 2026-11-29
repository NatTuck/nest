/**
 * Tests for `js/utils/slashCommands.js`.
 *
 * The list is an autocomplete hint — the command set and every refusal belong
 * to `Nest.Agents.Commands` on the server — so what is tested here is only the
 * menu: which entries it offers for a partial token.
 */

import { describe, expect, it } from "vitest";
import { SLASH_COMMANDS, commandSuggestions } from "./slashCommands.js";

describe("commandSuggestions", () => {
  it("suggests matching commands for a bare or partial slash token", () => {
    expect(commandSuggestions("/")).toEqual(SLASH_COMMANDS);
    expect(commandSuggestions("/c")).toEqual(SLASH_COMMANDS);
    expect(commandSuggestions("/com")).toEqual(SLASH_COMMANDS);
  });

  it("returns no suggestions once a command is complete or spaced out", () => {
    expect(commandSuggestions("/compact")).toEqual([]);
    expect(commandSuggestions("/compact ")).toEqual([]);
    expect(commandSuggestions("/compact focus on tests")).toEqual([]);
  });

  it("returns no suggestions for plain text or an unknown partial", () => {
    expect(commandSuggestions("hello")).toEqual([]);
    expect(commandSuggestions("/unknown")).toEqual([]);
    expect(commandSuggestions(null)).toEqual([]);
    expect(commandSuggestions(undefined)).toEqual([]);
  });

  it("accepts a custom command registry", () => {
    const commands = [
      { name: "clear", description: "Clear the conversation." },
    ];
    expect(commandSuggestions("/cl", commands)).toEqual(commands);
    expect(commandSuggestions("/nope", commands)).toEqual([]);
  });
});
