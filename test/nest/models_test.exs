defmodule Nest.ModelsTest do
  @moduledoc """
  Tests for the merged model list and per-provider context-limit
  cache managed by `Nest.Models`.

  Regression coverage for the auto-discovery bug where
  `[providers.minimax]` (whose `/v1/models` returns pure OpenAI-shape
  entries with no recognized limit field) was rendered as having
  zero models in `Models.list/0`, because `query_provider/1` derived
  the merged-map names from `list_models_with_limits/1`'s filtered
  output instead of calling `list_models/1` independently.

  ## Synchronization model

  `Nest.Models` is a singleton GenServer shared across tests in the
  whole `mix test` run, so this module is `async: false`. Each test
  stubs `Req.get` (Mimic), triggers `Models.refresh/0`, then waits
  for the next `{:models_updated, _}` PubSub broadcast via
  `ModelsTestHelpers.await_models_refresh/0` — which guarantees the
  background scan Task has completed before assertions run.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mimic

  alias Nest.Models
  alias Nest.Test.ModelsTestHelpers

  # `:sys.replace_state/3` with an explicit timeout: OTP's default is 5000 ms,
  # well over both this suite's 500 ms test bound and ExUnit's 2000 ms per-test
  # ceiling, so a wedged server surfaces as the stuck call it is rather than as
  # a test timeout (#21).
  defp replace_state(pid, fun), do: :sys.replace_state(pid, fun, 1_000)

  setup :set_mimic_global

  setup do
    test_pid = self()

    # Stub the only auto-models provider in test/data/config.toml
    # (`pegasus`) to return a mix of:
    #   * 2 OpenAI-shape entries with no limit field — the MiniMax
    #     regression: names must appear in `Models.list/0` even though
    #     `extract_limit_from_model/1` returns nil for both.
    #   * 1 vLLM-shape entry with `max_model_len` — limits must still
    #     get cached for providers that include recognized fields.
    #   * 1 image-capable entry with NO limit field — the multi-modal
    #     regression: an image-capable model that reports no context
    #     limit must survive the scan with its capability intact.
    #   * `pegasus-per-model-test` (static, `multi-modal` unset) and
    #     `pegasus-static-audio` (static `multi-modal` set by one test
    #     via `:sys.replace_state`) — the static-vs-detected fixtures.
    #   * `MiniMax-M2.5` is image-capable here while its static twin under
    #     `model-studio` sets nothing — the cross-provider fill-in guard.
    #   * `pegasus-text-only` publishes `["text"]` — a *declared* text-only
    #     answer, which must stay distinct from the `nil` that the `id`-only
    #     entries produce.
    #
    # A second auto provider (`other-auto`, injected by the one-request
    # test) is answered too, so a scan with two providers can be counted.
    # Every request is also reported to the test process so a test can
    # assert how many `/models` requests a provider scan costs.
    stub(Req, :get, fn url, _opts ->
      send(test_pid, {:models_req_get, url})

      if String.contains?(url, "pegasus") do
        {:ok,
         %{
           status: 200,
           body: %{
             "data" => [
               %{
                 "id" => "MiniMax-M3",
                 "object" => "model",
                 "owned_by" => "minimax",
                 "created" => 1_780_272_000
               },
               %{
                 "id" => "MiniMax-M2.5",
                 "object" => "model",
                 "owned_by" => "minimax",
                 "created" => 1_780_272_000,
                 # Image-capable on purpose: `MiniMax-M2.5` is also a static
                 # entry under the unscanned `model-studio`, so this is the
                 # same-name/different-provider pair the fill-in must NOT cross.
                 "input_modalities" => ["text", "image"]
               },
               %{
                 "id" => "vllm-shape-model",
                 "object" => "model",
                 "max_model_len" => 16_384
               },
               %{
                 "id" => "MiniMax-VL",
                 "object" => "model",
                 "owned_by" => "minimax",
                 "input_modalities" => ["text", "image"]
               },
               %{
                 "id" => "pegasus-per-model-test",
                 "object" => "model",
                 # A recognized limit field, so the discovery cache holds an
                 # answer for a name that is *also* a static entry with its
                 # own `context-limit` (32000, in test/data/config.toml).
                 # The static value must win the resolution — see the
                 # "static `context-limit` wins over the discovery cache"
                 # test below.
                 "max_model_len" => 65_536,
                 "architecture" => %{"input_modalities" => ["text", "image", "file"]}
               },
               %{
                 "id" => "pegasus-static-audio",
                 "object" => "model",
                 "input_modalities" => ["text", "image"]
               },
               %{
                 # A published modality list that does not name "image":
                 # the provider *declares* text-only input, which is a
                 # different answer from the `id`-only entries above.
                 "id" => "pegasus-text-only",
                 "object" => "model",
                 "input_modalities" => ["text"]
               }
             ]
           }
         }}
      else
        if String.contains?(url, "other-auto") do
          {:ok, %{status: 200, body: %{"data" => [%{"id" => "other-auto-model"}]}}}
        else
          {:error, :nxdomain}
        end
      end
    end)

    # Kick a scan and wait for the broadcast so the cache is
    # populated before the test body runs.
    ModelsTestHelpers.await_models_refresh()

    # Mimic's `:DOWN` handler clears the stub map for the test pid
    # once it exits *unless* `verify_on_exit!` is set — which we
    # deliberately do NOT register here, because we use `stub` only
    # (no `expect` to verify). That cleanup is what prevents the
    # global stub from leaking into subsequent tests that share the
    # `Nest.Models` singleton GenServer.

    :ok
  end

  describe "merged model list (regression for [providers.minimax])" do
    test "registers names whose entries have no recognized limit field" do
      # Names returned via auto-discovery only (not in static config)
      # show up under the auto-models provider.
      models = Models.list()
      names = models |> Enum.filter(&(&1["provider"] == "pegasus")) |> Enum.map(& &1["name"])

      assert "MiniMax-M3" in names
      # `MiniMax-M2.5` is also defined statically under `model-studio` in
      # `test/data/config.toml`, so it is a *second* catalog entry, not a
      # replacement for pegasus's — see the cross-provider test below.
    end

    test "a name served by two providers is two entries, each with its own provider" do
      # `MiniMax-M2.5` is statically defined under `model-studio` AND returned
      # by the auto-discovery stub for `pegasus`. A model's identity is the
      # `{provider, name}` pair, so the catalog carries both: collapsing them
      # let one provider's copy stand in for the other's, which is how a
      # provider added later "did nothing" when its models were already served
      # under another name.
      pairs =
        Models.list()
        |> Enum.filter(&(&1["name"] == "MiniMax-M2.5"))
        |> Enum.map(&{&1["provider"], &1["context_limit"]})
        |> Enum.sort()

      # Each entry keeps its own answer: model-studio's static entry sets no
      # limit, pegasus's discovery hit takes its provider default.
      assert pairs == [{"model-studio", nil}, {"pegasus", 512_000}]
    end

    test "static config wins over auto-discovery for the same provider and name" do
      # Precedence is per provider: `pegasus-per-model-test` is a static entry
      # under the scanned `pegasus` provider, so its `context-limit` is
      # authoritative and the discovery answer is only a fallback. Across
      # providers there is no precedence to apply — those are two models.
      per_model =
        Enum.find(Models.list(), fn m ->
          m["name"] == "pegasus-per-model-test" and m["provider"] == "pegasus"
        end)

      assert per_model["context_limit"] == 32_000
    end

    test "Models.context_limit/2 returns nil for entries with no recognized limit field" do
      assert Models.context_limit("pegasus", "MiniMax-M3") == nil
    end

    test "Models.context_limit/2 caches the vLLM-extracted limit when a recognized field is present" do
      assert Models.context_limit("pegasus", "vllm-shape-model") == {:vllm, 16_384}
    end

    test "Models.list/0 surfaces the provider-level default for entries with no per-model limit and no cache hit" do
      # `pegasus` in `test/data/config.toml` has
      # `default-context-limit = 512000` (and the per-model entries
      # `pegasus-per-model-test` and `pegasus-default-only` are also
      # defined). For an auto-discovered entry with no recognized
      # limit field, the effective `context_limit` in `Models.list/0`
      # is the provider default.
      mm3 = Enum.find(Models.list(), fn m -> m["name"] == "MiniMax-M3" end)
      assert mm3["provider"] == "pegasus"
      assert mm3["context_limit"] == 512_000
    end

    test "static per-model `context-limit` wins over the discovery cache" do
      # `pegasus-per-model-test` is a static-config entry with
      # `context-limit = 32000`. The provider's scan also reports
      # `max_model_len = 65536` for that same name, and `pegasus` has
      # `default-context-limit = 512000`. The per-model static value outranks
      # both, so this pins the top of the chain — static > discovery cache — and
      # the provider default is the floor the sibling test above pins, where a
      # model with no static entry takes 512000.
      assert Models.context_limit("pegasus", "pegasus-per-model-test") == {:vllm, 65_536}

      per_model = Enum.find(Models.list(), fn m -> m["name"] == "pegasus-per-model-test" end)
      assert per_model["provider"] == "pegasus"
      assert per_model["context_limit"] == 32_000
    end
  end

  describe "multi_modal discovery" do
    test "emits a detected multi_modal for an auto-discovered model" do
      # `MiniMax-VL` reports image input and no context limit. The
      # capability must survive the scan — the limits pass keeps one
      # entry per model.
      vl = Enum.find(Models.list(), fn m -> m["name"] == "MiniMax-VL" end)

      assert vl["provider"] == "pegasus"
      assert vl["multi_modal"] == %{"input" => ["image"]}
    end

    test "keeps a declared text-only answer apart from an unknown one" do
      # `pegasus-text-only` publishes a modality list that does not name
      # "image": the provider is declaring text-only input, which the
      # catalog must carry as `%{"input" => []}` — not as the `nil` that
      # means "no modality metadata at all". `MiniMax-M3` (an `id`-only
      # entry) is the unknown case; the two refusals `file-read` gives
      # are different, so the two values must not collapse.
      text_only = Enum.find(Models.list(), fn m -> m["name"] == "pegasus-text-only" end)
      unknown = Enum.find(Models.list(), fn m -> m["name"] == "MiniMax-M3" end)

      assert text_only["provider"] == "pegasus"
      assert text_only["multi_modal"] == %{"input" => []}

      assert unknown["provider"] == "pegasus"
      assert unknown["multi_modal"] == nil
    end

    test "fills in a static nil multi_modal from the same provider's scan" do
      # `pegasus-per-model-test` is a static entry under the scanned
      # `pegasus` provider with no `multi-modal`; the provider reports
      # image input for it.
      model = Enum.find(Models.list(), fn m -> m["name"] == "pegasus-per-model-test" end)

      assert model["provider"] == "pegasus"
      assert model["multi_modal"] == %{"input" => ["image"]}
    end

    test "does not fill in from a same-named model found under another provider" do
      # `MiniMax-M2.5` is a static entry under the unscanned `model-studio`
      # with no `multi-modal`, while the `pegasus` scan reports an
      # image-capable model of the same name. The fill-in is keyed on the
      # {provider, name} pair — as the context-limit cache is — so another
      # provider's capability must not land on this entry.
      model =
        Enum.find(Models.list(), fn m ->
          m["name"] == "MiniMax-M2.5" and m["provider"] == "model-studio"
        end)

      assert model["multi_modal"] == nil
    end

    test "a static multi_modal is never overwritten by a differing discovery answer" do
      # Inject a static `pegasus-static-audio` whose `multi-modal` uses
      # a vocabulary the provider's answer ("image") does not match.
      # The setup's scan has already cached that provider's answer for
      # this name; the static value must be emitted verbatim rather
      # than replaced by the detected one.
      # allowlist: fixture — the read half of the :sys.replace_state pair
      previous = :sys.get_state(Models, 1_000).static_config

      static_model = %Nest.DotConfig.Model{
        name: "pegasus-static-audio",
        provider_name: "pegasus",
        multi_modal: %{"input" => ["audio"]}
      }

      replace_state(
        Models,
        fn state ->
          static_config = %{
            previous
            | models: Map.put(previous.models, {"pegasus", "pegasus-static-audio"}, static_model)
          }

          %{state | static_config: static_config}
        end
      )

      on_exit(fn ->
        replace_state(Models, fn state -> %{state | static_config: previous} end)
      end)

      model = Enum.find(Models.list(), fn m -> m["name"] == "pegasus-static-audio" end)

      assert model["provider"] == "pegasus"
      # The provider answered `["text", "image"]`; static config said
      # `audio`, and static config wins.
      assert model["multi_modal"] == %{"input" => ["audio"]}
    end
  end

  describe "single /models request per provider (regression: duplicate GET)" do
    test "a scan costs one request per provider, not one per scan" do
      # The setup's scan covered `pegasus`, the config's only auto-models
      # provider; consume that request so what is left is this test's own.
      assert_received {:models_req_get, _}

      # A second auto-models provider, so "one request per provider" is
      # distinguishable from "one request per scan". It is injected here
      # rather than added to `test/data/config.toml` so that no other test
      # file's scan grows a provider whose `/models` URL it does not stub.
      inject_auto_provider("other-auto", "http://other-auto.local/v1")
      ModelsTestHelpers.await_models_refresh()

      assert_receive {:models_req_get, first}, 1_000
      assert_receive {:models_req_get, second}, 1_000
      refute_received {:models_req_get, _}

      # One request each, and only one: pre-fix `query_provider/1` called
      # `ChatModel.list_models/1` *and* `list_models_with_limits/1`, each
      # fetching the same `/models` URL, so this scan would have left four.
      assert Enum.sort([first, second]) == [
               "http://other-auto.local/v1/models",
               "http://pegasus-probe.local/olla/models"
             ]
    end
  end

  # Add an auto-models provider to the running singleton's static config,
  # restoring the previous snapshot afterwards. The setup's `Req.get` stub answers
  # a URL containing `pegasus` or `other-auto`; anything else — including a
  # provider injected here under another name — errors, which is how a test gets
  # a provider whose fetch fails. Returns the config it installed, for a caller
  # that has to make a scan re-read it (`Models.rescan/0` loads `config.toml`
  # again).
  defp inject_auto_provider(name, base_url) do
    # allowlist: fixture — the read half of the :sys.replace_state pair
    previous = :sys.get_state(Models, 1_000).static_config

    provider = %Nest.DotConfig.Provider{
      name: name,
      base_url: base_url,
      api_key: "test",
      protocol: "openai",
      auto_models: true,
      tags: [],
      models: []
    }

    static_config = %{
      previous
      | providers: Map.put(previous.providers, name, provider)
    }

    replace_state(Models, fn state -> %{state | static_config: static_config} end)

    on_exit(fn ->
      replace_state(Models, fn state -> %{state | static_config: previous} end)
    end)

    static_config
  end

  describe "one frame per scan" do
    test "a two-provider scan reaches a subscriber as one frame carrying both" do
      # Two auto-models providers, so "one frame per scan" is distinguishable
      # from "one frame because there was only one provider". `rescan/0`
      # re-reads `config.toml`, so the injected provider has to come back from
      # that read — and it returns the scan id, which is what makes the
      # terminal event below unambiguous (the setup's own scan left one in this
      # process's mailbox).
      config = inject_auto_provider("other-auto", "http://other-auto.local/v1")
      Nest.DotConfig |> stub(:load, fn -> {:ok, config} end)

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")
      scan_id = Models.rescan()

      assert_receive {:models_updated, payload}, 1_000

      # The one frame is the whole catalog, not one provider's share: both
      # providers' answers are in it, and it is the list `list/0` returns.
      assert Enum.any?(payload, &(&1["name"] == "MiniMax-M3"))
      assert Enum.any?(payload, &(&1["name"] == "other-auto-model"))
      assert payload == Models.list()

      assert_receive {:models_scan_complete, %{scan_id: ^scan_id, models: ^payload}}, 1_000

      # One scan, one frame. A per-provider broadcast leaves the second
      # provider's frame in this mailbox: both are sent by the same process
      # before the terminal event, so the order above already settled it.
      refute_receive {:models_updated, _}, 0

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end
  end

  describe "scan completion broadcast" do
    test "a scan emits its terminal {:models_scan_complete, _} exactly once after models_updated" do
      Phoenix.PubSub.subscribe(Nest.PubSub, "models")

      # `rescan/0` returns the id of the scan that covers this request,
      # so the terminal event can be matched to *this* scan even if the
      # setup's own completion is still sitting in the mailbox.
      scan_id = Models.rescan()

      assert_receive {:models_updated, _payload}, 500

      # `pending: []` says every provider settled; `failed: []` says none of them
      # settled by failing. Together they are the only completion that claims
      # the payload is the whole catalog.
      assert_receive {:models_scan_complete,
                      %{scan_id: ^scan_id, models: models, pending: [], failed: []}},
                     500

      assert is_integer(scan_id)
      assert Enum.any?(models, &(&1["name"] == "MiniMax-M3"))

      # Exactly one terminal event per scan.
      refute_receive {:models_scan_complete, %{scan_id: ^scan_id}}, 0

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end

    test "names a provider whose /models fetch failed, and only that one" do
      # A provider that is *down* is not a provider with no models. Its fetch
      # errors, `drop_provider/2` clears what it used to contribute, and its
      # models vanish from the catalog — so without `failed` this completion is
      # indistinguishable from a clean one and the only trace is a server log
      # line. The provider here is injected rather than added to
      # `test/data/config.toml`, whose URLs every other test file's scan would
      # then have to stub.
      config = inject_auto_provider("dead-auto", "http://dead-auto.local/v1")
      Nest.DotConfig |> stub(:load, fn -> {:ok, config} end)

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")

      log =
        capture_log(fn ->
          scan_id = Models.rescan()

          # Pinned to this scan's id: the setup's own completion may still be in
          # this mailbox, and `assert_receive` skips what does not match.
          assert_receive {:models_scan_complete, %{scan_id: ^scan_id} = event}, 500

          # Every provider settled, and one of them settled by failing: an empty
          # `pending` beside a non-empty `failed` is a catalog missing a provider.
          assert event.pending == []
          assert event.failed == ["dead-auto"]
        end)

      # The event reports the failure; the log still records why.
      assert log =~ "provider dead-auto failed"

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end

    test "the deadline's completion names what the scan is missing" do
      # The deadline path is where the payload cannot speak for itself: it
      # carries whatever had arrived, which is indistinguishable from a complete
      # catalog. So the event names the providers still outstanding, and this is
      # the assertion that it does — otherwise the client clears its spinner and
      # re-enables the button as if the scan had learned everything.
      #
      # The scan here is missing providers in both ways at once — two that never
      # answered and one whose fetch errored — because the two lists are
      # independent and both have to survive to the event.
      #
      # Driven through `handle_info/2` with a hand-built scan, the way
      # `Nest.ModelsRescanTest` drives the rest of the state machine: the live
      # scan's deadline is a wall-clock timer, and what is under test is the
      # event, not how long a scan takes. `announce_complete/4` runs in this
      # process, so the broadcast lands in this process's own mailbox — which is
      # why no timeout is needed below: it is already there.
      scan = %{
        id: 987_654_321,
        pending: MapSet.new(["stuck-b", "stuck-a"]),
        failed: MapSet.new(["dead-a"]),
        auto_models: %{},
        context_limits: %{},
        timer: nil,
        deadline_fired: false
      }

      state = %{
        static_config: %{models: %{}, providers: %{}},
        auto_models: %{},
        context_limits: %{},
        scan: scan,
        last_scan_id: nil
      }

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")

      assert {:noreply, next} = Models.handle_info(:models_scan_deadline, state)

      # The scan stays alive for late answers; only its completion is spent.
      assert next.scan.deadline_fired

      # Sorted, so the client's message lists the same order every time.
      assert_receive {:models_scan_complete,
                      %{
                        scan_id: 987_654_321,
                        models: [],
                        pending: ["stuck-a", "stuck-b"],
                        failed: ["dead-a"]
                      }}

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end
  end

  describe "reload_static/0" do
    test "re-reads ~/.config/nest/config.toml" do
      # The default `Models.refresh/0` keeps the static config
      # captured at `init/1`. The new `Models.reload_static/0`
      # re-reads from disk — so a user adding a new
      # `[providers.<n>]` entry to `config.toml` sees it in
      # `Models.list/0` without restarting the app.
      #
      # The setup above already populated `state.static_config`
      # with the real `test/data/config.toml` (via init +
      # `Models.refresh/0`). We stub `DotConfig.load/0` here so
      # a synthetic model appears only after a reload — the
      # pre-reload `Models.list/0` should NOT have it.

      # Snapshot the current static config (loaded from the
      # real `test/data/config.toml` by `init/1` + the
      # setup's `Models.refresh/0`). We use this after the
      # test to restore the canonical state for any
      # subsequent tests in the file.
      # allowlist: fixture — the read half of the :sys.replace_state pair
      pre_reload_static =
        :sys.get_state(Models, 1_000)
        |> Map.fetch!(:static_config)

      # Stub `DotConfig.load/0` for this test only. The call
      # returns a config with the canonical test `pegasus`
      # provider (so auto-discovery continues to produce the
      # regression-test names) plus one extra static model
      # entry that proves the reload actually re-read the
      # file.
      Nest.DotConfig
      |> stub(:load, fn ->
        pegasus = %Nest.DotConfig.Provider{
          name: "pegasus",
          auto_models: true,
          base_url: "http://pegasus.local",
          api_key: "test",
          default_context_limit: 512_000
        }

        reload_model = %Nest.DotConfig.Model{
          name: "reload-only-model",
          provider_name: "synthetic",
          context_limit: 8000
        }

        {:ok,
         %{
           providers: %{"pegasus" => pegasus},
           models: %{{"synthetic", "reload-only-model"} => reload_model}
         }}
      end)

      Models.reload_static()

      names = Models.list() |> Enum.map(& &1["name"])
      # Reloaded static-only entry:
      assert "reload-only-model" in names
      # Auto-discovered entry from pegasus (the `Req.get`
      # stub from setup supplies these names):
      assert "MiniMax-M3" in names

      # Restore the snapshot taken before this test so the
      # next test sees the canonical catalog (the reload
      # stub above wiped the real `static_config`).
      replace_state(Models, fn state ->
        %{state | static_config: pre_reload_static}
      end)
    end

    test "plain refresh/0 keeps the previously-captured static_config snapshot" do
      # `Models.refresh/0` (no opts) does not reload static config.
      # If a user adds a new `[providers.<n>]` block to
      # `config.toml` and calls `Models.refresh()` without opts,
      # the new provider stays invisible until app restart (or
      # until they call `reload_static/0` explicitly).

      # Stub `DotConfig.load/0` to return a synthetic config.
      # Even though our stub fires, the refresh-without-reload
      # path must NOT call it (it doesn't reload from disk).
      Nest.DotConfig
      |> stub(:load, fn ->
        {:ok,
         %{
           providers: %{},
           models: %{
             "should-not-appear" => %Nest.DotConfig.Model{
               name: "should-not-appear",
               provider_name: "never",
               context_limit: 1
             }
           }
         }}
      end)

      Models.refresh()
      ModelsTestHelpers.await_models_refresh()

      names = Models.list() |> Enum.map(& &1["name"])
      refute "should-not-appear" in names
    end

    test "keeps the previous static_config snapshot when DotConfig.load/0 returns an error" do
      # Malformed TOML should not wipe the model catalog. The
      # GenServer logs and discards the error; the prior
      # `state.static_config` survives.
      #
      # The reload error fires a `Logger.error` from
      # `Models.handle_call(:reload_static, ...)` — capture
      # it and assert it's the expected error path, not noise.
      current = Models.list()
      current_names = Enum.map(current, & &1["name"])

      Nest.DotConfig
      |> stub(:load, fn -> {:error, :parse_failed} end)

      log =
        capture_log(fn ->
          Models.reload_static()

          assert Enum.map(Models.list(), & &1["name"]) == current_names
        end)

      assert log =~ "Failed to reload static config"
    end
  end
end
