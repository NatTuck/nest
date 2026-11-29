/**
 * Slash-command hints for the composer.
 *
 * This module is a **hint**, not the command set: `Nest.Agents.Commands` on the
 * server decides what a `/…` submission means and gives every refusal (an
 * unknown name, an agent that is not idle). The list here only drives the
 * autocomplete menu, which fills the input and never sends, so a drift between
 * the two can offer a command the server rejects — a visible error — and can
 * never change what a submission does.
 *
 * Adding a command is therefore a server-side clause plus an entry here for the
 * menu; this module must not grow a parser of its own.
 */

export const SLASH_COMMANDS = [
  {
    name: "compact",
    description: "Compact the conversation to free up context.",
  },
];

/**
 * The commands to suggest for the current composer text.
 *
 * Returns the registered commands whose name starts with the current
 * partial token, but only while the text is `/<partial>` (no whitespace,
 * so a spaced-out command suggests nothing). Returns `[]` for plain text
 * or a partial that already matches a command exactly (so the menu closes
 * once a command is complete).
 */
export function commandSuggestions(text, commands = SLASH_COMMANDS) {
  const trimmed = (text ?? "").trim();
  if (!trimmed.startsWith("/")) return [];

  const partial = trimmed.slice(1);

  return commands.filter(
    (command) => command.name !== partial && command.name.startsWith(partial),
  );
}
