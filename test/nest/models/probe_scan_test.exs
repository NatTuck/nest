defmodule Nest.Models.ProbeScanTest do
  @moduledoc """
  The scan's probing path: probes run concurrently, they share one scan-wide
  deadline, and a provider's `/models` body decides which models cost a probe
  at all.

  `Nest.Models` is a singleton GenServer shared across the whole suite, so this
  module is `async: false` for the same reason `Nest.ModelsTest` is: it
  replaces that GenServer's static config and stubs global seams (`Req`,
  `DotConfig`, `MultimodalCache`).

  Every assertion here is an event the code produces, never a measurement of
  how long something took. Nothing sleeps, and no stub waits on the test: a
  parked request answers on its own timer, so a failing assertion can never
  leave a probe blocked past the test.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Mimic

  alias Nest.DotConfig
  alias Nest.LLM.MultimodalCache
  alias Nest.Models
  alias Nest.Models.MultiModal
  alias Nest.Test.ModelsTestHelpers

  setup :set_mimic_global

  @provider_name "probe-scan"

  # Exactly right for the probe's image A and image B, and phrased to satisfy
  # *both* graders the probe has had: the count-and-largest-colour one, and the
  # largest-colour/shape plus smallest-colour one. This test is about *when* a
  # verdict reaches the payload, not about how the verdict is reached, so it
  # must not be the thing that pins the question.
  @answer_a "There are 4 shapes; the largest is a green circle and the smallest are red."
  @answer_b "There are 7 shapes; the largest is a yellow triangle and the smallest are blue."

  # How long a stubbed request parks before answering itself. It only has to
  # outlast the gap between two probes starting, which is microseconds; it is
  # bounded at all so that no request can outlive the test.
  @park_ms 50

  defp openai_answer(text) do
    {:ok, %{status: 200, body: %{"choices" => [%{"message" => %{"content" => text}}]}}}
  end

  defp provider_config do
    %DotConfig.Provider{
      name: @provider_name,
      base_url: "http://probe-scan.local/v1",
      api_key: "sk-test",
      protocol: "openai",
      auto_models: true,
      probe_multimodal: true,
      tags: [],
      models: []
    }
  end

  # A provider that opted into probing, listing `body`'s models. Installed in
  # the running GenServer *and* in what `DotConfig.load/0` returns, so both
  # `refresh/0` and `rescan/0` see it. Restored afterwards.
  defp install_provider(body) do
    # allowlist: fixture - the read half of the :sys.replace_state pair
    previous = :sys.get_state(Models, 1_000).static_config

    config = %{
      previous
      | providers: Map.put(previous.providers, @provider_name, provider_config())
    }

    :sys.replace_state(Models, fn state -> %{state | static_config: config} end, 1_000)
    stub(DotConfig, :load, fn -> {:ok, config} end)

    on_exit(fn ->
      :sys.replace_state(Models, fn state -> %{state | static_config: previous} end, 1_000)
    end)

    stub(Req, :get, fn url, _opts ->
      if String.contains?(url, @provider_name) do
        {:ok, %{status: 200, body: body}}
      else
        {:ok, %{status: 200, body: %{"data" => []}}}
      end
    end)

    # Every model misses the cache, so the probe is the subject of each test
    # here; storing a verdict is incidental.
    stub(MultimodalCache, :get, fn _provider, _name -> nil end)
    stub(MultimodalCache, :put, fn _provider, _name, _verdict -> :ok end)
  end

  # A `/models` body for `ids`, each with no modality field: the shape that
  # costs a probe.
  defp listing(ids) do
    %{"data" => Enum.map(ids, &%{"id" => &1, "object" => "model"})}
  end

  defp model_named(name) do
    Enum.find(Models.list(), &(&1["name"] == name and &1["provider"] == @provider_name))
  end

  describe "probing concurrency" do
    test "two models are in flight at the same time" do
      install_provider(listing(["m1", "m2"]))

      test = self()

      # An atomics counter of requests currently parked. A request increments
      # it on entry and decrements it on exit, so the counter reaches 2 only if
      # two requests overlap in time -- and `{:in_flight, 2}` is reported the
      # moment it does.
      #
      # This is what makes the test a proof rather than a coincidence: with
      # probes serialized, the first request is always back below 1 before the
      # second enters, so the counter never reaches 2 and this message is never
      # sent. No timing assumption is involved.
      in_flight = :counters.new(1, [:atomics])

      stub(Req, :post, fn _url, _opts ->
        :counters.add(in_flight, 1, 1)

        if :counters.get(in_flight, 1) >= 2 do
          send(test, :two_probes_in_flight)
        end

        receive do
          :never -> :unreachable
        after
          @park_ms -> :counters.sub(in_flight, 1, 1)
        end

        openai_answer(@answer_a)
      end)

      Models.refresh()

      assert_receive :two_probes_in_flight, 1_000
      ModelsTestHelpers.await_models_refresh(1_000)
    end
  end

  describe "the scan's terminal broadcast" do
    test "carries the probed model's modality, because no probe is still pending" do
      install_provider(listing(["m1"]))

      # One model, so its two requests are unambiguous: A first, then B. That
      # is a `:positive`, and it must already be in the payload the scan calls
      # complete. Before the probe budget existed this model was still
      # `multi_modal: nil` here and only gained its capability in a later
      # broadcast.
      requests = :counters.new(1, [:atomics])

      stub(Req, :post, fn _url, _opts ->
        :counters.add(requests, 1, 1)

        if :counters.get(requests, 1) == 1 do
          openai_answer(@answer_a)
        else
          openai_answer(@answer_b)
        end
      end)

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")
      scan_id = Models.rescan()

      assert_receive {:models_scan_complete, %{scan_id: ^scan_id, models: models}}, 1_000

      model = Enum.find(models, &(&1["name"] == "m1" and &1["provider"] == @provider_name))

      assert model, "the completion payload is missing the probed model"
      assert model["multi_modal"] == %{"input" => ["image"]}

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end
  end

  describe "the probe deadline's margin before the scan deadline" do
    # A tiny budget so the window elapses in about 150 ms instead of half a
    # minute: the scan's own timer is `fetch + probe` (260 ms), and the probes
    # are given `fetch + probe - slack` (140 ms).
    #
    # These are VM-wide mutations of the application environment. That is safe
    # here only because this module is `async: false`, so no other test can
    # observe them; `on_exit` puts the production values back.
    setup do
      Application.put_env(:nest, :models_fetch_deadline_ms, 20)
      Application.put_env(:nest, :models_probe_budget_ms, 240)
      Application.put_env(:nest, :models_probe_slack_ms, 120)

      on_exit(fn ->
        Application.delete_env(:nest, :models_fetch_deadline_ms)
        Application.delete_env(:nest, :models_probe_budget_ms)
        Application.delete_env(:nest, :models_probe_slack_ms)
      end)
    end

    test "the probe deadline precedes the scan deadline, so a probe cut off there is reported" do
      install_provider(listing(["m1"]))

      # The probe's two requests park 100 ms each, so it cannot settle before
      # 200 ms: *past* the probes' 140 ms window but comfortably *inside* the
      # scan's own 260 ms timer. That is the band the margin exists for. With
      # the margin gone the probe deadline equals the scan deadline, this probe
      # answers at ~200 ms, and the model comes back `:positive` — so
      # `multi_modal == nil` below is a real discriminator, not a timing
      # measurement: the 100 ms is a floor the stub cannot answer under.
      #
      # Both requests answer *correctly* (A first, then B) so the only thing
      # that can make this model unknown is the deadline: a wrong answer here
      # would make the test pass for the wrong reason.
      #
      # Each park is bounded by the stub, so no request outlives the test.
      requests = :counters.new(1, [:atomics])

      stub(Req, :post, fn _url, _opts ->
        :counters.add(requests, 1, 1)
        answer = if :counters.get(requests, 1) == 1, do: @answer_a, else: @answer_b

        receive do
          :never -> :unreachable
        after
          100 -> openai_answer(answer)
        end
      end)

      Phoenix.PubSub.subscribe(Nest.PubSub, "models")
      scan_id = Models.rescan()

      assert_receive {:models_scan_complete, %{scan_id: ^scan_id, models: models}}, 1_000

      model = Enum.find(models, &(&1["name"] == "m1" and &1["provider"] == @provider_name))

      assert model, "a probe that ran out of window dropped the model itself"
      assert model["multi_modal"] == nil

      Phoenix.PubSub.unsubscribe(Nest.PubSub, "models")
    end
  end

  describe "a probe that cannot answer" do
    test "a spent budget resolves to unknown without spending a request" do
      # A deadline already in the past is a scan whose budget is gone. Firing a
      # request that has no time to answer can only waste it, so none is sent.
      # The rejected `Req.post/2` and `MultimodalCache.put/3` are that
      # assertion; `:unknown` is not a finding, so nothing is stored either.
      Mimic.reject(Req, :post, 2)
      Mimic.reject(MultimodalCache, :put, 3)
      stub(MultimodalCache, :get, fn _provider, _name -> nil end)

      past = System.monotonic_time(:millisecond) - 1

      assert MultiModal.probe(provider_config(), "m1", past) == :unknown
    end

    test "a probe that outlives its budget is killed and resolves to unknown" do
      # The other half of the budget: a probe that *did* start but cannot
      # finish in time. `bounded/2` must stop waiting at the deadline rather
      # than let the scan overrun it, and must not store anything. A budget of
      # 100 ms against a request that parks for 5 s is the smallest honest
      # version of that; the arrival event proves the request was really sent,
      # so this is not the "never started" case above.
      test = self()

      stub(Req, :post, fn _url, _opts ->
        send(test, :probe_requested)

        receive do
          :never -> :unreachable
        after
          5_000 -> openai_answer(@answer_a)
        end
      end)

      Mimic.reject(MultimodalCache, :put, 3)
      stub(MultimodalCache, :get, fn _provider, _name -> nil end)

      deadline = System.monotonic_time(:millisecond) + 100

      assert MultiModal.probe(provider_config(), "m1", deadline) == :unknown
      assert_received :probe_requested
    end

    test "a dying probe costs one model's modality, not the provider's list" do
      install_provider(listing(["m1", "m2"]))

      # Every probe raises. Each runs inside the unlinked task in
      # `MultiModal.bounded/2`, so the crash is contained: it costs that model
      # its modality and nothing else. The names came from the `/models` body
      # and must survive.
      stub(Req, :post, fn _url, _opts -> raise "probe exploded" end)

      # The warning is logged in `bounded/2` before this scan can report its
      # result, so it is guaranteed to be inside the capture. Presence only:
      # `capture_log` is not process-scoped, so an absence assertion here
      # could be tripped by any other test's output.
      log =
        capture_log(fn ->
          ModelsTestHelpers.await_models_refresh()
        end)

      assert model_named("m1"), "a dying probe dropped the model itself"
      assert model_named("m2")
      assert model_named("m1")["multi_modal"] == nil

      assert log =~ "Model probe crashed"
    end

    test "a raise outside the probe's own task costs one model's modality, not the provider's list" do
      install_provider(listing(["m1", "m2"]))

      # A raise from *inside* `model_entry/3`, here from the cache read that
      # `MultiModal.probe/3` does before it starts a probe. That placement is
      # deliberate: `bounded/2` contains a probe that raises inside its own
      # task, so a raise from the probe itself would never reach this layer.
      # This one does. What it stands for is any bug that raises between the
      # entry and `bounded/2`'s task — anything raising *outside* the
      # containment `bounded/2` provides — and it is what the outer containment
      # exists for: the element runs in an `async_stream_nolink` task, so the
      # caller survives, `zip_input_on_exit` pairs the entry back with the
      # crash, and the pair is rebuilt from the `/models` body's own answer for
      # the name and the thinking levels.
      #
      # The sibling is a cache *hit*, so it needs no request and the two models
      # differ only in which one crashed. Under a *linked* `Task.async_stream/3`
      # this test cannot pass: the link kills the provider's whole query, no
      # result is ever sent, and the scan announces completion over the stale
      # seeded accumulator with both models missing — which is what it did
      # before.
      stub(MultimodalCache, :get, fn
        _provider, "m1" -> raise "probe exploded"
        _provider, _name -> :positive
      end)

      # Neither model reaches the network: one crashed and one was cached. A
      # crash that turned into a retry would show up here.
      Mimic.reject(Req, :post, 2)

      # The warning is logged before this scan can report its result, so it is
      # guaranteed to be inside the capture. Presence only: `capture_log` is not
      # process-scoped, and `async_stream_nolink` also logs the task's own crash
      # report, so an absence assertion here could be tripped by any other
      # test's output.
      log = capture_log(fn -> ModelsTestHelpers.await_models_refresh() end)

      assert model_named("m1"), "a raising probe dropped the model itself"
      assert model_named("m2"), "a raising probe dropped its sibling"
      assert model_named("m1")["multi_modal"] == nil
      assert model_named("m2")["multi_modal"] == %{"input" => ["image"]}

      assert log =~ "the probe for m1 crashed"
    end
  end

  describe "a provider that refuses image input" do
    test "the model is catalogued text-only, not unknown" do
      install_provider(listing(["m1"]))

      # The measured rejection: a gateway with no image-capable endpoint for
      # this model answers 404 with this body. The probe reads it as
      # `:negative` — a *finding*, unlike a transport error — which is the
      # text-only half of the vocabulary. Nothing else in the suite drives that
      # value through a scan into the catalog.
      #
      # One request, not two: the probe stops at the first response that is not
      # a usable answer.
      Mimic.expect(Req, :post, 1, fn _url, _opts ->
        {:ok,
         %{
           status: 404,
           body: %{
             "error" => %{
               "message" => "No endpoints found that support image input",
               "code" => 404
             }
           }
         }}
      end)

      ModelsTestHelpers.await_models_refresh()

      model = model_named("m1")

      assert model, "a rejected probe dropped the model itself"
      assert model["multi_modal"] == %{"input" => []}
    end
  end

  describe "alias entries" do
    test "an alias is not listed and is never probed, while its sibling is" do
      install_provider(%{
        "data" => [
          %{"id" => "real-model"},
          %{"id" => "default-model", "alias" => true}
        ]
      })

      # Record which model each request asks about rather than how many
      # requests there are: how many requests a probe needs is its own
      # business, but *which model* it asks about is the claim under test.
      # The probe runs in a scan task, not this process, so the recorder has to
      # be reachable from both: an `Agent` is that shared cell, and it is read
      # only after the refresh has completed, so no drain loop is needed.
      {:ok, probed} = Agent.start_link(fn -> [] end)

      stub(Req, :post, fn _url, opts ->
        Agent.update(probed, &[opts[:json]["model"] | &1])
        openai_answer(@answer_a)
      end)

      ModelsTestHelpers.await_models_refresh()

      assert model_named("real-model"), "the real model was dropped with the alias"
      refute model_named("default-model"), "the alias was listed as a model"

      asked = Agent.get(probed, & &1)
      assert "real-model" in asked
      refute "default-model" in asked
    end
  end
end
