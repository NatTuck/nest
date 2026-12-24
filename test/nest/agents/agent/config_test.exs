defmodule Nest.Agents.Agent.ConfigTest do
  @moduledoc """
  Tests for the `Nest.Agents.Agent.Config` readers over
  `Nest.DotConfig.load/0`: `configured_max_tool_iterations/0`,
  `configured_async_message_max_tokens/0` and
  `resolve_thinking_effort/1`.

  Each reader falls back to a hardcoded default when its key is
  missing or the config can't be loaded. `resolve_thinking_effort/1`
  resolves the per-agent, per-model, per-provider and global
  thinking levels in that order.

  `create_client_config/1`'s threading of the resolved effort onto the
  `ClientConfig` is asserted end-to-end by
  `Nest.Agents.Agent.ModelNoticeTest` ("a thinking-only edit appends
  nothing, and is still a real edit").

  The per-model readers are addressed by the model's `{provider, name}`
  identity, so a name two providers serve cannot resolve to the wrong
  provider's config; that is covered in "model identity" below.
  """

  use ExUnit.Case, async: true

  import Mimic

  alias Nest.Agents.Agent

  setup :verify_on_exit!

  test "returns the configured value when DotConfig has one" do
    Mimic.stub(Nest.DotConfig, :load, fn ->
      {:ok, %{providers: %{}, models: %{}, max_tool_iterations: 7}}
    end)

    assert Agent.Config.configured_max_tool_iterations() == 7
  end

  test "returns the hardcoded default of 99 when DotConfig has no max_tool_iterations" do
    Mimic.stub(Nest.DotConfig, :load, fn ->
      {:ok, %{providers: %{}, models: %{}, max_tool_iterations: nil}}
    end)

    assert Agent.Config.configured_max_tool_iterations() == 99
  end

  test "returns the hardcoded default of 99 when DotConfig.load/0 returns an error" do
    Mimic.stub(Nest.DotConfig, :load, fn -> {:error, "no config file"} end)

    assert Agent.Config.configured_max_tool_iterations() == 99
  end

  describe "resolve_max_tool_calls/2" do
    # The precedence chain (#252): the agent's own override, else the space's
    # default, else the configured `max-tool-iterations`. A value that is not a
    # positive integer counts as "not stated" and falls through.
    setup do
      Mimic.stub(Nest.DotConfig, :load, fn ->
        {:ok, %{providers: %{}, models: %{}, max_tool_iterations: 17}}
      end)

      :ok
    end

    test "the agent override wins over the space default" do
      assert Agent.Config.resolve_max_tool_calls(5, 12) == 5
    end

    test "the space default applies when the agent names none" do
      assert Agent.Config.resolve_max_tool_calls(nil, 12) == 12
    end

    test "falls through to the configured value when neither names one" do
      assert Agent.Config.resolve_max_tool_calls(nil, nil) == 17
    end

    test "a non-positive or non-integer value counts as not stated" do
      assert Agent.Config.resolve_max_tool_calls(0, 12) == 12
      assert Agent.Config.resolve_max_tool_calls(-3, nil) == 17
      assert Agent.Config.resolve_max_tool_calls("5", 12) == 12
    end
  end

  describe "resolve_thinking_effort/1" do
    # DotConfig.load returns a config whose DotConfig.Model /
    # DotConfig.Provider structs carry per-model and per-provider
    # thinking defaults. The `thinking_effort` fields are already
    # normalized by `DotConfig.parse_thinking_effort/1` — an integer for a
    # numeric level, a string for a named one or free text.
    defp config_with(model_effort, provider_effort, global_effort) do
      model = %Nest.DotConfig.Model{
        name: "test-model",
        provider_name: "test-provider",
        thinking_effort: model_effort
      }

      provider = %Nest.DotConfig.Provider{
        name: "test-provider",
        default_thinking_effort: provider_effort
      }

      {:ok,
       %{
         models: %{{"test-provider", "test-model"} => model},
         providers: %{"test-provider" => provider},
         default_thinking_effort: global_effort
       }}
    end

    test "an explicit model-map thinking_level beats config defaults" do
      Mimic.stub(Nest.DotConfig, :load, fn -> config_with("off", "high", "low") end)

      assert Agent.Config.resolve_thinking_effort(%{
               name: "test-model",
               provider: "test-provider",
               thinking_level: "xhigh"
             }) == "xhigh"
    end

    test "per-model thinking-effort beats provider and global defaults" do
      Mimic.stub(Nest.DotConfig, :load, fn -> config_with("off", "high", "low") end)

      assert Agent.Config.resolve_thinking_effort(%{
               name: "test-model",
               provider: "test-provider"
             }) ==
               "off"
    end

    test "provider default beats the global default" do
      Mimic.stub(Nest.DotConfig, :load, fn -> config_with(nil, "high", "low") end)

      assert Agent.Config.resolve_thinking_effort(%{
               name: "test-model",
               provider: "test-provider"
             }) ==
               "high"
    end

    test "global default applies when neither model nor provider sets one" do
      Mimic.stub(Nest.DotConfig, :load, fn -> config_with(nil, nil, "low") end)

      assert Agent.Config.resolve_thinking_effort(%{
               name: "test-model",
               provider: "test-provider"
             }) ==
               "low"
    end

    test "falls back to the documented default when nothing is configured" do
      Mimic.stub(Nest.DotConfig, :load, fn -> config_with(nil, nil, nil) end)

      assert Agent.Config.resolve_thinking_effort(%{
               name: "test-model",
               provider: "test-provider"
             }) ==
               "low"
    end
  end

  describe "configured_async_message_max_tokens/0" do
    test "returns the configured value when DotConfig has one" do
      Mimic.stub(Nest.DotConfig, :load, fn ->
        {:ok, %{providers: %{}, models: %{}, max_async_message_tokens: 1_234}}
      end)

      assert Agent.Config.configured_async_message_max_tokens() == 1_234
    end

    test "returns the hardcoded default of 8000 when unset" do
      Mimic.stub(Nest.DotConfig, :load, fn ->
        {:ok, %{providers: %{}, models: %{}, max_async_message_tokens: nil}}
      end)

      assert Agent.Config.configured_async_message_max_tokens() == 8_000
    end

    test "returns the default when DotConfig.load/0 errors" do
      Mimic.stub(Nest.DotConfig, :load, fn -> {:error, "no config file"} end)

      assert Agent.Config.configured_async_message_max_tokens() == 8_000
    end
  end

  describe "model identity" do
    test "the per-model readers resolve the named provider, not a same-named model" do
      Mimic.stub(Nest.DotConfig, :load, fn -> shared_name_config() end)

      assert Agent.Config.configured_context_limit("a", "shared") == 1_000
      assert Agent.Config.configured_context_limit("b", "shared") == 2_000
      assert Agent.Config.configured_thinking_effort("a", "shared") == "low"
      assert Agent.Config.configured_thinking_effort("b", "shared") == "high"

      # A provider that does not define the model is `nil`, never the other
      # provider's value, and half an identity answers nothing.
      assert Agent.Config.configured_context_limit("c", "shared") == nil
      assert Agent.Config.configured_thinking_effort("c", "shared") == nil
      assert Agent.Config.configured_context_limit(nil, "shared") == nil
      assert Agent.Config.configured_thinking_effort("a", nil) == nil
    end

    test "create_client_config/1 keeps the model's provider" do
      # The map the channel and the row carry is `{name, provider,
      # thinking_level}`; the provider must reach the client config, or the
      # agent talks to whichever provider the catalog happened to merge last.
      assert {:ok, client_config} =
               Agent.Config.create_client_config(%{
                 name: "qwen3.5-plus",
                 provider: "model-studio"
               })

      assert client_config.model == "qwen3.5-plus"
      assert client_config.provider == "model-studio"
    end

    test "create_client_config/1 refuses a numeric effort on the Anthropic protocol" do
      # The Anthropic wire knob is `budget_tokens`, a token count — there is no
      # numeric *level* to send. Refusing at selection time is the honest
      # answer: dropping the level silently would leave the agent believing it
      # had asked for something that never went out.
      Mimic.stub(Nest.Models, :list, fn -> [model_entry("claude-ish", "anthropic-provider")] end)

      # `ChatModel.new/1` reads through `DotConfig.load!/0`, whose internal call
      # to `load/0` is local and so bypasses Mimic's proxy — both spellings are
      # stubbed for that reason.
      config = %{
        providers: %{
          "anthropic-provider" => %Nest.DotConfig.Provider{
            name: "anthropic-provider",
            base_url: "http://anthropic.example",
            protocol: "anthropic"
          }
        },
        models: %{}
      }

      Mimic.stub(Nest.DotConfig, :load, fn -> {:ok, config} end)
      Mimic.stub(Nest.DotConfig, :load!, fn -> config end)

      assert {:error, {:invalid_effort, msg}} =
               Agent.Config.create_client_config(%{
                 name: "claude-ish",
                 provider: "anthropic-provider",
                 thinking_level: 50
               })

      # The message names the offending level and the levels that *would* work,
      # so the operator can act on it instead of guessing.
      assert msg =~ "50"
      assert msg =~ "token budget"
      assert msg =~ ~s("low")

      # A free-text level is equally inexpressible here, and refused the same
      # way rather than dropped from the request silently.
      assert {:error, {:invalid_effort, _msg}} =
               Agent.Config.create_client_config(%{
                 name: "claude-ish",
                 provider: "anthropic-provider",
                 thinking_level: "adaptive"
               })

      # A named level the protocol knows is accepted.
      assert {:ok, client_config} =
               Agent.Config.create_client_config(%{
                 name: "claude-ish",
                 provider: "anthropic-provider",
                 thinking_level: "high"
               })

      assert client_config.thinking_effort == "high"
    end

    test "create_client_config/1 accepts a numeric effort on an OpenAI-compatible provider" do
      # The same number is legal where the wire has a numeric field — this is
      # the measured V4.1-Flash case, where `50` is accepted as a JSON number.
      Mimic.stub(Nest.Models, :list, fn -> [model_entry("ds-flash", "typhon")] end)

      config = %{
        providers: %{
          "typhon" => %Nest.DotConfig.Provider{
            name: "typhon",
            base_url: "http://typhon.example/v1",
            protocol: "openai"
          }
        },
        models: %{}
      }

      Mimic.stub(Nest.DotConfig, :load, fn -> {:ok, config} end)
      Mimic.stub(Nest.DotConfig, :load!, fn -> config end)

      assert {:ok, client_config} =
               Agent.Config.create_client_config(%{
                 name: "ds-flash",
                 provider: "typhon",
                 thinking_level: 50
               })

      assert client_config.thinking_effort === 50
    end

    test "create_client_config/1 refuses a bare name several providers serve" do
      Mimic.stub(Nest.Models, :list, fn ->
        [
          model_entry("shared", "a"),
          model_entry("shared", "b")
        ]
      end)

      Mimic.stub(Nest.DotConfig, :load, fn -> shared_name_config() end)

      assert {:error, %Nest.ChatModel.ModelNotFoundError{message: msg}} =
               Agent.Config.create_client_config(%{name: "shared"})

      assert msg =~ "several providers"
    end
  end

  # Two providers defining one model name, with different per-model config.
  defp shared_name_config do
    {:ok,
     %{
       providers: %{
         "a" => %Nest.DotConfig.Provider{name: "a"},
         "b" => %Nest.DotConfig.Provider{name: "b"}
       },
       models: %{
         {"a", "shared"} => %Nest.DotConfig.Model{
           name: "shared",
           provider_name: "a",
           context_limit: 1_000,
           thinking_effort: "low"
         },
         {"b", "shared"} => %Nest.DotConfig.Model{
           name: "shared",
           provider_name: "b",
           context_limit: 2_000,
           thinking_effort: "high"
         }
       }
     }}
  end

  defp model_entry(name, provider) do
    %{
      "name" => name,
      "provider" => provider,
      "context_limit" => nil,
      "multi_modal" => nil,
      "thinking_levels" => []
    }
  end
end
