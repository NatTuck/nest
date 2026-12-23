defmodule NestWeb.LobbyChannel.ProvidersSerializeTest do
  @moduledoc """
  `NestWeb.LobbyChannel.Providers.providers/0`: the provider payload the GUI
  reads, and its round trip through the writer.

  Split out of `NestWeb.LobbyChannel.ProvidersTest`, which was at its
  file-length cap. The split is by concern: this file is about *serialization*
  (what the browser receives, and whether a saved value survives a save/read
  cycle), while the parent is about the `save_providers` handler's refusals.

  Runs `async: true` with a uniquely-named temp `local.toml` per test, injected
  by stubbing `Nest.DotConfig.local_file/0` rather than through the
  process-global `:local_config_file` app env.
  """

  use NestWeb.ChannelCase, async: true

  alias Nest.DotConfig.Provider
  alias Nest.DotConfig.Writer
  alias NestWeb.LobbyChannel.Providers

  setup do
    local_file =
      Path.join(System.tmp_dir!(), "providers_ser_#{System.unique_integer([:positive])}.toml")

    Mimic.stub(Nest.DotConfig, :local_file, fn -> local_file end)
    on_exit(fn -> File.rm(local_file) end)

    {:ok, local_file: local_file}
  end

  test "serializes the configured providers with string keys" do
    providers = Providers.providers()

    pegasus = Enum.find(providers, &(&1["name"] == "pegasus"))
    assert pegasus["base_url"] == "http://pegasus:8080/v1"
    assert pegasus["auto_models"] == true
    assert pegasus["expose_models"] == false
    assert pegasus["probe_multimodal"] == false
    assert is_list(pegasus["models"])
  end

  test "persists expose_models and probe_multimodal through the writer and re-serializes them" do
    providers = [
      %Provider{
        name: "exposed",
        base_url: "http://exposed.example/v1",
        api_key: "k",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: [],
        auto_probe: true,
        expose_models: true,
        probe_multimodal: true
      }
    ]

    assert :ok = Writer.save_providers(providers)

    # `providers/0` reads the file the writer just wrote, so finding the
    # provider here is the round-trip: a field the writer dropped would come
    # back as the reader's default (`false`) instead.
    exposed = Enum.find(Providers.providers(), &(&1["name"] == "exposed"))
    assert exposed["expose_models"] == true
    assert exposed["probe_multimodal"] == true
  end

  test "round-trips a numeric reasoning-effort level as a number" do
    # The value's *type* decides the JSON type on the wire, and V4.1-Flash
    # rejects the string "50" while accepting 50 — so a numeric level must
    # survive the save/read cycle as an integer, not be stringified on the way.
    providers = [
      %Provider{
        name: "typhon",
        base_url: "http://typhon.example/v1",
        api_key: "k",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: [
          %Nest.DotConfig.Model{name: "ds-flash", thinking_effort: 50}
        ],
        auto_probe: true
      }
    ]

    assert :ok = Writer.save_providers(providers)

    typhon = Enum.find(Providers.providers(), &(&1["name"] == "typhon"))
    [model] = typhon["models"]
    assert model["thinking_effort"] == 50
  end

  test "round-trips a free-text reasoning-effort level verbatim" do
    providers = [
      %Provider{
        name: "typhon",
        base_url: "http://typhon.example/v1",
        api_key: "k",
        protocol: "openai",
        auto_models: false,
        tags: [],
        models: [
          %Nest.DotConfig.Model{name: "ds-flash", thinking_effort: "adaptive"}
        ],
        auto_probe: true
      }
    ]

    assert :ok = Writer.save_providers(providers)

    typhon = Enum.find(Providers.providers(), &(&1["name"] == "typhon"))
    [model] = typhon["models"]
    assert model["thinking_effort"] == "adaptive"
  end

  describe "default_thinking_effort/0" do
    test "is the hardcoded fallback when the config names no global default" do
      # test/data/config.toml sets no top-level `default-thinking-effort`, and
      # `test/data/local.toml` does not exist, so the resolved default is the
      # hardcoded fallback. This is what the lobby `init` payload and the model
      # catalog's per-model `default_thinking_effort` build on (#252).
      assert Providers.default_thinking_effort() == Nest.DotConfig.default_thinking_effort()
    end

    test "is the configured global default when the config names one" do
      Mimic.stub(Nest.DotConfig, :load, fn ->
        {:ok,
         %{
           providers: %{},
           models: %{},
           default_thinking_effort: "high",
           deleted_providers: []
         }}
      end)

      assert Providers.default_thinking_effort() == "high"
    end

    test "falls back to the hardcoded default when the config cannot be loaded" do
      Mimic.stub(Nest.DotConfig, :load, fn -> {:error, "no config"} end)

      assert Providers.default_thinking_effort() == Nest.DotConfig.default_thinking_effort()
    end
  end
end
