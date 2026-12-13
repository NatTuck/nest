defmodule Nest.Agents.Agent.TurnStructureTest do
  @moduledoc """
  Structural "no reintroduction" guards for the in-process turn architecture.

  Both properties here are visible only in the source tree: the live sequence
  has one writer, and the `ChatTurn` modules the refactor deleted stay deleted.
  Behavioural coverage of the turn itself lives in
  `Nest.Agents.Agent.TurnAcceptanceTest`.
  """

  use ExUnit.Case, async: true

  @agent_sources Path.wildcard("lib/nest/agents/agent.ex") ++
                   Path.wildcard("lib/nest/agents/agent/**/*.ex")

  describe "single sequence writer" do
    test "only MessageAppender, Init, and the executor's compaction archive write the live sequence" do
      allowed =
        MapSet.new([
          "lib/nest/agents/agent/message_appender.ex",
          "lib/nest/agents/agent/init.ex",
          "lib/nest/agents/agent/turn/executor.ex"
        ])

      offenders =
        for path <- @agent_sources,
            sequence_writer?(File.read!(path)),
            path not in allowed,
            do: path

      assert offenders == [],
             "unexpected live-sequence writer(s): #{inspect(offenders)}; " <>
               "route the write through MessageAppender instead"

      # ...and the guard is not vacuous: every writer it names is one it flags,
      # so a pattern that stopped matching real writes fails here instead of
      # passing because it flags nothing at all.
      assert Enum.all?(allowed, &sequence_writer?(File.read!(&1)))
    end
  end

  describe "the sequence-writer guard itself" do
    # A source-scan guard that never exercises its failing branch is a guard that
    # cannot fail (the defect #208 was). These cases are the predicate's two
    # answers, on sources written to say which side of the line they are on.
    #
    # The near-miss matters as much as the write: `chat_state` carrying a field
    # that is *not* the sequence (`read_files`, `context_projection`) is not a
    # write of the sequence, and a pattern that flagged it would force a
    # non-writer to be added to `allowed` — which is how a guard rots.
    test "flags a sequence write, and only a write" do
      cases = [
        {"an update of the live messages",
         """
         defp clear(state), do: %{state | chat_state: %{state.chat_state | messages: []}}
         """, true},
        {"an update of the counter, across lines",
         """
         %{
           state
           | chat_state: %{
               state.chat_state
               | messages: messages,
                 next_message_index: index + 1
             }
         }
         """, true},
        {"a struct update naming the module",
         """
         defp bump(state), do: %Agent{state | chat_state: %{state.chat_state | next_message_index: 1}}
         """, true},
        {"a put_in on the sequence path",
         """
         defp stamp(state, rows), do: put_in(state.chat_state.messages, rows)
         """, true},
        {"an update_in on the sequence path",
         """
         defp stamp(state, fun), do: update_in(state, [:chat_state, :next_message_index], fun)
         """, true},
        {"a read that pattern-matches the counter",
         """
         def fork(%Agent{chat_state: %{next_message_index: next}} = state, index) do
           if index < next, do: {:ok, state.chat_state.messages}
         end
         """, false},
        {"a read through the struct",
         """
         def fork(state, index), do: index < state.chat_state.next_message_index
         """, false},
        {"an update of a chat_state field that is not the sequence",
         """
         defp reset(state), do: %{state | chat_state: %{state.chat_state | read_files: %{}}}
         """, false}
      ]

      for {label, source, expected} <- cases do
        assert sequence_writer?(source) == expected, label
      end
    end
  end

  describe "the ChatTurn process is gone" do
    test "the deleted ChatTurn modules do not exist" do
      for path <- [
            "lib/nest/agents/agent/chat_turn.ex",
            "lib/nest/agents/agent/chat_turn/state.ex",
            "lib/nest/agents/agent/chat_turn/iteration.ex",
            "lib/nest/agents/agent/chat_turn/lifecycle.ex",
            "lib/nest/agents/agent/chat_turn/response_handler.ex",
            "lib/nest/agents/agent/chat_turn/notice_injector.ex",
            "lib/nest/agents/agent/chat_turn/http_worker.ex",
            "lib/nest/agents/agent/chat_turn_spawner.ex",
            "lib/nest/agents/agent/chat_turn_supervisor.ex"
          ] do
        refute File.exists?(path), "#{path} was removed in the in-process turn refactor"
      end
    end
  end

  # A *write* of the live sequence, and only a write.
  #
  # The pattern is a map construction or update of `chat_state` whose new value
  # sets `messages` or `next_message_index` — `%{state | chat_state: %{state.chat_state
  # | messages: …}}`, `%Agent{… | chat_state: …}` — or a `put_in`/`update_in` on
  # that path. A field of `chat_state` that is not the sequence (`read_files`,
  # `context_projection`) is not a write of it and is not matched.
  #
  # A *read* must look however it likes. The pattern used to be
  # `chat_state: %{… messages:`, which is also the shape of a match in a function
  # head, so `Nest.Agents.Agent.ManualFork.fork/2` had to be reshaped to dodge a
  # guard it could not violate.
  #
  # A call into `MessageAppender` is the sanctioned route (`callbacks.ex` and
  # `turn/executor.ex` both take it) and is deliberately not matched: the caller
  # is not mutating `chat_state`, it is handing the append to the module that owns
  # it, and flagging that would make the guard demand an exemption for delegation.
  @sequence_write ~r/%[A-Za-z0-9_.]*\{[^}]*\|[^}]*chat_state:\s*%\{[^}]*(?:\bmessages:|\bnext_message_index:)/
  @sequence_put ~r/(?:put_in|update_in)\([^\n]*chat_state[^\n]*(?:\bmessages\b|\bnext_message_index\b)/

  # The guard's predicate. It takes a source *string* rather than a path, which is
  # what lets its failing branch be exercised with a snippet instead of a fixture
  # file the repository would have to contain.
  @spec sequence_writer?(String.t()) :: boolean()
  defp sequence_writer?(source) when is_binary(source) do
    Regex.match?(@sequence_write, source) or Regex.match?(@sequence_put, source)
  end
end
