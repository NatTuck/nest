defmodule Nest.Agents.CommandsTest do
  @moduledoc """
  `Nest.Agents.Commands`: the split of a command's text, and the dispatch that
  makes an unknown name a refusal rather than a message.

  The `compact` dispatch is exercised end to end by
  `NestWeb.AgentChannelChatTest`; here `Nest.Agents` is stubbed, so this stays a
  unit test of the two decisions that belong to this module — the name/argument
  split, and which name reaches which call.
  """
  use ExUnit.Case, async: true

  import Mimic

  alias Nest.Agents
  alias Nest.Agents.Commands

  setup :verify_on_exit!

  test "splits a command into its name and its trimmed arguments" do
    assert Commands.parse("/compact") == {:ok, "compact", ""}

    # Internal whitespace is the operator's: the focus is prose, and collapsing
    # it would rewrite what they asked for.
    assert Commands.parse("  /compact  keep   the  goals  ") ==
             {:ok, "compact", "keep   the  goals"}

    # A focus may span lines; only its ends are trimmed.
    assert Commands.parse("/compact keep\nthe\nlines") == {:ok, "compact", "keep\nthe\nlines"}
  end

  test "refuses text with no command name, and text that is not a command" do
    # `/` with nothing after it, and `/` followed by whitespace: there is no
    # name to dispatch.
    assert Commands.parse("/") == {:error, :empty}
    assert Commands.parse("/   ") == {:error, :empty}

    # The composer routes on the prefix, so reaching here with other text is a
    # client bug — refused rather than sent as chat.
    assert Commands.parse("hello /compact") == {:error, :not_a_command}
    assert Commands.parse("") == {:error, :not_a_command}
  end

  test "a command is text that starts with the marker, known name or not" do
    # The composer routes on this predicate, so it must not depend on the name:
    # `/` and `/nonsense` are commands (and are refused by the control plane),
    # while plain text is not.
    assert Commands.command?("/compact")
    assert Commands.command?("  /nonsense with args")
    assert Commands.command?("/")
    refute Commands.command?("hello")
    refute Commands.command?("")
  end

  test "dispatches a known name to the agent, and refuses an unknown one" do
    test_pid = self()

    stub(Agents, :compact, fn space_id, name, focus ->
      send(test_pid, {:compact, space_id, name, focus})
      :ok
    end)

    # No arguments is the same request as an omitted focus.
    assert :ok = Commands.run("compact", "", {7, "worker"})
    assert_received {:compact, 7, "worker", nil}

    # Arguments are the operator's guidance, passed through untouched.
    assert :ok = Commands.run("compact", "keep the API decisions", {7, "worker"})
    assert_received {:compact, 7, "worker", "keep the API decisions"}

    # An unknown name never reaches the agent, and the name travels back so the
    # banner can quote it.
    assert Commands.run("nope", "", {7, "worker"}) == {:error, {:unknown_command, "nope"}}
    refute_received {:compact, _, _, _}
  end
end
