defmodule Nest.DotConfigThinkingTest do
  @moduledoc """
  The reasoning-effort config surface: how a `thinking-effort` value is read from
  TOML and normalized for the wire.

  Split out of `Nest.DotConfigTest`, which was at its file-length cap, and kept
  next to `Nest.DotConfig.ThinkingEffort`'s rules because every case here is
  about that one vocabulary.

  The rules being pinned, all measured against a real endpoint:

    * a named level is carried as its own string;
    * a **number** stays an integer, because V4.1-Flash accepts `50` and rejects
      `"50"` with "must be an integer in 1..100";
    * a digit-only string is the number it spells, so `"50"` and `50` cannot
      mean different things;
    * a level nobody has taught the system is carried verbatim, so a model that
      invents one stays reachable;
    * a value that is not a level at all is a startup error, not a silent
      "not stated".
  """

  use ExUnit.Case, async: true

  alias Nest.DotConfig

  # Write a config to a temp file for `DotConfig.load/1`, removed when the test
  # that wrote it exits.
  defp write_toml!(toml, label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "nest-tmp-#{label}_#{System.unique_integer([:positive])}.toml"
      )

    File.write!(path, toml)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "the configured default" do
    test "parses the top-level global default, and falls back to the documented one" do
      assert DotConfig.default_thinking_effort() == "low"

      toml = """
      default-thinking-effort = "low"
      """

      {:ok, config} = DotConfig.load(write_toml!(toml, "global_thinking"))
      assert DotConfig.default_thinking_effort(config) == "low"
    end

    test "parses a per-provider and a per-model value" do
      toml = """
      [providers.pegasus]
      base-url = "http://example.com/v1"
      api-key = "x"
      default-thinking-effort = "high"

      [[providers.pegasus.models]]
      name = "pegasus-mini"
      thinking-effort = "off"
      """

      {:ok, config} = DotConfig.load(write_toml!(toml, "provider_model_thinking"))
      assert config.providers["pegasus"].default_thinking_effort == "high"
      assert config.models[{"pegasus", "pegasus-mini"}].thinking_effort == "off"
    end

    test "keeps a free-text level a provider invented" do
      # A model may accept a level this system has never heard of. Refusing it
      # would make that model unreachable, so it is carried verbatim — the
      # model's own 400 is the authority on whether it was real.
      toml = """
      default-thinking-effort = "turbo"
      """

      {:ok, config} = DotConfig.load(write_toml!(toml, "free_text_thinking"))
      assert DotConfig.default_thinking_effort(config) == "turbo"
    end
  end

  describe "a numeric level" do
    test "is an integer, so it reaches the wire as a number" do
      toml = """
      [providers.typhon]
      base-url = "http://example.com/v1"
      api-key = "x"

      [[providers.typhon.models]]
      name = "ds-flash"
      thinking-effort = 50
      """

      {:ok, config} = DotConfig.load(write_toml!(toml, "numeric_thinking"))
      assert config.models[{"typhon", "ds-flash"}].thinking_effort == 50
    end

    test "a digit-only string is the number it spells" do
      assert DotConfig.parse_thinking_effort("50") == 50
      assert DotConfig.parse_thinking_effort(" 7 ") == 7
      assert DotConfig.parse_thinking_effort(50) == 50
    end
  end

  describe "parse_thinking_effort/1" do
    test "carries every named level through unchanged" do
      for level <- DotConfig.thinking_levels() do
        assert DotConfig.parse_thinking_effort(level) == level
      end
    end

    test "leaves nil as nil, so a caller's default applies" do
      assert DotConfig.parse_thinking_effort(nil) == nil
    end

    test "refuses the values that are not levels at all" do
      # A blank string is a config typo, not "not stated": treating it as nil
      # would hide the mistake. A non-positive or non-integer number is not a
      # level either, and a negative is not free text (a leading "-" is not a
      # run of digits).
      for bad <- ["", "   ", 0, -1, 1.5, :low, %{}, []] do
        assert_raise RuntimeError, ~r/Invalid thinking-effort/, fn ->
          DotConfig.parse_thinking_effort(bad)
        end
      end
    end

    test "refuses free text longer than the storage bound" do
      # A level is stored and re-sent, so it needs *a* bound; a pasted document
      # must not become one.
      assert_raise RuntimeError, ~r/limited to 64 bytes/, fn ->
        DotConfig.parse_thinking_effort(String.duplicate("a", 65))
      end

      # Exactly at the bound is fine.
      at_bound = String.duplicate("a", 64)
      assert DotConfig.parse_thinking_effort(at_bound) == at_bound
    end
  end
end
