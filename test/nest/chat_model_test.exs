defmodule Nest.ChatModelTest do
  @moduledoc """
  High-value tests for Nest.ChatModel focusing on:
  - Security contracts (API key resolution)
  - HTTP integration (auth headers)
  - Response robustness (different formats)
  - Error clarity (actionable messages)
  - Protocol selection (type safety)
  """

  use Nest.DataCase, async: true

  alias Nest.ChatModel
  alias Nest.DotConfig

  import ExUnit.CaptureLog
  import Mimic

  setup :verify_on_exit!

  describe "new/1 by model name" do
    test "creates OpenAI-compatible ClientConfig for model from config" do
      # qwen3.5-plus is defined in test/data/config.toml under model-studio provider
      assert {:ok, config} = ChatModel.new(model: "qwen3.5-plus")
      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.OpenAIClient
      assert config.model == "qwen3.5-plus"
    end

    test "returns ModelNotFoundError for unknown model" do
      assert {:error, %Nest.ChatModel.ModelNotFoundError{message: msg}} =
               ChatModel.new(model: "nonexistent-model-xyz")

      assert msg =~ "nonexistent-model-xyz"
    end
  end

  describe "new/1 with a model's provider" do
    test "uses the provider it is given, not another provider's copy of the name" do
      stub_shared_model()

      assert {:ok, config} = ChatModel.new(model: "shared-model", provider: "b")
      assert config.model == "shared-model"
      assert config.provider == "b"
      assert config.base_url == "http://b.local/v1"
    end

    test "refuses a bare name when several providers serve it" do
      # The whole point: the name alone does not identify a model, and picking
      # one silently is how an agent pinned to one endpoint ran on another.
      stub_shared_model()

      assert {:error, %Nest.ChatModel.ModelNotFoundError{message: msg}} =
               ChatModel.new(model: "shared-model")

      assert msg =~ "several providers"
      assert msg =~ "(a, b)"
      assert msg =~ ~s("provider/shared-model")
    end

    test "names a provider the config does not define" do
      # The model may well exist, so "model not found" would send the caller
      # looking in the wrong place.
      Mimic.stub(Nest.Models, :list, fn -> [] end)
      stub_config(["a"])

      assert {:error, %Nest.ChatModel.ProviderNotFoundError{message: msg}} =
               ChatModel.new(model: "x", provider: "ghost")

      assert msg =~ "ghost"
    end

    test "names a provider the catalog still lists but the config no longer defines" do
      # The catalog outlives a config edit until the next scan, so a deleted
      # provider's discovered models linger; resolving through them would build a
      # client for a provider that is gone.
      Mimic.stub(Nest.Models, :list, fn -> [model_entry("x", "ghost")] end)
      stub_config(["a"])

      assert {:error, %Nest.ChatModel.ProviderNotFoundError{message: msg}} =
               ChatModel.new(model: "x")

      assert msg =~ "ghost"
    end

    test "resolves a bare name when exactly one provider serves it" do
      Mimic.stub(Nest.Models, :list, fn -> [model_entry("only-here", "a")] end)
      stub_config(["a"])

      assert {:ok, config} = ChatModel.new(model: "only-here")
      assert config.provider == "a"
    end

    test "names both halves when the provider does not serve the model" do
      Mimic.stub(Nest.Models, :list, fn -> [] end)
      stub_config(["a"])

      assert {:error, %Nest.ChatModel.ModelNotFoundError{message: msg}} =
               ChatModel.new(model: "nope", provider: "a")

      assert msg =~ "a/nope"
    end
  end

  describe "resolve_provider/1 (the one rule for which endpoint a model is on)" do
    test "answers the provider the map names, without consulting the catalog" do
      Mimic.stub(Nest.Models, :list, fn -> [] end)

      assert ChatModel.resolve_provider(%{name: "x", provider: "p"}) == "p"
      assert ChatModel.resolve_provider(%{"name" => "x", "provider" => "p"}) == "p"
    end

    test "answers the one provider the catalog serves the name from" do
      Mimic.stub(Nest.Models, :list, fn -> [model_entry("only-here", "a")] end)

      assert ChatModel.resolve_provider(%{name: "only-here"}) == "a"
    end

    test "answers nil when several providers serve the name" do
      # The prompt asks this before the client config exists, so it must refuse
      # exactly where `new/1` refuses — never pick one of them.
      stub_shared_model()

      assert ChatModel.resolve_provider(%{name: "shared-model"}) == nil
    end

    test "answers nil for a name the catalog does not have, and for no model" do
      Mimic.stub(Nest.Models, :list, fn -> [] end)

      assert ChatModel.resolve_provider(%{name: "ghost"}) == nil
      assert ChatModel.resolve_provider(nil) == nil
      assert ChatModel.resolve_provider(%{}) == nil
    end

    test "answers nil when the catalog cannot be asked" do
      # Prompt composition runs in the caller (and in `Agent.init/1` for an
      # unprepared start), so a Models process that is down must degrade to
      # "cannot resolve" rather than take the start down with it.
      Mimic.stub(Nest.Models, :list, fn -> exit(:timeout) end)

      assert ChatModel.resolve_provider(%{name: "x"}) == nil
    end
  end

  describe "new/1 by provider" do
    test "creates config using provider's first explicit model" do
      # model-studio has explicit models defined
      assert {:ok, config} = ChatModel.new(provider: "model-studio")
      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.OpenAIClient
      # First model in config is qwen3.5-plus
      assert config.model == "qwen3.5-plus"
    end

    test "returns ProviderNotFoundError for unknown provider" do
      assert {:error, %Nest.ChatModel.ProviderNotFoundError{message: msg}} =
               ChatModel.new(provider: "nonexistent-provider-xyz")

      assert msg =~ "nonexistent-provider-xyz"
    end
  end

  describe "new/1 by tag" do
    test "creates config for first provider matching tag" do
      # "local" tag matches pegasus provider
      assert {:ok, config} = ChatModel.new(tag: "local")
      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.OpenAIClient
    end

    test "returns ProviderNotFoundError when no provider has tag" do
      assert {:error, %Nest.ChatModel.ProviderNotFoundError{message: msg}} =
               ChatModel.new(tag: "nonexistent-tag")

      assert msg =~ "nonexistent-tag"
    end
  end

  describe "new!/1 error raising" do
    test "raises ModelNotFoundError for unknown model" do
      assert_raise Nest.ChatModel.ModelNotFoundError, ~r/unknown-model/, fn ->
        ChatModel.new!(model: "unknown-model")
      end
    end

    test "raises ProviderNotFoundError for unknown provider" do
      assert_raise Nest.ChatModel.ProviderNotFoundError, ~r/unknown-provider/, fn ->
        ChatModel.new!(provider: "unknown-provider")
      end
    end

    test "raises ArgumentError when no option specified" do
      assert_raise ArgumentError, ~r/Must specify/, fn ->
        ChatModel.new!([])
      end
    end
  end

  describe "from_provider/2" do
    test "creates client config using explicit provider" do
      assert {:ok, config} = ChatModel.from_provider("model-studio", "MiniMax-M2.5")
      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.OpenAIClient
      assert config.model == "MiniMax-M2.5"
    end

    test "creates config using provider's first model when none specified" do
      assert {:ok, config} = ChatModel.from_provider("model-studio")
      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.OpenAIClient
      assert config.model == "qwen3.5-plus"
    end

    test "raises ProviderNotFoundError for unknown provider" do
      assert_raise Nest.ChatModel.ProviderNotFoundError, ~r/unknown-provider/, fn ->
        ChatModel.from_provider("unknown-provider", "some-model")
      end
    end
  end

  describe "protocol selection" do
    test "selects Nest.LLM.AnthropicClient for anthropic protocol" do
      {:ok, config} =
        ChatModel.from_provider("anthropic-provider", "claude-3-opus-20240229")

      assert %Nest.LLM.ClientConfig{} = config
      assert config.client == Nest.LLM.AnthropicClient
      assert config.model == "claude-3-opus-20240229"
    end
  end

  describe "LLM silence bounds" do
    test "both bounds are filled from the provider, in milliseconds" do
      # model-studio sets neither key in the test config -> 900s / 120s.
      {:ok, config} = ChatModel.from_provider("model-studio", "qwen3.5-plus")
      assert config.first_byte_timeout == 900_000
      assert config.stream_idle_timeout == 120_000
    end

    test "a provider's legacy `timeout` fills only the first-byte bound" do
      # pegasus has `timeout = 60` in the test config -> 60_000 ms first byte,
      # and the idle bound stays at its own default. pegasus uses auto-models, so
      # we need to pass a model name explicitly.
      {:ok, config} = ChatModel.from_provider("pegasus", "some-model")
      assert config.first_byte_timeout == 60_000
      assert config.stream_idle_timeout == 120_000
    end

    test "an explicit stream_idle_timeout is carried through" do
      provider = %DotConfig.Provider{
        name: "explicit",
        base_url: "http://explicit.example/v1",
        api_key: "k",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: [],
        first_byte_timeout_seconds: 1_800,
        stream_idle_timeout_seconds: 30
      }

      {:ok, config} = ChatModel.build_client_config(provider, "some-model")
      assert config.first_byte_timeout == 1_800_000
      assert config.stream_idle_timeout == 30_000
    end
  end

  describe "API key resolution security" do
    test "resolves environment variable keys" do
      # Set an environment variable for testing
      System.put_env("TEST_API_KEY", "resolved-from-env")

      provider = %DotConfig.Provider{
        name: "env-test",
        base_url: "http://test.com",
        api_key: "${TEST_API_KEY}",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: []
      }

      # Create a model - the key should be resolved from env
      {:ok, config} = ChatModel.build_client_config(provider, "test-model")
      assert config.api_key == "resolved-from-env"

      System.delete_env("TEST_API_KEY")
    end

    test "reads API key from file when using file: prefix" do
      # Create a temporary file with API key
      tmp_file =
        Path.join(System.tmp_dir!(), "test_api_key_#{System.unique_integer([:positive])}")

      File.write!(tmp_file, "  key-from-file  \n")

      provider = %DotConfig.Provider{
        name: "file-test",
        base_url: "http://test.com",
        api_key: "file:#{tmp_file}",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: []
      }

      {:ok, config} = ChatModel.build_client_config(provider, "test-model")
      assert config.api_key == "key-from-file"

      File.rm!(tmp_file)
    end

    test "passes through plain API keys unchanged" do
      provider = %DotConfig.Provider{
        name: "plain-test",
        base_url: "http://test.com",
        api_key: "sk-plain-key-123",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: []
      }

      {:ok, config} = ChatModel.build_client_config(provider, "test-model")
      assert config.api_key == "sk-plain-key-123"
    end

    test "an unresolvable reference yields no credential rather than raising" do
      # The variable is set nowhere. `DotConfig.load/0` rejects such a key
      # at startup, so reaching a client means the key went bad after load
      # (the variable was unset, the file removed). A chat turn must not
      # crash over that — it goes out unauthenticated.
      System.delete_env("NEST_TEST_DEFINITELY_UNSET_API_KEY")

      provider = %DotConfig.Provider{
        name: "unresolvable-test",
        base_url: "http://test.com",
        api_key: "${NEST_TEST_DEFINITELY_UNSET_API_KEY}",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: []
      }

      assert {:ok, config} = ChatModel.build_client_config(provider, "test-model")
      assert config.api_key == nil

      assert {:ok, anthropic_config} =
               ChatModel.build_client_config(%{provider | protocol: "anthropic"}, "test-model")

      assert anthropic_config.api_key == nil
    end
  end

  describe "list_models/1 HTTP integration" do
    test "sends correct Authorization header with Bearer token" do
      provider = %DotConfig.Provider{
        name: "http-test",
        base_url: "http://api.test.com/v1",
        api_key: "test-api-key-xyz",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      # Expect Req.get with correct auth header
      expect(Req, :get, fn url, opts ->
        assert url == "http://api.test.com/v1/models"

        headers = Keyword.get(opts, :headers, [])
        assert {"Authorization", "Bearer test-api-key-xyz"} in headers

        {:ok, %{status: 200, body: %{"data" => [%{"id" => "model1"}]}}}
      end)

      ChatModel.list_models(provider)
    end

    test "sends no Authorization header when the key reference cannot be resolved" do
      # The variable is set nowhere, so the reference cannot be resolved.
      # Discovery must not crash over it: the request goes out unauthenticated
      # and the provider's own 401 is the failure.
      System.delete_env("NEST_TEST_DEFINITELY_UNSET_API_KEY")

      provider = %DotConfig.Provider{
        name: "unresolvable-key",
        base_url: "http://api.test.com/v1",
        api_key: "${NEST_TEST_DEFINITELY_UNSET_API_KEY}",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      expect(Req, :get, fn url, opts ->
        assert url == "http://api.test.com/v1/models"

        headers = Keyword.get(opts, :headers, [])
        refute Enum.any?(headers, &match?({"Authorization", _}, &1))

        {:ok, %{status: 401, body: %{"error" => "unauthorized"}}}
      end)

      log =
        capture_log(fn ->
          assert ChatModel.list_models(provider) == []
        end)

      assert log =~ "Provider returned status 401"
    end

    test "handles OpenAI-style /models response format" do
      provider = %DotConfig.Provider{
        name: "openai-format",
        base_url: "http://api.test.com/v1",
        api_key: "key",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      stub(Req, :get, fn _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "data" => [
               %{"id" => "gpt-4"},
               %{"id" => "gpt-3.5-turbo"},
               %{"object" => "irrelevant"}
             ]
           }
         }}
      end)

      models = ChatModel.list_models(provider)
      assert "gpt-4" in models
      assert "gpt-3.5-turbo" in models
      # Only extracts valid entries
      assert length(models) == 2
    end

    test "handles alternative /models response format" do
      provider = %DotConfig.Provider{
        name: "alt-format",
        base_url: "http://api.test.com/v1",
        api_key: "key",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      stub(Req, :get, fn _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "models" => [
               %{"name" => "custom-model-1"},
               %{"name" => "custom-model-2"}
             ]
           }
         }}
      end)

      models = ChatModel.list_models(provider)
      assert "custom-model-1" in models
      assert "custom-model-2" in models
    end

    test "returns empty list for malformed response" do
      provider = %DotConfig.Provider{
        name: "malformed",
        base_url: "http://api.test.com/v1",
        api_key: "key",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      stub(Req, :get, fn _url, _opts ->
        {:ok, %{status: 200, body: %{"unexpected" => "format"}}}
      end)

      assert ChatModel.list_models(provider) == []
    end

    test "returns empty list on HTTP error" do
      provider = %DotConfig.Provider{
        name: "error",
        base_url: "http://api.test.com/v1",
        api_key: "key",
        protocol: "openai",
        auto_models: true,
        tags: [],
        models: []
      }

      stub(Req, :get, fn _url, _opts ->
        {:error, :nxdomain}
      end)

      log =
        capture_log(fn ->
          assert ChatModel.list_models(provider) == []
        end)

      assert log =~ "Failed to list models from error"
      assert log =~ "nxdomain"
    end
  end

  describe "list_models/1 by provider name" do
    test "returns empty list for unknown provider name" do
      log =
        capture_log(fn ->
          assert ChatModel.list_models("unknown-provider-xyz") == []
        end)

      assert log =~ "Provider not found: unknown-provider-xyz"
    end
  end

  # Two providers serving one model name, which is the case the identity exists
  # for. Stubbed rather than added to `test/data/config.toml` so no other test
  # file's catalog grows a duplicate name.
  defp stub_shared_model do
    Mimic.stub(Nest.Models, :list, fn ->
      [model_entry("shared-model", "a"), model_entry("shared-model", "b")]
    end)

    stub_config(["a", "b"])
  end

  # `ChatModel.new/1` reads the config through `DotConfig.load!/0`, whose
  # internal call to `load/0` is a *local* call and so bypasses Mimic's proxy
  # (see `Nest.DotConfig.load/0`). Both spellings are stubbed for that reason.
  defp stub_config(names) do
    config = config_with_providers(names)
    Mimic.stub(Nest.DotConfig, :load, fn -> {:ok, config} end)
    Mimic.stub(Nest.DotConfig, :load!, fn -> config end)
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

  defp config_with_providers(names) do
    providers =
      Map.new(names, fn name ->
        {name,
         %DotConfig.Provider{
           name: name,
           base_url: "http://#{name}.local/v1",
           protocol: "openai"
         }}
      end)

    %{providers: providers, models: %{}}
  end
end
