defmodule Nest.ModelsRescanTest do
  @moduledoc """
  Tests for the streaming scan state machine in `Nest.Models`.

  These drive `Nest.Models.handle_info/2` and `handle_cast/2`
  directly with a hand-built state. No timers, no HTTP, no running
  singleton, no provider tasks and no PubSub subscription: the
  contract lives in the state the GenServer transitions through.
  Broadcasts are a thin side effect of the same transitions and are
  covered by `Nest.ModelsTest` (the real `{:models_updated, _}` from a
  scan) and `NestWeb.LobbyChannelRescanModelsTest` (consumption of the
  terminal `{:models_scan_complete, _}`).

    * each provider's answer is merged and the last answer finishes
      the scan;
    * a provider's stale entries are dropped before its new answer is
      merged;
    * a refresh while a live scan is in flight joins it, and a scan
      whose deadline already fired is replaced;
    * a scan with no auto-providers finalizes immediately instead of
      leaving the scan live forever (which makes every later refresh a
      no-op).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Nest.DotConfig.Model
  alias Nest.Models

  defp state(scan) do
    %{
      static_config: %{models: %{}, providers: %{}},
      auto_models: %{},
      context_limits: %{},
      scan: scan,
      last_scan_id: nil
    }
  end

  defp scan(pending, auto_models \\ %{}, context_limits \\ %{}, opts \\ []) do
    %{
      id: Keyword.get(opts, :id, 1),
      pending: MapSet.new(pending),
      failed: MapSet.new(Keyword.get(opts, :failed, [])),
      auto_models: auto_models,
      context_limits: context_limits,
      timer: Keyword.get(opts, :timer),
      deadline_fired: Keyword.get(opts, :deadline_fired, false)
    }
  end

  defp model(name, provider) do
    %Model{name: name, provider_name: provider, context_limit: nil, multi_modal: nil}
  end

  # One provider's answer: its models map, keyed by `{provider, name}`. The key
  # is a model's identity — a name alone is not one, so two providers serving the
  # same name are two entries.
  defp answer(provider, names), do: Map.new(names, &{{provider, &1}, model(&1, provider)})

  describe "provider results" do
    test "merges each provider's answer and finishes on the last" do
      state =
        state(scan(["a", "b"]))
        |> handle_result("a", answer("a", ["a-model"]), %{"a" => %{}})

      # First answer ends with provider "b" still pending: scan stays
      # active, accumulator holds what we have.
      assert state.scan.pending == MapSet.new(["b"])
      assert Map.keys(state.scan.auto_models) == [{"a", "a-model"}]

      state =
        state
        |> handle_result("b", answer("b", ["b-model"]), %{"b" => %{}})

      # Last answer folds the accumulator into the canonical fields
      # and ends the scan.
      assert state.scan == nil
      assert Map.keys(state.auto_models) |> Enum.sort() == [{"a", "a-model"}, {"b", "b-model"}]
    end

    test "keeps the same model name from two providers as two entries" do
      # The provider that answers last must not overwrite the other's copy: that
      # was the collapse that made a second provider serving an already-known
      # model name invisible.
      state =
        state(scan(["a", "b"]))
        |> handle_result("a", answer("a", ["m"]), %{"a" => %{}})
        |> handle_result("b", answer("b", ["m"]), %{"b" => %{}})

      assert state.auto_models |> Map.keys() |> Enum.sort() == [{"a", "m"}, {"b", "m"}]
    end

    test "ignores a result nothing is waiting for" do
      # A late answer after the scan finalized: no scan to fold it into.
      idle = state(nil)

      assert {:noreply, ^idle} =
               Models.handle_info(
                 {:models_provider_result, "a", answer("a", ["m"]), %{}},
                 idle
               )

      # A provider that is not in the live scan's pending set.
      active = state(scan(["a"]))

      assert {:noreply, ^active} =
               Models.handle_info(
                 {:models_provider_result, "ghost", answer("ghost", ["g"]), %{}},
                 active
               )
    end
  end

  describe "provider failures" do
    test "drops the failing provider's stale entries and finishes when it was last" do
      log =
        capture_log(fn ->
          state =
            state(scan(["a"], answer("a", ["stale"]), %{"a" => %{"stale" => :x}}))
            |> handle_failure("a", :timeout)

          # A failure counts as progress: the scan ends even though no
          # provider answered. `drop_provider/2` clears the limit cache
          # with the models (the discriminating case for both is in
          # "stale providers" below).
          assert state.scan == nil
          assert state.auto_models == %{}
        end)

      # The failure is surfaced, not swallowed silently.
      assert log =~ "provider a failed"
    end

    test "records the failing provider so the completion can report it" do
      log =
        capture_log(fn ->
          state = handle_failure(state(scan(["a", "b"])), "a", :timeout)

          # "b" is still pending, so the scan is live — and it remembers that "a"
          # failed rather than answered. That difference is what the terminal
          # event reports: a provider that settled by failing leaves the catalog
          # missing its models exactly as an unanswered one does.
          assert state.scan.pending == MapSet.new(["b"])
          assert state.scan.failed == MapSet.new(["a"])
        end)

      assert log =~ "provider a failed"
    end
  end

  describe "stale providers" do
    test "an answer replaces the provider's previous entries instead of merging onto them" do
      state =
        state(
          scan(
            ["a"],
            Map.merge(answer("a", ["old"]), answer("other", ["keep"])),
            %{"a" => %{"old" => :limit}}
          )
        )
        |> handle_result("a", answer("a", ["new"]), %{"a" => %{"new" => :limit}})

      # "old" (same provider) is gone; "keep" (another provider) survives.
      assert Map.keys(state.auto_models) |> Enum.sort() == [{"a", "new"}, {"other", "keep"}]
      assert state.context_limits == %{"a" => %{"new" => :limit}}
    end
  end

  describe "scan deadline" do
    test "finalizing a scan cancels its deadline timer" do
      # A real timer, so `Process.read_timer/1` has a ref to report on:
      # only `finalize_scan/1` cancelling it can make it read `false`
      # well before the 2s fires.
      timer = Process.send_after(self(), :deadline_should_be_cancelled, 2_000)
      state = state(scan(["a"], %{}, %{}, timer: timer))

      _ = handle_result(state, "a", answer("a", ["m"]), %{"a" => %{}})

      assert Process.read_timer(timer) == false
    end

    test "the deadline marks completion without ending the scan" do
      assert {:noreply, next} = Models.handle_info(:models_scan_deadline, state(scan(["a"])))

      # The scan stays alive to accept late provider answers, and is
      # marked so a late finalize won't announce a second completion.
      assert next.scan != nil
      assert next.scan.deadline_fired == true
    end

    test "a late provider result after the deadline finalizes the scan" do
      state = state(scan(["a"], %{}, %{}, deadline_fired: true))

      state =
        handle_result(state, "a", answer("a", ["m"]), %{"a" => %{}})

      assert state.scan == nil
      assert Map.keys(state.auto_models) == [{"a", "m"}]
    end

    test "a deadline with no active scan is a no-op" do
      idle = state(nil)

      assert {:noreply, ^idle} = Models.handle_info(:models_scan_deadline, idle)
    end
  end

  describe "scan start" do
    test "a refresh while a scan is live joins it instead of starting another" do
      live = state(scan(["a"], %{}, %{}, id: 7))

      assert {:noreply, next} = Models.handle_cast(:refresh, live)
      assert next.scan.id == 7
    end

    test "a refresh after the deadline fired starts a fresh scan" do
      fired = state(scan(["a"], %{}, %{}, id: 7, deadline_fired: true))

      assert {:noreply, next} = Models.handle_cast(:refresh, fired)

      # A new scan id rather than the fired one: an explicit rescan is
      # never a permanent no-op.
      assert next.last_scan_id != nil
      assert next.last_scan_id != 7
    end

    test "a scan with no auto-providers completes immediately and later refreshes still run" do
      assert {:noreply, first} = Models.handle_cast(:refresh, state(nil))
      assert first.scan == nil

      assert {:noreply, second} = Models.handle_cast(:refresh, first)
      assert second.last_scan_id != first.last_scan_id
    end
  end

  defp handle_result(state, name, models, limits) do
    {:noreply, next} = Models.handle_info({:models_provider_result, name, models, limits}, state)
    next
  end

  defp handle_failure(state, name, reason) do
    {:noreply, next} = Models.handle_info({:models_provider_failed, name, reason}, state)
    next
  end
end
