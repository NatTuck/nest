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
  alias Nest.Test.TmpCleanup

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
      # `foo.md/` is the case where resolution changes the verdict: the raw
      # argument's `Path.extname/1` is `""` (the trailing slash), while the
      # workspace-joined path's is `".md"`. The tool itself normalizes the
      # trailing slash away before opening, so the gate must allow it.
      assert FileScope.check(call("file-read", "foo.md/"), ctx(@team_lead)) == :ok

      # With no workspace there is nothing to resolve against, so the raw
      # argument is checked: its extname is `""` and it is refused.
      assert FileScope.check(call("file-read", "foo.md/"), ctx(@team_lead, workspace: nil)) ==
               {:error, {:team_lead_md_only, "foo.md/"}}

      # A relative non-markdown path is still refused after resolution.
      assert FileScope.check(call("file-read", "lib/foo.ex"), ctx(@team_lead)) ==
               {:error, {:team_lead_md_only, "lib/foo.ex"}}
    end

    test "a symlink named *.md pointing at a non-markdown file is refused" do
      # `Nest.FSPath.canonical/1` resolves symlinks before the extension check,
      # so the gate sees the file the sandbox will actually open. The workspace
      # is a real directory under the test's `_build/tmp` (not /tmp, whose bind
      # would shadow it).
      ws =
        Path.join([
          File.cwd!(),
          "_build",
          "tmp",
          "file-scope-#{System.unique_integer([:positive])}"
        ])

      File.mkdir_p!(ws)
      on_exit(fn -> TmpCleanup.rm_tmp!(ws, "file-scope-") end)

      File.write!(Path.join(ws, "lib.ex"), "defmodule X do end")
      File.ln_s!(Path.join(ws, "lib.ex"), Path.join(ws, "notes.md"))

      assert FileScope.check(call("file-read", "notes.md"), ctx(@team_lead, workspace: ws)) ==
               {:error, {:team_lead_md_only, "notes.md"}}

      # A symlink to a real markdown file is still allowed.
      File.write!(Path.join(ws, "plan.md"), "# plan")
      File.ln_s!(Path.join(ws, "plan.md"), Path.join(ws, "alias.md"))

      assert FileScope.check(call("file-read", "alias.md"), ctx(@team_lead, workspace: ws)) ==
               :ok
    end

    test "a directory named *.md passes this gate and is refused by the tool" do
      # The gate is an extension check only — it does not stat the target, so a
      # directory named `dir.md` passes here. The file tool itself refuses it
      # (`EISDIR`), which is where that error belongs.
      ws =
        Path.join([
          File.cwd!(),
          "_build",
          "tmp",
          "file-scope-dir-#{System.unique_integer([:positive])}"
        ])

      File.mkdir_p!(Path.join(ws, "dir.md"))
      on_exit(fn -> TmpCleanup.rm_tmp!(ws, "file-scope-dir-") end)

      assert FileScope.check(call("file-read", "dir.md"), ctx(@team_lead, workspace: ws)) == :ok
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
