defmodule Nest.Models.MultiModalTest do
  @moduledoc """
  The three-valued multi-modal vocabulary, and the gate that decides
  whether a model is handed to `Nest.LLM.MultimodalProbe`.

  `resolve/4` takes the probe as an argument, so the gate is pinned
  without an HTTP call. The seam the two changes are joined at --
  `resolve/3` calling the *real* `Nest.LLM.MultimodalProbe.probe/2` --
  is exercised too, with `Req` stubbed, so nothing there is faked.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Mimic

  alias Nest.DotConfig
  alias Nest.LLM.MultimodalCache
  alias Nest.LLM.MultimodalProbe
  alias Nest.Models.MultiModal

  setup :verify_on_exit!

  # `resolve/3` consults the probe cache on every miss, and stores what the
  # probe settles on. These tests are about the gate and the probe, not about
  # the file: without these stubs a run would read and write the real cache
  # file, and one run's verdict would answer the next run's probe. The cache
  # itself is pinned in `test/nest/llm/multimodal_cache_test.exs`, and each
  # test below that expects a verdict to be stored says so explicitly.
  setup do
    Mimic.stub(MultimodalCache, :get, fn _provider, _name -> nil end)
    Mimic.stub(MultimodalCache, :put, fn _provider, _name, _verdict -> :ok end)
    :ok
  end

  @image %{"input" => ["image"]}
  @text_only %{"input" => []}

  # Exactly right about all three graded facts for the probe's image A and
  # image B respectively, and different from each other. The ground truth is
  # documented in `Nest.LLM.MultimodalProbe`, and the probe's own tests pin
  # the payloads.
  @answer_a "The largest object is a green circle, and the smallest objects are red."
  @answer_b "The largest object is a yellow triangle, and the smallest objects are blue."

  # A provider configured well enough for the probe to build a request: a
  # base URL it can speak, an OpenAI protocol, a literal key, and the opt-in.
  defp opted_in(overrides \\ []) do
    struct!(
      %DotConfig.Provider{
        name: "p",
        base_url: "http://provider.test",
        api_key: "sk-test-key",
        protocol: "openai",
        first_byte_timeout_seconds: 30,
        probe_multimodal: true
      },
      overrides
    )
  end

  defp openai_answer(text) do
    {:ok, %{status: 200, body: %{"choices" => [%{"message" => %{"content" => text}}]}}}
  end

  describe "resolve/4 metadata gate" do
    test "maps each probe answer onto the vocabulary when the provider opted in" do
      provider = %DotConfig.Provider{name: "p", probe_multimodal: true}

      assert MultiModal.resolve(provider, "m", nil, fn _p, _n -> :positive end) == @image
      assert MultiModal.resolve(provider, "m", nil, fn _p, _n -> :negative end) == @text_only
      assert MultiModal.resolve(provider, "m", nil, fn _p, _n -> :unknown end) == nil
    end

    test "hands the probe the provider and the model name" do
      provider = %DotConfig.Provider{name: "p", probe_multimodal: true}
      parent = self()

      probe = fn p, n ->
        send(parent, {:probed, p, n})
        :positive
      end

      assert MultiModal.resolve(provider, "some-model", nil, probe) == @image
      assert_received {:probed, ^provider, "some-model"}
    end
  end

  describe "resolve/3 (the seam onto the real probe)" do
    test "keeps a definite metadata answer, with no probe in reach" do
      Mimic.stub(Req, :post, fn _url, _opts ->
        flunk("a definite metadata answer must never be probed")
      end)

      # The opted-in provider is the interesting case: the probe gate is
      # `detected == nil` as well as `probe_multimodal: true`, so a definite
      # answer is kept without the probe being consulted at all.
      assert MultiModal.resolve(opted_in(), "m", @image) == @image
      assert MultiModal.resolve(%DotConfig.Provider{name: "p"}, "m", @text_only) == @text_only
    end

    test "an unknown model on a provider that did not opt in is never probed" do
      Mimic.stub(Req, :post, fn _url, _opts ->
        flunk("the probe must not run for a provider that did not opt in")
      end)

      assert MultiModal.resolve(%DotConfig.Provider{name: "p"}, "m", nil) == nil
    end

    test "an unknown model on an opted-in provider is resolved by the real probe" do
      # `resolve/3` calls `Nest.LLM.MultimodalProbe.probe/2` itself here, so
      # this is the only test that drives the two changes joined. The probe
      # sends image A first and image B second (its own tests pin that by
      # sha256), so each answer below is exactly right for the image it is
      # sent with -- and the two differ, which is what makes the verdict
      # perception rather than a guess.
      Mimic.expect(Req, :post, 1, fn _url, _opts -> openai_answer(@answer_a) end)
      Mimic.expect(Req, :post, 1, fn _url, _opts -> openai_answer(@answer_b) end)

      # The verdict the probe settles on is what the cache is handed, once.
      Mimic.expect(MultimodalCache, :put, 1, fn _provider, "unknown-model", :positive -> :ok end)

      assert MultiModal.resolve(opted_in(), "unknown-model", nil) == @image
    end

    test "a probe that settles nothing is not cached" do
      # A transport error is `:unknown`: not a finding, and storing it would
      # leave the model looking unprobed for a week. The rejected `put/3`
      # (verified on exit) is the assertion that the cache never sees it.
      Mimic.reject(MultimodalCache, :put, 3)
      Mimic.expect(Req, :post, 1, fn _url, _opts -> {:error, :timeout} end)

      assert MultiModal.resolve(opted_in(), "unreachable-model", nil) == nil
    end

    test "a cached verdict answers without any request at all" do
      # The whole point of the cache: a hit costs nothing. The rejected
      # `Req.post/2` (verified on exit) is the assertion of that.
      Mimic.reject(Req, :post, 2)

      Mimic.stub(MultimodalCache, :get, fn %DotConfig.Provider{name: "p"}, name ->
        if name == "cached-image", do: :positive, else: :negative
      end)

      assert MultiModal.resolve(opted_in(), "cached-image", nil) == @image
      assert MultiModal.resolve(opted_in(), "cached-text", nil) == @text_only
    end
  end

  describe "probe/3 (a verdict bounded by the scan's deadline)" do
    test "a probe that exits for a reason that is not a raise is unknown, and says so" do
      # `bounded/2` reports the two ways of ending early differently: running
      # out of budget is the expected path and is silent, while a task that
      # *died* is a bug and warns. `describe_crash/1` has a clause per shape of
      # reason, and the rest of the suite only ever produces the raise shape
      # (`{exception, stacktrace}`) — so this pins the other one: a bare exit
      # reason, which is inspected rather than unwrapped, and the wording that
      # clause produces.
      stub(MultimodalProbe, :probe, fn _provider, _name -> exit(:boom) end)

      deadline = System.monotonic_time(:millisecond) + 1_000

      {verdict, log} = with_log(fn -> MultiModal.probe(opted_in(), "m", deadline) end)

      assert verdict == :unknown

      # Inclusion only: `capture_log` is not process-scoped, so an absence
      # assertion here could be tripped by any other test's output.
      assert log =~ "Model probe crashed: :boom"
    end
  end

  describe "effective/2" do
    test "keeps a static multi-modal verbatim, whatever discovery found" do
      static = %{"input" => ["image", "file"]}
      model = %DotConfig.Model{name: "m", provider_name: "p", multi_modal: static}

      auto = %{
        {"p", "m"} => %DotConfig.Model{name: "m", provider_name: "p", multi_modal: @text_only}
      }

      assert MultiModal.effective(model, auto) == static
    end

    test "fills in from the auto entry for the same provider, keeping negative apart from unknown" do
      model = %DotConfig.Model{name: "m", provider_name: "p"}

      for detected <- [@text_only, nil] do
        auto = %{
          {"p", "m"} => %DotConfig.Model{name: "m", provider_name: "p", multi_modal: detected}
        }

        assert MultiModal.effective(model, auto) == detected
      end
    end

    test "does not take a capability from a same-named model under another provider" do
      model = %DotConfig.Model{name: "m", provider_name: "p"}

      auto = %{
        {"other", "m"} => %DotConfig.Model{name: "m", provider_name: "other", multi_modal: @image}
      }

      assert MultiModal.effective(model, auto) == nil
    end

    test "returns nil when discovery has no entry for the model" do
      model = %DotConfig.Model{name: "m", provider_name: "p"}

      assert MultiModal.effective(model, %{}) == nil
    end
  end

  describe "input_support/3 (the verdict both readers use)" do
    test "answers from the merged catalog for the provider and name it is asked about" do
      stub_catalog([
        %{"name" => "vision-model", "provider" => "a", "multi_modal" => @image},
        %{"name" => "text-model", "provider" => "a", "multi_modal" => @text_only},
        %{"name" => "unknown-model", "provider" => "a", "multi_modal" => nil}
      ])

      assert MultiModal.input_support("a", "vision-model", :image) == :supported
      assert MultiModal.input_support("a", "text-model", :image) == :unsupported
      assert MultiModal.input_support("a", "unknown-model", :image) == :unknown

      # A pair no entry has is unknown: another provider's same-named model is
      # not evidence about this one, and neither is a missing half of the pair.
      assert MultiModal.input_support("b", "vision-model", :image) == :unknown
      assert MultiModal.input_support(nil, "vision-model", :image) == :unknown
      assert MultiModal.input_support("a", nil, :image) == :unknown
      assert MultiModal.input_support("", "vision-model", :image) == :unknown
      assert MultiModal.input_support("a", "", :image) == :unknown
    end

    test "answers unknown when the catalog cannot be asked" do
      # The two readers run where a crash is not an option — prompt composition
      # in `Agent.init/1` and the compaction path, and a `file-read` tool call —
      # so a catalog that is down is "nothing declares this", not an exit.
      Mimic.stub(Nest.Models, :list, fn -> exit(:timeout) end)

      assert MultiModal.input_support("a", "m", :image) == :unknown
    end

    test "does not answer for a model name another provider serves" do
      # The whole point of the pair: two providers may disagree about one name,
      # and a capability claim from the other one is not about this endpoint.
      stub_catalog([
        %{"name" => "shared-name", "provider" => "images", "multi_modal" => @image},
        %{"name" => "shared-name", "provider" => "text-only", "multi_modal" => @text_only}
      ])

      assert MultiModal.input_support("images", "shared-name", :image) == :supported
      assert MultiModal.input_support("text-only", "shared-name", :image) == :unsupported
    end
  end

  defp stub_catalog(models), do: Mimic.stub(Nest.Models, :list, fn -> models end)
end
