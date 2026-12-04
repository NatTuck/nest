defmodule Nest.LLM.DiscoverThinkingTest do
  @moduledoc """
  `Discover.extract_thinking_levels_from_model/1`: the levels a provider's
  `/models` body advertises.

  Every shape here was measured against a real endpoint during development:

    * the nested `effort` block is DeepSeek's own `/v1/models`;
    * the nested `reasoning` block is OpenRouter's (352 of 468 models carry it);
    * the flat `thinking_levels` list is the typhon/resin endpoint's.

  The extractor is deliberately silent on anything it does not recognize: an
  empty result means "advertised nothing", which
  `Nest.Models.ThinkingEffort.effective/2` unions onto the baseline list. It is
  never a claim that the model supports no reasoning, because that would narrow
  the picker and hide a capability.
  """

  use ExUnit.Case, async: true

  alias Nest.LLM.Discover

  describe "extract_thinking_levels_from_model/1" do
    test "reads the flat thinking_levels list" do
      # Measured: typhon:8002's DeepSeek-V4.1-Flash-1017 advertises exactly
      # this, while also accepting the integers 1..100 that it never mentions.
      assert Discover.extract_thinking_levels_from_model(%{
               "id" => "deepseek-ai/DeepSeek-V4.1-Flash-1017",
               "supports_reasoning" => true,
               "thinking_levels" => ["low", "high", "max"]
             }) == ["low", "high", "max"]
    end

    test "reads the nested effort.supported_levels shape" do
      # Measured: DeepSeek's own /v1/models publishes `effort` alongside
      # `default_level`. The default is not read here — the levels are what a
      # picker offers — but the shape must not be mistaken for silence.
      assert Discover.extract_thinking_levels_from_model(%{
               "id" => "deepseek-flash",
               "effort" => %{
                 "supported_levels" => ["low", "high", "max"],
                 "default_level" => "high"
               }
             }) == ["low", "high", "max"]
    end

    test "reads the nested reasoning.supported_efforts shape" do
      # Measured: OpenRouter's per-model `reasoning` block.
      assert Discover.extract_thinking_levels_from_model(%{
               "id" => "z-ai/glm-5.4",
               "reasoning" => %{
                 "supported_efforts" => ["max", "high", "low"],
                 "default_effort" => "max",
                 "mandatory" => true
               }
             }) == ["max", "high", "low"]
    end

    test "prefers the more specific shape when a body carries several" do
      # `effort` is DeepSeek's own spelling and is checked before the
      # OpenRouter-style `reasoning` block, which is checked before the flat
      # list. A body carrying two is not something we have measured, so the
      # precedence exists only to make the answer deterministic.
      assert Discover.extract_thinking_levels_from_model(%{
               "effort" => %{"supported_levels" => ["low"]},
               "reasoning" => %{"supported_efforts" => ["high"]},
               "thinking_levels" => ["max"]
             }) == ["low"]
    end

    test "reports silence as an empty list, never as a negative" do
      # Nothing recognized: the caller unions this onto the baseline, so an
      # omission costs nothing. Treating it as "no reasoning" would hide a
      # capability the model may well have.
      assert Discover.extract_thinking_levels_from_model(%{"id" => "mystery"}) == []

      assert Discover.extract_thinking_levels_from_model(%{"id" => "x", "capabilities" => %{}}) ==
               []

      assert Discover.extract_thinking_levels_from_model(nil) == []
      assert Discover.extract_thinking_levels_from_model("not a map") == []
    end

    test "a knob that exists without a published value set is not a claim" do
      # `supported_parameters` naming `reasoning_effort` says the parameter is
      # accepted, not which values it takes. Answering with a guessed set would
      # be a false claim, so it is ignored — the answer is "nothing advertised",
      # which the caller unions onto the baseline rather than treating as a
      # negative.
      assert Discover.extract_thinking_levels_from_model(%{
               "id" => "openai/gpt-6.2-sol",
               "supported_parameters" => ["reasoning_effort", "tools", "temperature"]
             }) == []
    end

    test "keeps only usable level names, without raising on a malformed body" do
      # A provider's typo must not take down a scan. Non-string entries and
      # blanks are dropped; the rest survive, deduplicated.
      assert Discover.extract_thinking_levels_from_model(%{
               "thinking_levels" => ["low", 50, "", nil, "low", "high"]
             }) == ["low", "high"]
    end

    test "a malformed nested block contributes nothing" do
      # `supported_levels` present but not a list is unreadable, not a negative.
      assert Discover.extract_thinking_levels_from_model(%{
               "effort" => %{"supported_levels" => "low"}
             }) == []

      assert Discover.extract_thinking_levels_from_model(%{
               "reasoning" => %{"supported_efforts" => nil}
             }) == []
    end
  end
end
