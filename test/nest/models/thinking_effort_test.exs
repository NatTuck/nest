defmodule Nest.Models.ThinkingEffortTest do
  @moduledoc """
  `Nest.Models.ThinkingEffort`: the levels a model is offered.

  The rule under test is that support is **additive, never narrowing** — the
  baseline list is always offered, whatever a provider advertised is added on
  top, and free text is always permitted. So there is no case in which a level
  disappears from the picker.
  """

  use ExUnit.Case, async: true

  alias Nest.DotConfig
  alias Nest.Models.ThinkingEffort

  defp model(name, provider) do
    %Nest.DotConfig.Model{name: name, provider_name: provider}
  end

  describe "effective/2" do
    test "offers the baseline list for a model that advertised nothing" do
      # Silence is not a negative: a model whose metadata says nothing gets the
      # full baseline, exactly like every model did before this feature existed.
      assert ThinkingEffort.effective(model("mystery", "p"), %{}) ==
               DotConfig.thinking_levels()
    end

    test "adds advertised levels on top of the baseline rather than replacing it" do
      # The measured V4.1-Flash case: it advertises ["low","high","max"] but
      # accepts more than that. Unioning means "medium" — which the operator's
      # baseline includes — is still offered, so a rejection is the model's to
      # report rather than ours to pre-empt.
      auto = %{{"p", "ds-flash"} => %DotConfig.Model{thinking_levels: ["low", "high", "max"]}}

      levels = ThinkingEffort.effective(model("ds-flash", "p"), auto)

      assert levels == DotConfig.thinking_levels()
      assert "low" in levels
      assert "medium" in levels
    end

    test "surfaces a level the baseline does not know about" do
      # A provider that invents a level must be reachable without a code
      # change; this is the whole point of the union.
      auto = %{{"p", "weird"} => %DotConfig.Model{thinking_levels: ["adaptive"]}}

      assert "adaptive" in ThinkingEffort.effective(model("weird", "p"), auto)
    end

    test "keeps the baseline order first, so the picker does not reshuffle" do
      # An order that changes between scans is a bug, not a detail.
      auto = %{{"p", "m"} => %DotConfig.Model{thinking_levels: ["zzz", "low"]}}

      levels = ThinkingEffort.effective(model("m", "p"), auto)

      assert Enum.take(levels, length(DotConfig.thinking_levels())) ==
               DotConfig.thinking_levels()

      assert List.last(levels) == "zzz"
    end

    test "matches on the {provider, name} pair, not the name alone" do
      # Two providers may serve the same name and disagree about what it
      # accepts, so one provider's advertised level is not evidence about the
      # other's copy.
      auto = %{{"other", "shared"} => %DotConfig.Model{thinking_levels: ["adaptive"]}}

      refute "adaptive" in ThinkingEffort.effective(model("shared", "p"), auto)
    end

    test "deduplicates a level advertised more than once" do
      auto = %{{"p", "m"} => %DotConfig.Model{thinking_levels: ["low", "low"]}}

      levels = ThinkingEffort.effective(model("m", "p"), auto)

      assert levels == Enum.uniq(levels)
    end

    test "ignores a non-list entry rather than raising" do
      auto = %{{"p", "m"} => %DotConfig.Model{thinking_levels: :unreadable}}

      assert ThinkingEffort.effective(model("m", "p"), auto) == DotConfig.thinking_levels()
    end
  end

  describe "advertised/1" do
    test "reads a discovered entry's levels, and nothing from an absent one" do
      assert ThinkingEffort.advertised(%DotConfig.Model{thinking_levels: ["low"]}) == ["low"]
      assert ThinkingEffort.advertised(nil) == []
      assert ThinkingEffort.advertised(%{name: "no levels"}) == []
    end
  end
end
