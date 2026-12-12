defmodule Nest.Models.MultiModal do
  @moduledoc """
  The three-valued multi-modal input vocabulary for a discovered model.

  Image-input support has three states, and the merged catalog keeps
  them distinct because `file-read` refuses a media part differently
  for each:

    * **positive** — `%{"input" => ["image"]}`: the provider says the
      model takes images;
    * **negative** — `%{"input" => []}`: the provider publishes a
      modality list and it does not name `"image"` — a text-only model;
    * **unknown** — `nil`: the provider publishes no modality field we
      recognize.

  `resolve/4` derives that value for one discovered model, and it is the one
  implementation of the gate: `Nest.LLM.Discover` reads the provider's
  `/models` body; a definite answer from it is always kept. Only when the body
  says nothing *and* the provider opted in with `probe-multimodal = true` is
  the model handed to `Nest.LLM.MultimodalProbe`, whose three-valued answer
  maps onto the same vocabulary. That probe is the expensive one — a request
  per model — so its answer is kept in `Nest.LLM.MultimodalCache` and reused
  until it expires or the provider's endpoint changes.

  The probe itself is a *parameter* of `resolve/4` rather than something this
  module reaches for, because a scan has to bound it: every probe of a scan
  shares one absolute deadline (`probe/3`), and the scan passes that bounded
  probe in. `resolve/3` is the same gate with the plain cached probe; it is the
  seam the tests drive the gate through, and production goes through
  `resolve/4`.

  `effective/2` picks between a static `multi-modal` and the
  discovered value for the merged catalog entry: static config is
  authoritative and is never overwritten by a differing discovery
  answer.

  `input_support/3` is the *reader* of that vocabulary for a model the runtime
  knows by its `{provider, name}` pair: it answers the same three states for a
  merged catalog entry, and it is the one place both readers of the answer go
  through — `file-read`'s media gate, which refuses an image on anything but
  `:supported`, and the system prompt's model section, which states the verdict
  to the agent.
  """

  require Logger

  alias Nest.DotConfig.Provider
  alias Nest.LLM.MultimodalCache
  alias Nest.LLM.MultimodalProbe

  @image_input %{"input" => ["image"]}
  @text_only %{"input" => []}

  @doc """
  The multi-modal vocabulary for `name` as discovered from `provider`, with the
  plain cached probe and no deadline.

  `detected` is what the provider's `/models` body said: `nil` when it
  published no recognized modality field. The probe runs only for a
  provider with `probe_multimodal: true` and only while `detected` is
  `nil`.

  Production does not call this. A scan needs a *bounded* probe, so
  `Nest.Models` calls `resolve/4` with `probe/3`'s deadline-bound one. This is
  the same gate with no deadline attached, and it is the seam the tests drive
  that gate through without an HTTP call.
  """
  @spec resolve(Provider.t(), String.t(), map() | nil) :: map() | nil
  def resolve(%Provider{} = provider, name, detected),
    do: resolve(provider, name, detected, &cached_probe/2)

  @typedoc """
  An absolute deadline on the monotonic clock (`System.monotonic_time/1`
  milliseconds), or `:infinity` for "no bound".

  A scan hands every probe the same instant, so a provider's probing as a
  whole stops at the scan's budget rather than each probe getting a fresh
  full allowance.
  """
  @type deadline() :: integer() | :infinity

  @doc """
  The probe verdict for `name` on `provider`, bounded by `deadline`.

  A cached verdict answers for free. A miss probes and stores a definite
  answer. `:unknown` is not a finding and is deliberately not stored, so a
  provider that is momentarily unreachable is probed again next scan instead
  of staying unknown for a week.

  The deadline is enforced here rather than by shortening the probe's own
  HTTP timeouts: a probe is up to *two* requests, and both have to be inside
  the budget, so the whole probe runs in a task that is killed when the
  budget is gone. A probe with no budget left is never started at all — the
  point of the budget is that a scan's completion is truthful, and a request
  fired with no time to answer can only produce `:unknown` after the fact.
  """
  @spec probe(Provider.t(), String.t(), deadline()) :: :positive | :negative | :unknown
  def probe(%Provider{} = provider, name, deadline) when is_binary(name),
    do: cached_probe(provider, name, deadline)

  # A cached verdict answers for free; a miss falls through to the real
  # probe and remembers what it settles on. `:unknown` is not a finding
  # and is deliberately not stored (`MultimodalCache.put/3` ignores it),
  # so a provider that is momentarily unreachable is probed again next
  # scan instead of staying unknown for a week.
  defp cached_probe(provider, name), do: cached_probe(provider, name, :infinity)

  defp cached_probe(provider, name, deadline) do
    case MultimodalCache.get(provider, name) do
      :positive -> :positive
      :negative -> :negative
      nil -> probe_and_cache(provider, name, deadline)
    end
  end

  defp probe_and_cache(provider, name, deadline) do
    case probe_within(provider, name, deadline) do
      :unknown ->
        :unknown

      verdict ->
        MultimodalCache.put(provider, name, verdict)
        verdict
    end
  end

  defp probe_within(provider, name, :infinity), do: MultimodalProbe.probe(provider, name)

  defp probe_within(provider, name, deadline) do
    case remaining_ms(deadline) do
      0 -> :unknown
      remaining -> bounded(fn -> MultimodalProbe.probe(provider, name) end, remaining)
    end
  end

  defp remaining_ms(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Run `fun` for at most `remaining_ms`.
  #
  # `async_nolink` on purpose: a *linked* task would kill this caller when it
  # dies abnormally, and a link's exit cannot be rescued. `MultimodalProbe`
  # documents that it never raises, but a provider's whole model list must not
  # rest on that: unlinked, a probe that dies abnormally costs exactly one
  # model's verdict.
  #
  # The two ways to end early are deliberately not the same outcome. Running
  # out of budget is the expected path — the scan asked for a bound and got
  # it — so it is silent. A task that *died* is a bug, and it warns.
  defp bounded(fun, remaining_ms) do
    task = Task.Supervisor.async_nolink(Nest.Models.TaskSupervisor, fun)

    case Task.yield(task, remaining_ms) do
      {:ok, verdict} ->
        verdict

      {:exit, reason} ->
        Logger.warning("Model probe crashed: #{describe_crash(reason)}")
        :unknown

      nil ->
        Task.shutdown(task, :brutal_kill)
        :unknown
    end
  end

  @doc false
  # The human part of a task exit reason: `{exception, stacktrace}` for a
  # raise. A one-line warning should carry the exception's message, not a
  # whole stacktrace; anything else (an exit reason, a throw) is inspected.
  #
  # Shared by this module's `bounded/2` and by `Nest.Models`, which reports the
  # crashes `bounded/2` cannot contain. One wording, so one event cannot be
  # described two ways.
  @spec describe_crash(term()) :: String.t()
  def describe_crash({%{__exception__: true} = error, _stacktrace}),
    do: Exception.message(error)

  def describe_crash(reason), do: inspect(reason)

  @doc false
  # The probe seam: probing costs a request per model, and its gate is
  # worth testing without the real HTTP call, so the probe is passed in. This
  # is the one implementation of the gate; `resolve/3` supplies the cached
  # probe, and a scan supplies its own deadline-bounded one (`probe/3`).
  @spec resolve(Provider.t(), String.t(), map() | nil, (Provider.t(), String.t() ->
                                                          :positive | :negative | :unknown)) ::
          map() | nil
  def resolve(%Provider{probe_multimodal: true} = provider, name, nil, probe) do
    case probe.(provider, name) do
      :positive -> @image_input
      :negative -> @text_only
      :unknown -> nil
    end
  end

  def resolve(_provider, _name, detected, _probe), do: detected

  @doc """
  The multi-modal vocabulary for a merged catalog entry. An explicit
  static `multi-modal` is authoritative and is never overwritten by a
  differing discovery answer; detection is a fill-in for when static
  config sets nothing.

  When static config has no entry at all, `model` *is* the
  auto-discovered entry and already carries the detected value, so the
  first clause covers it. Otherwise the fill-in is looked up for this
  model's own `{provider, name}` key — the same identity the
  context-limit cache uses — so a same-named model discovered under a
  *different* provider cannot contribute a capability this one lacks.
  """
  @spec effective(map(), map()) :: map() | nil
  def effective(%{multi_modal: static}, _auto) when static != nil, do: static

  def effective(model, auto) do
    case Map.get(auto, {model.provider_name, model.name}) do
      %{multi_modal: detected} -> detected
      _ -> nil
    end
  end

  @doc """
  What the merged catalog declares about `modality` input for `provider`'s model
  named `model_name`: `:supported`, `:unsupported` or `:unknown`.

  It is a catalog lookup rather than a field read because the persisted model is
  `%{name, provider, thinking_level}` — `multi_modal` is not on the row — so a
  caller holding an agent's model has to ask.

  Matched on the **`{provider, name}` pair**, which is a model's identity: two
  providers may serve the same name and disagree about what it accepts (a
  gateway that publishes modality metadata next to one that publishes none), so
  a claim from another provider is not evidence about this one. A missing
  provider or name is `:unknown` rather than a name-only guess.

  `:unknown` is not a claim of support, and it is not a claim of text-only
  either: it is "nothing declares this", which is why a caller must word it
  differently from `:unsupported`. A pair no catalog entry has — including a
  name that is not a usable binary — is `:unknown` for the same reason.

  Two readers depend on this being one answer: `Nest.Tools.FileTools`' media gate
  (which refuses an image on anything but `:supported`) and
  `Nest.Agents.Agent.SystemPrompt`'s model section (which tells the agent what
  its own model accepts).
  """
  @spec input_support(String.t() | nil, String.t() | nil, atom()) ::
          :supported | :unsupported | :unknown
  def input_support(provider, model_name, modality)
      when is_binary(provider) and provider != "" and is_binary(model_name) and model_name != "" do
    name = Atom.to_string(modality)

    declarations =
      Nest.Models.list_or_empty()
      |> Enum.filter(&(&1["provider"] == provider and &1["name"] == model_name))
      |> Enum.map(&declared_inputs/1)
      |> Enum.reject(&is_nil/1)

    cond do
      declarations == [] -> :unknown
      Enum.any?(declarations, &(name in &1)) -> :supported
      true -> :unsupported
    end
  end

  def input_support(_provider, _model_name, _modality), do: :unknown

  # The input modalities one merged catalog entry declares, or `nil` when it
  # declares none. `%{"input" => []}` is a declaration of no input modalities at
  # all, so it is `[]` here rather than `nil`.
  defp declared_inputs(%{"multi_modal" => %{"input" => inputs}}) when is_list(inputs), do: inputs
  defp declared_inputs(_entry), do: nil
end
