defmodule Nest.Agents.Agent.FileScopeTest do
  @moduledoc """
  Tests for the team lead's `*.md` file scope (issue #256): the pre-call gate in
  `Nest.Agents.Agent.BatchSizer.FileScope` and its call site in
  `Nest.Agents.Agent.BatchSizer.execute_one/2`.

  The team lead vocation must delegate, so all four file tools are restricted to
  Markdown files for that vocation alone. Other vocations are untouched.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Nest.Agents.Agent.BatchSizer
  alias Nest.Agents.Agent.BatchSizer.FileScope
  alias Nest.LLM.Tool
  alias Nest.Messages.ToolCall
  alias Nest.Messages.ToolResult
  alias Nest.Sandbox.Mounts

  @team_lead %{slug: "team-lead"}
  @programmer %{slug: "programmer"}
  @file_tools ~w(file-read file-write file-edit file-inspect)

  defp ctx(vocation, opts \\ []) do
    %{
      tools: Keyword.get(opts, :tools, []),
      caps: %{"fs" => %{"read" => ["/"], "write" => ["/tmp"]}, "net" => false},
      context_limit: 100_000,
      messages: [],
      mounts: Mounts.new(Keyword.get(opts, :workspace, "/ws"), nil),
      agent_pid: nil,
      agent_name: "test",
      space_id: nil,
      vocation: vocation
    }
  end

  defp call(name, path) do
    %ToolCall{id: "c1", name: name, arguments: %{"path" => path}}
  end

  describe "check/2" do
    test "allows *.md for all four file tools for the team lead" do
      for name <- @file_tools do
        assert FileScope.check(call(name, "notes.md"), ctx(@team_lead)) == :ok
        assert FileScope.check(call(name, "docs/plan.md"), ctx(@team_lead)) == :ok
      end
    end

    test "refuses non-.md paths for all four file tools for the team lead" do
      for name <- @file_tools, path <- ["lib/foo.ex", "Makefile", "notes.md/../foo.ex", ".md"] do
        assert FileScope.check(call(name, path), ctx(@team_lead)) ==
                 {:error, {:team_lead_md_only, path}}
      end
    end

    test "matches the extension case-insensitively" do
      assert FileScope.check(call("file-read", "NOTES.MD"), ctx(@team_lead)) == :ok
      assert FileScope.check(call("file-write", "README.Md"), ctx(@team_lead)) == :ok
    end

    test "resolves a relative path against the mounts workspace before checking" do
      # The workspace root itself is `.md`-free, and the resolved path keeps the
      # same extension either way; what this pins is that resolution never
      # turns an allowed name into a refused one or vice versa.
      assert FileScope.check(call("file-read", "notes.md"), ctx(@team_lead)) == :ok

      assert FileScope.check(call("file-read", "lib/foo.ex"), ctx(@team_lead)) ==
               {:error, {:team_lead_md_only, "lib/foo.ex"}}

      # No workspace configured: falls back to the raw argument.
      assert FileScope.check(call("file-read", "notes.md"), ctx(@team_lead, workspace: nil)) ==
               :ok
    end

    test "leaves other vocations and other tools untouched" do
      for name <- @file_tools do
        assert FileScope.check(call(name, "lib/foo.ex"), ctx(@programmer)) == :ok
      end

      # A team lead with some other tool (e.g. shell-cmd) is not this gate's
      # business; it is refused elsewhere or not at all.
      assert FileScope.check(call("shell-cmd", "lib/foo.ex"), ctx(@team_lead)) == :ok
    end

    test "passes a malformed call with no binary path through to argument validation" do
      tc = %ToolCall{id: "c1", name: "file-read", arguments: %{}}

      assert FileScope.check(tc, ctx(@team_lead)) == :ok
      assert FileScope.check(%ToolCall{id: "c1", name: "file-read"}, ctx(@team_lead)) == :ok
    end

    test "error_message tells the model to delegate" do
      message = FileScope.error_message({:error, {:team_lead_md_only, "lib/foo.ex"}})

      assert message =~ "*.md"
      assert message =~ "delegate"
      assert message =~ "programmer minion"
      assert FileScope.error_message(:ok) == :ok
    end
  end

  describe "BatchSizer integration" do
    defp passthrough_tool(name) do
      %Tool{
        name: name,
        description: name,
        parameters_schema: nil,
        function: fn _args, _ctx -> {:ok, "ran #{name}"} end
      }
    end

    test "refuses a team lead's file-read of code and lets its file-read of markdown run" do
      tools = [passthrough_tool("file-read")]
      c = ctx(@team_lead, tools: tools)

      log =
        capture_log(fn ->
          assert [%ToolResult{is_error: true, content: refused}] =
                   BatchSizer.run([call("file-read", "lib/foo.ex")], c)

          assert refused =~ "delegate"
          assert refused =~ "*.md"
        end)

      assert log =~ "BatchSizer produced is_error=true tool result"

      assert [%ToolResult{is_error: false, content: "ran file-read"}] =
               BatchSizer.run([call("file-read", "notes.md")], c)
    end

    test "refuses a team lead's file-write of code and leaves a programmer's alone" do
      tools = [passthrough_tool("file-write")]

      log =
        capture_log(fn ->
          assert [%ToolResult{is_error: true, content: refused}] =
                   BatchSizer.run(
                     [call("file-write", "lib/foo.ex")],
                     ctx(@team_lead, tools: tools)
                   )

          assert refused =~ "delegate"
        end)

      assert log =~ "BatchSizer produced is_error=true tool result"

      assert [%ToolResult{is_error: false, content: "ran file-write"}] =
               BatchSizer.run(
                 [call("file-write", "lib/foo.ex")],
                 ctx(@programmer, tools: tools)
               )
    end
  end
end
