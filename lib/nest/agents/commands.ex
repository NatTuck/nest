defmodule Nest.Agents.Commands do
  @moduledoc """
  The control plane's slash commands: what a `/…` draft means.

  A submission whose trimmed text starts with `/` is a **command**, not chat
  text. `NestWeb.AgentChannel`'s `chat:command` handler forwards the text here,
  and this module is the authority on which commands exist, what their arguments
  mean, and what refusing one says. The browser's `SLASH_COMMANDS` list is an
  autocomplete hint only: it fills the composer and never decides what a
  submission is, so the two can disagree about the menu but never about
  behaviour.

  The reason the command set lives on the server is that a refusal is the
  control plane's to give. An unknown name, a bare `/` and an agent that is not
  idle all come back from here as `{:error, reason}`, which the channel spells
  for the client — none of them can degrade into a chat message that the model
  would then try to obey.

  Nothing here blocks: `run/3` is a plain call into `Nest.Agents`, which owns the
  `GenServer.call` to the agent.
  """

  alias Nest.Agents

  @doc """
  Whether `text` is a command at all: the one predicate the composer's routing
  rule and `parse/1` share.

  A draft that starts with `/` is a command even when the name is unknown or
  missing — that is what makes an unknown command the control plane's refusal
  rather than a chat message. So this is the marker's presence, not a lookup:
  `"/"` and `"/nonsense"` are commands, `"hello"` is not.
  """
  @spec command?(String.t()) :: boolean()
  def command?(text) when is_binary(text), do: match?({:ok, _}, strip_marker(text))

  @doc """
  Parse a command's text into its name and arguments.

  The name is the token after the `/` up to the first whitespace; the arguments
  are the trimmed remainder with internal whitespace (including newlines)
  preserved. `""` is a valid argument list — `/compact` takes an optional focus.

  `{:error, :not_a_command}` is text that does not start with `/`. The client
  routes on that prefix, so reaching here with other text is a client bug: it is
  refused rather than sent as chat, because sending it would be the same
  interception this module exists to remove.
  """
  @spec parse(String.t()) :: {:ok, String.t(), String.t()} | {:error, :empty | :not_a_command}
  def parse(text) when is_binary(text) do
    case strip_marker(text) do
      {:ok, rest} -> parse_token(rest)
      :error -> {:error, :not_a_command}
    end
  end

  @doc """
  Run a parsed command against one agent.

  One clause per command, so the set is visible in one place and a new command
  is a clause rather than a registry entry plus a dispatch table. An unknown
  name is `{:error, {:unknown_command, name}}`: the name travels with the
  refusal because the banner quotes it back.
  """
  @spec run(String.t(), String.t(), {integer(), String.t()}) :: :ok | {:error, term()}
  def run("compact", args, {space_id, agent_name}) do
    Agents.compact(space_id, agent_name, focus(args))
  end

  def run(name, _args, _agent), do: {:error, {:unknown_command, name}}

  # `/compact`'s arguments are optional operator guidance for the summary; no
  # arguments is the same request as an omitted focus.
  defp focus(""), do: nil
  defp focus(args), do: args

  # The one place the marker is recognised: a `/` at the start of the trimmed
  # text. `command?/1` and `parse/1` both read it from here, so the routing rule
  # and the parser cannot disagree about what a command is.
  defp strip_marker(text) do
    case String.trim_leading(text) do
      "/" <> rest -> {:ok, rest}
      _not_a_command -> :error
    end
  end

  defp parse_token(rest) do
    case String.split(rest, ~r/\s/, parts: 2) do
      # `/` alone, and `/ <args>` (a slash followed by whitespace): there is no
      # command name to dispatch, so the refusal names that rather than
      # reporting the name as unknown.
      ["" | _] -> {:error, :empty}
      [name] -> {:ok, name, ""}
      [name, args] -> {:ok, name, String.trim(args)}
    end
  end
end
