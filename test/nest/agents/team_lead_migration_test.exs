defmodule Nest.Agents.TeamLeadMigrationTest do
  @moduledoc """
  Tests for the `restrict_team_lead_to_markdown` data migration (issue #256):
  the existing `team-lead` vocation row is rewritten to the delegation-forced
  capability set and prompt, `down` restores the previous values, and the
  migration agrees with `priv/repo/seeds.exs` so fresh and migrated databases
  match.
  """
  use Nest.DataCase, async: true

  alias Nest.Tools.Groups
  alias Nest.Vocations

  @migration_file "priv/repo/migrations/20261029000000_restrict_team_lead_to_markdown.exs"

  @compile {:no_warn_undefined, Nest.Repo.Migrations.RestrictTeamLeadToMarkdown}

  setup_all do
    unless Code.ensure_loaded?(Nest.Repo.Migrations.RestrictTeamLeadToMarkdown) do
      Code.require_file(@migration_file)
    end

    :ok
  end

  defp migration, do: Nest.Repo.Migrations.RestrictTeamLeadToMarkdown

  defp upsert_team_lead do
    {:ok, vocation} =
      Vocations.upsert_vocation(%{
        name: "Team Lead",
        description: "Coordinates programmer and code-reviewer minions.",
        system_prompt: migration().old_prompt(),
        tools: migration().old_tools()
      })

    vocation
  end

  describe "up" do
    test "rewrites the team-lead row to the new tools and prompt, idempotently" do
      vocation = upsert_team_lead()

      migration().rewrite_team_lead()
      first = Vocations.get_vocation!(vocation.id)
      migration().rewrite_team_lead()
      second = Vocations.get_vocation!(vocation.id)

      assert first.tools == migration().new_tools()
      assert first.system_prompt == migration().new_prompt()
      assert first.tools == second.tools
      assert first.system_prompt == second.system_prompt
    end

    test "removes the shell group and keeps file/context/agents/pane" do
      upsert_team_lead()

      migration().rewrite_team_lead()

      tools = Vocations.get_by_slug("team-lead").tools

      refute "shell" in tools
      assert Enum.sort(tools) == ["agents", "context", "file", "pane"]

      expanded = Groups.expand(tools)

      refute Enum.any?(expanded, &String.starts_with?(&1, "shell-"))
      assert "file-read" in expanded
      assert "agents-spawn" in expanded
    end

    test "leaves other vocations untouched" do
      upsert_team_lead()

      {:ok, programmer} =
        Vocations.create_vocation(%{
          name: "Programmer",
          description: "Programmer",
          system_prompt: "Write code.",
          tools: ["file", "shell", "context", "agents"]
        })

      migration().rewrite_team_lead()

      assert Vocations.get_vocation!(programmer.id).tools ==
               ["file", "shell", "context", "agents"]

      assert Vocations.get_vocation!(programmer.id).system_prompt == "Write code."
    end
  end

  describe "down" do
    test "restores the previous tools and prompt" do
      vocation = upsert_team_lead()

      migration().rewrite_team_lead()
      migration().restore_team_lead()

      restored = Vocations.get_vocation!(vocation.id)

      assert restored.tools == migration().old_tools()
      assert restored.system_prompt == migration().old_prompt()
      assert "shell" in restored.tools
    end
  end

  describe "seeds agreement" do
    # `priv/repo/seeds.exs` is a script, not a module, so the two literals it
    # must keep in sync with the migration — the team-lead group list and the
    # prompt heredoc — are read from the file and compared to the migration's.
    # A fresh database is seeded by that script; a migrated one is rewritten by
    # the migration; the two must agree.

    test "the seeded team-lead groups match the migration's tools" do
      seeds = File.read!("priv/repo/seeds.exs")

      assert seeds =~ ~s(team_lead_groups = ["file", "context", "agents", "pane"])
      assert seeds =~ "tools: team_lead_groups"
      assert migration().new_tools() == ["file", "context", "agents", "pane"]
    end

    test "the seeded team-lead prompt is byte-identical to the migration's new prompt" do
      assert extract_team_lead_prompt(File.read!("priv/repo/seeds.exs")) ==
               migration().new_prompt()
    end

    test "the new prompt says the lead must delegate and must not micro-manage" do
      prompt = migration().new_prompt()

      assert prompt =~ "You must delegate"
      assert prompt =~ "Do not micro-manage"
      assert prompt =~ "you may only read and\nwrite `*.md` files"

      refute prompt =~ "do them yourself"
      refute prompt =~ "Make small code changes yourself"
      refute prompt =~ "Avoid unnecessary delegation"
    end
  end

  # Pull the team lead `system_prompt: """` heredoc out of the seed script and
  # strip the four-space heredoc indentation, mirroring how Elixir evaluates it.
  defp extract_team_lead_prompt(seeds) do
    [_before, after_lead] = String.split(seeds, "You are the team lead", parts: 2)
    [body, _rest] = String.split("You are the team lead" <> after_lead, ~s(\n    """,), parts: 2)

    body
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "    " <> rest -> rest
      line -> line
    end)
    |> Kernel.<>("\n")
  end
end
