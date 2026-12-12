defmodule Nest.Agents.AgentCloneAtIndexTest do
  @moduledoc """
  `Nest.Agents.clone_agent/3`: a clone is the parent's sequence **truncated at
  the message the human forked from**.

  The invariant this file exists for is that the fork point, not the parent's
  current compaction pointer, decides what the clone inherits. So the test clones
  from `A` at `K`, makes `A` compact past `K`, clones at `K` again, and requires
  the two clones to be the same agent: same boundary, same marker count, same
  live rows, same fork index, and the same full sequence.

  The other half is that a manual fork owns **no rows of its own**. The synthetic
  `agents-spawn` result/ack trio `MessageList.build_clone_fork/4` appends belongs
  to the *tool* clone, which has a trailing tool call to answer; a human forking a
  conversation has nothing to answer, and the message they forked from is the
  clone's last message.

  These tests drive the real path — a started parent, the real spawn call, the
  real pre-spawn writes — rather than shaping attrs by hand, because the thing
  being pinned is what the running parent's state says at the moment of the fork.
  """

  use Nest.DataCase, async: true

  import Nest.PersistenceTestHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Nest.Agents
  alias Nest.Agents.Agent
  alias Nest.Agents.AgentTestHelpers
  alias Nest.Agents.PersistedAgent
  alias Nest.Agents.Supervisor
  alias Nest.Messages.Assistant
  alias Nest.Messages.Part
  alias Nest.Messages.System, as: MsgSystem
  alias Nest.Messages.User
  alias Nest.Persistence
  alias Nest.Repo

  # The message the fork is taken at. It is live before the parent compacts past
  # it and behind the boundary afterwards, which is what makes one number cover
  # both of `ManualFork`'s branches.
  @fork_at 9

  # A model the configured providers resolve, so the parent starts running
  # rather than in `:model_missing`.
  @model %{name: "qwen3.5-plus", provider: "model-studio"}

  describe "clone_agent/3" do
    test "the clone is the parent truncated at the fork point, with no rows of its own" do
      {space_id, parent} = start_parent()

      assert {:ok, clone} = Agents.clone_agent(space_id, parent, @fork_at)
      AgentTestHelpers.ensure_cleanup(clone)

      # The shared prefix ends at the message forked from, and the clone owns
      # nothing: no system row, no synthetic origin story, no acknowledgement.
      assert full_indices(space_id, clone) == Enum.to_list(0..@fork_at)
      assert Persistence.load_messages(space_id, clone) == []

      # ...so its own fork boundary is one past that message, and the counters
      # agree with it: the next row it appends is the first it will own.
      {:ok, row} = Persistence.fetch_agent(space_id, clone)
      assert row.fork_message_index == @fork_at + 1
      assert row.next_message_index == @fork_at + 1
      assert row.last_compaction_index == 7
      assert row.depth == 1
      assert row.parent_id == parent_row_id(space_id, parent)
    end

    test "cloning at the same index is the same agent before and after the parent compacts" do
      {space_id, parent} = start_parent()

      assert {:ok, before} = Agents.clone_agent(space_id, parent, @fork_at)
      AgentTestHelpers.ensure_cleanup(before)

      # The parent compacts past the fork point. `record_compaction/7` is the
      # real commit — the marker row and the boundary column together — and the
      # restart is what makes the running parent's state the row's.
      assert {:ok, _} = Persistence.record_compaction(space_id, parent, 13, 12)
      assert {:ok, _} = Supervisor.restart_agent(space_id, parent)
      allow_agent(space_id, parent)
      assert {:ok, 13} = Persistence.last_compaction_index(space_id, parent)

      assert {:ok, after_compaction} = Agents.clone_agent(space_id, parent, @fork_at)
      AgentTestHelpers.ensure_cleanup(after_compaction)

      # The fork point's own marker decides, not the parent's current pointer:
      # 13 is above the fork, so the clone's boundary is still 7 with one marker.
      {:ok, before_row} = Persistence.fetch_agent(space_id, before)
      {:ok, after_row} = Persistence.fetch_agent(space_id, after_compaction)

      assert after_row.last_compaction_index == 7
      assert after_row.last_compaction_index == before_row.last_compaction_index
      assert after_row.fork_message_index == before_row.fork_message_index
      assert after_row.next_message_index == before_row.next_message_index

      # ...and the live rows are identical, which is the claim in full: the
      # sequence, the boundary and the counters all agree. The clone's own name
      # and row id are the only things that may differ.
      assert sequence_attrs(space_id, after_compaction) == sequence_attrs(space_id, before)
      assert full_indices(space_id, after_compaction) == full_indices(space_id, before)
    end

    test "an index the parent's sequence does not reach is refused, and nothing is created" do
      {space_id, parent} = start_parent()
      next = next_message_index(space_id, parent)

      for index <- [-1, next, next + 10] do
        assert {:error, :index_not_found} = Agents.clone_agent(space_id, parent, index)
      end

      # A refusal is not a partial clone: the only agent in the space is the
      # parent.
      assert [%{name: ^parent}] = Agents.list_agents_info_for_space(space_id)
    end

    test "the parent does not wait for a clone the human asked for" do
      {space_id, parent} = start_parent()
      {:ok, pid} = Supervisor.get_agent(space_id, parent)

      assert {:ok, clone} = Agents.clone_agent(space_id, parent, @fork_at)
      AgentTestHelpers.ensure_cleanup(clone)

      # `track_child/2` registers a child only when it has a query to answer, and
      # a manual clone asks nothing of it — so the parent owes it no reply and its
      # answer is not something the parent's turn boundary would wait for.
      assert Agent.get_pending_children(pid) == %{}
    end
  end

  # ---- fixtures ----

  # A parent whose rows are 0..6, a compaction marker at 7, and a live window of
  # 8..11. `@fork_at` is 9, so it starts out live and ends up behind the boundary
  # once the test compacts past it.
  defp start_parent do
    space_id = test_space_id()
    AgentTestHelpers.put_space_id(space_id)
    name = "fork-parent-#{System.unique_integer([:positive])}"

    {:ok, %PersistedAgent{id: _id}} =
      name |> agent_attrs() |> Map.put(:model, @model) |> Persistence.insert_agent()

    for message <- conversation() do
      {:ok, _} = Persistence.insert_message(space_id, name, message)
    end

    {:ok, _} = Persistence.record_compaction(space_id, name, 7, 7)

    {:ok, attrs} = Persistence.build_attrs_for_start(space_id, name)
    {:ok, _pid} = Supervisor.start_under_test(attrs)
    # The parent writes the clone's rows from its own process
    # (`handle_spawn_request/3`), so it needs the test pid's connection.
    allow_agent(space_id, name)

    {space_id, name}
  end

  # The DB sandbox is per process, and a restart is a new process: the agent that
  # writes the clone's rows has to be allowed on this test's connection again.
  defp allow_agent(space_id, name) do
    {:ok, pid} = Supervisor.get_agent(space_id, name)
    Sandbox.allow(Repo, self(), pid)
    pid
  end

  defp conversation do
    [
      {:system, %MsgSystem{index: 0, parts: [%Part.Text{text: "sys"}], api_logs: []}},
      user(1),
      assistant(2),
      user(3),
      assistant(4),
      user(5),
      assistant(6),
      user(8),
      assistant(9),
      user(10),
      assistant(11)
    ]
  end

  defp user(index) do
    {:user, %User{index: index, parts: [%Part.Text{text: "message #{index}"}]}}
  end

  defp assistant(index) do
    {:assistant,
     %Assistant{index: index, parts: [%Part.Text{text: "reply #{index}"}], api_logs: []}}
  end

  # ---- readers ----

  # The attrs a restart would rebuild from — the boundary, the counters, the live
  # rows and the archived facts — which is the clone's identity as the runtime
  # sees it.
  defp load_attrs(space_id, name) do
    {:ok, attrs} = Persistence.build_attrs_for_start(space_id, name)
    attrs
  end

  # The attrs minus the two keys that are a clone's own identity: what is left
  # is the sequence it starts from.
  defp sequence_attrs(space_id, name) do
    space_id |> load_attrs(name) |> Map.drop([:name, :agent_row_id])
  end

  defp full_indices(space_id, name) do
    space_id
    |> Persistence.load_full_messages(name)
    |> Enum.map(fn {_role, %{index: index}} -> index end)
  end

  defp next_message_index(space_id, name) do
    space_id |> full_indices(name) |> Enum.max() |> Kernel.+(1)
  end

  defp parent_row_id(space_id, name) do
    {:ok, %PersistedAgent{id: id}} = Persistence.fetch_agent(space_id, name)
    id
  end
end
