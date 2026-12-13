defmodule Nest.FSPathTest do
  @moduledoc """
  `Nest.FSPath.canonical/1` directly: the three outcomes of the symlink scan.

  Every other test in the suite reaches `canonical/1` through a sandbox, where a
  wrong answer stays invisible as long as both sides of the comparison are wrong
  the same way. The three outcomes are what containment, the read-cap list and
  the `.nest`/`AGENTS.md` masking are built on, so they are pinned here.

  The no-fork assertions are the reason the fast path exists. `canonical/1` used
  to fork `realpath` on every call — one OS process on the turn path, per sandbox
  construction and per read-cap entry — and it must not fork for a path that has
  no symlink in it. Rejecting `System.cmd/3` makes that a claim rather than a
  hope: a regression fails here instead of showing up as a teardown overrun.

  The case easiest to get wrong is the *missing* one: a path that cannot be
  resolved returns the **input** unchanged, not the expanded form.
  """
  use ExUnit.Case, async: true

  import Mimic

  alias Nest.FSPath
  alias Nest.Test.TmpCleanup

  setup :verify_on_exit!

  setup do
    # Under the project's `_build/tmp` rather than the OS temp dir: these tests
    # assert on the *absence* of a fork, which needs a path with no symlinked
    # component, and a host whose `/tmp` is a symlink would fork for every one
    # of them.
    root =
      Path.join([
        File.cwd!(),
        "_build",
        "tmp",
        "nest_fspath_test_#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(root)
    on_exit(fn -> TmpCleanup.rm_tmp!(root, "nest_fspath_test_") end)

    {:ok, root: root}
  end

  test "a symlink-free path is expanded, and realpath is not forked", %{root: root} do
    dir = Path.join(root, "plain/deeper")
    File.mkdir_p!(dir)
    file = Path.join(dir, "file.txt")
    File.write!(file, "")

    reject(&System.cmd/3)

    assert FSPath.canonical(dir) == dir
    # A relative spelling is normalized against the cwd, and still forks nothing.
    assert FSPath.canonical(Path.relative_to_cwd(dir)) == dir
    # A file is a canonical path too: only a *mid-path* non-directory makes a
    # path unresolvable.
    assert FSPath.canonical(file) == file
  end

  test "a symlinked component is resolved, and realpath is forked", %{root: root} do
    target = Path.join(root, "target")
    File.mkdir_p!(target)
    link = Path.join(root, "link")
    File.ln_s!(target, link)

    # A symlink is the one thing only `realpath` can resolve, so expecting
    # exactly one fork — with the input path unchanged — is the assertion that
    # the fast path did not swallow this case. Mimic verifies the count on exit.
    expect(System, :cmd, fn "realpath", [^link], _opts -> {target, 0} end)

    assert FSPath.canonical(link) == target
  end

  test "a `..` after a symlink resolves physically, not lexically", %{root: root} do
    deep = Path.join([root, "target", "deep"])
    File.mkdir_p!(deep)
    link = Path.join(root, "link")
    File.ln_s!(deep, link)

    # The kernel resolves `..` *after* following the symlink, so this is
    # `<root>/target`; `Path.expand/1` resolves it lexically and would say
    # `<root>`. This is the case that makes the fast path a scan of the real
    # filesystem rather than "always expand".
    resolved = FSPath.canonical(link <> "/..")

    assert resolved == Path.join(root, "target")
    refute resolved == root
  end

  test "a path that cannot be resolved returns the input unchanged", %{root: root} do
    input = Path.relative_to_cwd(Path.join(root, "nope/deeper"))
    file = Path.join(root, "file.txt")
    File.write!(file, "")

    reject(&System.cmd/3)

    # The two are different, so the assertion below can tell them apart: the
    # *input* is what containment and the protected-entry masking must keep
    # seeing for a path that does not exist, not the expansion.
    refute Path.expand(input) == input
    assert FSPath.canonical(input) == input

    # A file part-way along is unresolvable too (`realpath` fails with ENOTDIR),
    # so this is the same fallback rather than a fork.
    assert FSPath.canonical(Path.join(file, "child")) == Path.join(file, "child")
  end

  test "a symlink loop falls back instead of spinning", %{root: root} do
    loop = Path.join(root, "loop")
    File.ln_s!(loop, loop)

    assert FSPath.canonical(loop) == loop
  end

  test "a path `Path.expand/1` would rewrite is left to realpath" do
    # `~` is expanded by `Path.expand/1` and not by `realpath`, so such a path is
    # never already canonical: the guard sends it to the fork, which fails here
    # and so returns the input.
    expect(System, :cmd, fn "realpath", ["~/nest-fspath-test"], _opts -> {"", 1} end)

    assert FSPath.canonical("~/nest-fspath-test") == "~/nest-fspath-test"
  end
end
