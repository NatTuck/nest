defmodule Nest.Models.CatalogThinkingTest do
  @moduledoc """
  `Nest.Models.Catalog.build/1`'s `"thinking_levels"` field: the payload the
  lobby and the agent pickers read.

  The field used to be a constant — every model was advertised as supporting the
  same five levels — so a picker offered a value the endpoint would reject. It
  now carries the union of the baseline list and whatever the model's provider
  advertised.

  These tests pin the field at the *payload* boundary rather than at
  `Nest.Models.ThinkingEffort`, because the payload is what the UI actually
  sees: a correct union that never reached `build/1` would still show the user
  the wrong picker.
  """

  use ExUnit.Case, async: true

  alias Nest.DotConfig
  alias Nest.DotConfig.Model
  alias Nest.Models.Catalog

  # `auto_models` is the scan's accumulator: `{provider, name} => %Model{}`.
  defp state(auto_models, static_config \\ %{providers: %{}, models: %{}}) do
    %{
      static_config: static_config,
      auto_models: auto_models,
      context_limits: %{},
      scan: nil
    }
  end

  # One entry of the scan's accumulator: a map so callers can merge several.
  defp discovered(name, provider, levels) do
    %{{provider, name} => %Model{name: name, provider_name: provider, thinking_levels: levels}}
  end

  defp build(auto_models), do: Catalog.build(state(auto_models))

  test "carries the baseline list for a model that advertised nothing" do
    # Silence is not a negative, so a model whose metadata says nothing is
    # offered the full baseline — the same behaviour every model had before this
    # feature existed.
    [model] = build(discovered("mystery", "p", []))

    assert model["thinking_levels"] == DotConfig.thinking_levels()
  end

  test "adds advertised levels without dropping the baseline" do
    # The measured V4.1-Flash case: its `/models` advertises
    # ["low","high","max"] while the endpoint also accepts 1..100. Unioning keeps
    # the baseline — so "medium" is still offered and its rejection is the
    # model's to report rather than ours to pre-empt.
    [model] = build(discovered("ds-flash", "typhon", ["low", "high", "max"]))

    assert model["thinking_levels"] == DotConfig.thinking_levels()
    assert "medium" in model["thinking_levels"]
  end

  test "surfaces an advertised level the baseline does not know" do
    [model] = build(discovered("weird", "p", ["adaptive"]))

    assert "adaptive" in model["thinking_levels"]
  end

  test "keeps each provider's capability separate for a shared model name" do
    # Two providers may serve the same name and disagree about what it accepts,
    # so one provider's advertised level must not appear on the other's copy.
    by_provider =
      Map.merge(discovered("shared", "a", ["adaptive"]), discovered("shared", "b", []))
      |> build()
      |> Map.new(&{&1["provider"], &1})

    assert "adaptive" in by_provider["a"]["thinking_levels"]
    refute "adaptive" in by_provider["b"]["thinking_levels"]
  end

  describe "default_thinking_effort" do
    # The resolved default level a form's `default` option displays (#252):
    # per-model config -> provider default -> global default -> hardcoded
    # fallback. The payload must always carry a non-nil value.
    test "falls back to the hardcoded default when config names none" do
      [model] = build(discovered("m", "p", []))

      assert model["default_thinking_effort"] == DotConfig.default_thinking_effort()
    end

    test "uses the model's configured thinking_effort first" do
      model = %Model{
        name: "m",
        provider_name: "p",
        thinking_effort: "high"
      }

      provider = %Nest.DotConfig.Provider{
        name: "p",
        models: [model],
        default_thinking_effort: "low"
      }

      static = %{
        providers: %{"p" => provider},
        models: %{{"p", "m"} => model},
        default_thinking_effort: "medium"
      }

      [entry] = Catalog.build(state(discovered("m", "p", []), static))
      assert entry["default_thinking_effort"] == "high"
    end

    test "falls back to the provider default when the model states none" do
      provider = %Nest.DotConfig.Provider{
        name: "p",
        models: [],
        default_thinking_effort: "low"
      }

      static = %{
        providers: %{"p" => provider},
        models: %{},
        default_thinking_effort: "medium"
      }

      [entry] = Catalog.build(state(discovered("m", "p", []), static))
      assert entry["default_thinking_effort"] == "low"
    end

    test "falls back to the global default when neither model nor provider states one" do
      static = %{
        providers: %{},
        models: %{},
        default_thinking_effort: "medium"
      }

      [entry] = Catalog.build(state(discovered("m", "p", []), static))
      assert entry["default_thinking_effort"] == "medium"
    end
  end

  test "still emits one entry per {provider, name}, sorted" do
    # The field is additive; the identity and ordering guarantees of the payload
    # are unchanged, and a picker that reorders itself between scans is a bug.
    models =
      build(Map.merge(discovered("zeta", "p", []), discovered("alpha", "p", [])))

    assert Enum.map(models, & &1["name"]) == ["alpha", "zeta"]
  end
end
