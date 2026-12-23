defmodule Nest.Repo.Migrations.AddMaxToolCalls do
  use Ecto.Migration

  # The per-agent tool-call cap and the per-space default it falls back to
  # (#252). Both are nullable: `NULL` on an agent means "inherit the space's
  # default", and `NULL` on a space means "fall back to the configured
  # `max-tool-iterations` (and then the hardcoded 99)". So no existing row's
  # effective cap changes by this migration — a null override on every row
  # resolves exactly as it did before the columns existed.
  #
  # The CHECKs are the canonical guard that a stated value is a positive
  # integer; the changesets surface the same rule as a changeset error.
  def up do
    alter table(:spaces) do
      add :default_max_tool_calls, :integer
    end

    create constraint(:spaces, :default_max_tool_calls_positive,
             check: "default_max_tool_calls IS NULL OR default_max_tool_calls > 0"
           )

    alter table(:agents) do
      add :max_tool_calls, :integer
    end

    create constraint(:agents, :max_tool_calls_positive,
             check: "max_tool_calls IS NULL OR max_tool_calls > 0"
           )
  end

  def down do
    drop constraint(:agents, :max_tool_calls_positive)
    drop constraint(:spaces, :default_max_tool_calls_positive)

    alter table(:agents) do
      remove :max_tool_calls
    end

    alter table(:spaces) do
      remove :default_max_tool_calls
    end
  end
end
