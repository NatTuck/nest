defmodule Nest.Models.ScanBudget do
  @moduledoc """
  How long a scan may run, and the instant inside it by which the scan's
  probes must have answered.

  A scan has two phases with very different costs. The `/models` fetch is one
  request per provider; a multi-modal probe is up to two requests *per model*
  (see `Nest.LLM.MultimodalProbe`). Bounding both with one small number made
  `{:models_scan_complete, _}` a lie: it fired while probes were still in
  flight, so the payload it announced was missing the very models the scan
  existed to learn about.

  So a scan that probes gets the fetch deadline *plus* room for the probes,
  and every probe of that scan is handed one shared absolute instant inside
  that budget rather than each probe getting a fresh allowance. The instant is
  placed a margin before the scan's own deadline so a verdict is returned,
  folded into its provider's result, and merged before the deadline timer can
  announce completion — otherwise the two race for the GenServer's mailbox and
  the original bug comes back as a race.

  A scan that probes nothing is bounded exactly as it always was: there is
  nothing to wait for, so there is nothing to widen.
  """

  alias Nest.DotConfig.Provider

  # How long a scan waits for the `/models` fetch of every auto provider.
  @fetch_ms 5_000

  # How much longer a scan that opted into multi-modal probing may run, on top
  # of the fetch deadline, so its probes can actually finish.
  #
  # A probe is up to two requests of up to 20 s each, and the measured cost on
  # a real provider is ~11 s per model. Probing runs concurrently (see
  # `@probe_max_concurrency` in `Nest.Models`), so one round of up to four
  # models costs about one model's worth of wall clock; 25 s covers two such
  # rounds with room to spare on a slow host.
  @probe_ms 25_000

  # How much earlier than the scan's own deadline the probes must give up.
  #
  # The budget bounds the *probing*; this margin guarantees the answers get
  # home. Probing stops this much sooner, which is time for the probe's verdict
  # to be returned, folded into the provider's result, sent to the GenServer,
  # and merged before the deadline timer can fire.
  #
  # A few hundred milliseconds is ample: every step it covers is an in-memory
  # handoff between local processes, not a network round trip. It is not free
  # of the budget, it is taken out of it.
  @slack_ms 500

  @doc """
  How long a scan of `providers` may take, in milliseconds.
  """
  @spec budget_ms([Provider.t()]) :: pos_integer()
  def budget_ms(providers) do
    if probes?(providers), do: fetch_ms() + probe_ms(), else: fetch_ms()
  end

  @doc """
  The absolute instant (`System.monotonic_time/1` milliseconds) the probes of
  a scan of `providers` must be finished by, or `:infinity` for a scan with
  nothing to probe.

  `:infinity` rather than a far-future number so a caller that treats "no
  bound" specially can see the difference.
  """
  @spec deadline([Provider.t()]) :: integer() | :infinity
  def deadline(providers) do
    if probes?(providers) do
      System.monotonic_time(:millisecond) + budget_ms(providers) - slack_ms()
    else
      :infinity
    end
  end

  # Whether any of `providers` opted into multi-modal probing. Private: the
  # three public functions are the whole surface, and each of them already
  # answers the question it needs.
  defp probes?(providers), do: Enum.any?(providers, & &1.probe_multimodal)

  # The slack is clamped to half the *probe allowance* (`probe_ms/0`, not the
  # whole budget), so a deliberately small probe budget — a test's few hundred
  # milliseconds — cannot push the probe deadline back before the scan even
  # started.
  defp slack_ms, do: min(slack(), div(probe_ms(), 2))

  # The budget numbers are read through here so a test can shrink them to
  # milliseconds. These keys are unset in production, where the module
  # attributes apply; a test that sets them gets a scan whose whole budget
  # elapses in a few hundred milliseconds instead of half a minute, with no
  # sleep and no timing threshold.
  defp fetch_ms, do: config(:models_fetch_deadline_ms, @fetch_ms)
  defp probe_ms, do: config(:models_probe_budget_ms, @probe_ms)
  defp slack, do: config(:models_probe_slack_ms, @slack_ms)

  defp config(key, default), do: Application.get_env(:nest, key, default)
end
