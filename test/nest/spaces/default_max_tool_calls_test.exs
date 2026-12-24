defmodule Nest.Spaces.DefaultMaxToolCallsTest do
  @moduledoc """
  `spaces.default_max_tool_calls` (#252): the per-space tool-call cap a new
  agent inherits unless it sets its own `max_tool_calls` override.

  Nullable on purpose: `nil` means "this space names no default", and resolution
  falls through to the configured `max-tool-iterations`. It is not part of the
  sandbox environment, so it has its own writer like
  `Nest.Spaces.ContextWarnings`.
  """

  use Nest.DataCase, async: true

  alias Nest.Agents.AgentTestHelpers
  alias Nest.Spaces
  alias Nest.Spaces.DefaultMaxToolCalls

  defp fresh(space), do: Spaces.get_space(space.id)

  defp create_space(attrs \\ %{}) do
    params =
      Map.merge(
        %{
          name: "tool-calls-#{System.unique_integer([:positive])}",
          workspace_path: AgentTestHelpers.default_test_workspace()
        },
        attrs
      )

    {:ok, space} = Spaces.create_space(nil, params)
    space
  end

  describe "the column's default" do
    test "a new space names no default, and the start path's read agrees" do
      space = create_space()

      assert space.default_max_tool_calls == nil
      assert Spaces.environment(space.id).default_max_tool_calls == nil
    end

    test "a space created with a default keeps it" do
      space = create_space(%{default_max_tool_calls: 12})

      assert space.default_max_tool_calls == 12
      assert Spaces.environment(space.id).default_max_tool_calls == 12
    end

    test "a blank value is no default, not a constraint error" do
      # The New Space form sends nil when the field is blank; a client that sends
      # an empty string instead must not get a cast/DB error out of it.
      assert create_space(%{default_max_tool_calls: ""}).default_max_tool_calls == nil
    end

    test "a non-positive value is refused by the changeset" do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Spaces.create_space(nil, %{
                 name: "bad-default-#{System.unique_integer([:positive])}",
                 workspace_path: AgentTestHelpers.default_test_workspace(),
                 default_max_tool_calls: 0
               })

      assert changeset.errors[:default_max_tool_calls] != nil
    end
  end

  describe "DefaultMaxToolCalls.set/2" do
    test "sets, replaces and clears the default, and the read follows" do
      space = create_space()

      assert {:ok, %{default_max_tool_calls: 9}} = DefaultMaxToolCalls.set(space, 9)
      assert Spaces.environment(space.id).default_max_tool_calls == 9

      assert {:ok, %{default_max_tool_calls: 3}} = DefaultMaxToolCalls.set(fresh(space), 3)
      assert Spaces.environment(space.id).default_max_tool_calls == 3

      assert {:ok, %{default_max_tool_calls: nil}} = DefaultMaxToolCalls.set(fresh(space), nil)
      assert Spaces.environment(space.id).default_max_tool_calls == nil
    end

    test "setting a value the row already holds is not an error" do
      space = create_space(%{default_max_tool_calls: 7})

      assert {:ok, %{default_max_tool_calls: 7}} = DefaultMaxToolCalls.set(space, 7)
      assert Spaces.get_space(space.id).default_max_tool_calls == 7
    end

    test "refuses a non-positive value" do
      space = create_space()

      assert_raise FunctionClauseError, fn -> DefaultMaxToolCalls.set(space, 0) end
    end
  end
end
