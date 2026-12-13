defmodule Nest.ParseCacheTest do
  @moduledoc """
  `Nest.ParseCache`'s own contract: the key is the file's bytes, a path keeps one
  entry, and a cache with no process behind it is a miss rather than a raise.

  `async: false` because the last test stops the supervised `Nest.ParseCache`,
  a global singleton: it must not overlap anything that loads a config file,
  which is most of the suite. The module is three tests and microseconds, so
  serialising it costs the suite nothing.
  """

  use ExUnit.Case, async: false

  alias Nest.ParseCache

  test "a path caches per content, and content it has not seen is a miss" do
    path = unique_path()

    assert ParseCache.fetch(path, "one") == :miss

    assert :ok = ParseCache.put(path, "one", :first)
    assert ParseCache.fetch(path, "one") == {:ok, :first}

    # The property that lets the cache do without a clock and without an
    # identity: content it has not seen is never served a parse of content it
    # has.
    assert ParseCache.fetch(path, "two") == :miss

    assert :ok = ParseCache.put(path, "two", :second)

    # And the first revision is gone rather than merely shadowed, so a path
    # holds one entry however often a file is rewritten. That is the cache's
    # size, not its correctness: had the entry stayed it would still have been
    # the right answer for those bytes.
    assert ParseCache.fetch(path, "one") == :miss
  end

  test "two paths do not share an entry, even for identical content" do
    path = unique_path()
    other = unique_path()

    assert :ok = ParseCache.put(path, "same", :for_path)
    assert :ok = ParseCache.put(other, "same", :for_other)

    assert ParseCache.fetch(path, "same") == {:ok, :for_path}
    assert ParseCache.fetch(other, "same") == {:ok, :for_other}
  end

  test "with no cache process, a fetch misses and a put is dropped" do
    # `Nest.DotConfig.load/0` is usable outside a running application (a script,
    # a Mix task), where there is no supervision tree and so no cache. A call to
    # an absent process would raise; the answer has to be "nothing is cached",
    # which leaves the caller parsing — correct, just uncached.
    :ok = Supervisor.terminate_child(Nest.Supervisor, ParseCache)

    on_exit(fn ->
      case Supervisor.restart_child(Nest.Supervisor, ParseCache) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end)

    path = unique_path()

    assert ParseCache.fetch(path, "one") == :miss
    assert :ok = ParseCache.put(path, "one", :first)
    assert ParseCache.fetch(path, "one") == :miss
  end

  # A path is only ever a cache key here, so nothing is created on disk and
  # nothing needs cleaning up; uniqueness is what keeps concurrent tests apart.
  defp unique_path do
    Path.join(System.tmp_dir!(), "parse_cache_#{System.unique_integer([:positive])}.toml")
  end
end
