defmodule Eventually do
  @moduledoc """
  Helper functions for testing asynchronous operations.
  """

  @doc """
  Repeatedly calls the given function until it returns a truthy value
  or the timeout is reached.

  ## Options

    * `:timeout` - Maximum time to wait in milliseconds (default: 500)
    * `:interval` - Delay between retries in milliseconds (default: 10)

  The 500 ms default is a floor for *new* call sites. The suite has **28**
  `eventually` calls across **12** files (3 of them in `eventually_test.exs`, the
  helper's own test). Twenty-two pass their own `:timeout`; **six take the
  default**, and they are named here because their value depends on it:
  `environment_confirm_test.exs`'s five waits for an unlock drain to persist its
  messages, empty the inbox and settle the agent back to `:idle`, and
  `shell_jobs_test.exs`'s wait for a stopped job's status to leave `:running`.
  So the default *is* load-bearing for those six — lowering it would tighten
  them — and a call site that needs a tighter bound than 500 ms still has to
  pass its own, because the default will not do it for you.

  Prefer waiting on the **event** where one exists (`assert_receive` on the frame
  that decides the outcome); polling is the fallback for state that genuinely has
  no notification. See `notes/sketchy-slow-tests.md`.

  Because six call sites depend on it, 500 ms is not dead configuration: it is
  both their bound and the floor that stops a new call site waiting forever.

  ## Examples

      assert eventually(fn -> Agents.get_agent(id) == {:error, :not_found} end, timeout: 500)

      assert eventually(fn ->
        length(Agents.list_agents()) == 0
      end, timeout: 500, interval: 20)

  """
  def eventually(fun, opts \\ []) do
    timeout = opts[:timeout] || 500
    interval = opts[:interval] || 10
    deadline = System.monotonic_time(:millisecond) + timeout

    do_eventually(fun, deadline, interval, timeout)
  end

  defp do_eventually(fun, deadline, interval, timeout) do
    result = fun.()

    cond do
      result ->
        result

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(interval)
        do_eventually(fun, deadline, interval, timeout)

      true ->
        # Report the budget the caller asked for. Deriving it from the deadline
        # reported a negative remainder, because the check above has already run
        # the clock past it.
        raise ExUnit.AssertionError,
          message: "Expected condition to become true within #{timeout}ms"
    end
  end
end
