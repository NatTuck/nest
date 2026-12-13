defmodule NestWeb.LobbyChannelRescanModelsTest do
  @moduledoc """
  Regression tests for the `rescan_models` push completion contract.

  INTENDED BEHAVIOR — DO NOT WEAKEN WITHOUT AN EXPLICIT USER
  INSTRUCTION:

  A `rescan_models` push must NOT be answered until the scan it
  started is genuinely finished. `Nest.Models` broadcasts a single
  `{:models_updated, _}` for the whole scan (when it completes) and
  then a single terminal
  `{:models_scan_complete, %{scan_id: id, pending: names, failed: names}}`.
  The channel defers the push reply until it sees that terminal event
  for the same scan id. Answering the push immediately (the old
  fire-and-forget behavior) or on the `models_updated` frame (the old
  "models changed = done" client heuristic) is the bug this file
  locks out: a fast first provider would re-enable the button
  mid-scan and the rescan looked like a no-op.

  The reply also carries the event's `pending` and `failed` lists,
  because a scan that ran out of budget or lost a provider is
  *finished* too — the button must be re-enabled — but it did not
  learn everything, and a reply without those lists is a claim the
  payload cannot support.

  ## Concurrency

  This file is `async: true`. Neither thing it needs is a global:

  * The `Nest.Models.rescan/0` stub runs inside the *channel* process, so it
    is shared with `Mimic.allow/3` — Mimic's documented private-mode mechanism
    for "stub set in the test process, called from another process". Global
    mode is not required for that, and Mimic itself raises if it is set on an
    async case.
  * The scan events are delivered **directly to the channel under test**
    (`send(socket.channel_pid, ...)`) instead of broadcast on the app-wide
    `"models"` topic (`lobby_channel.ex:107`). The tuples are identical to
    what PubSub delivers, so the channel's `handle_info/2` clauses are
    exercised exactly as before, but no other concurrently-joined lobby socket
    can observe them.
  """
  use NestWeb.ChannelCase, async: true

  import NestWeb.LobbyChannelTestHelpers

  import Mimic

  alias Nest.Accounts
  alias Nest.Accounts.AuthToken

  setup do
    unique = System.unique_integer([:positive])

    {:ok, user, _role} =
      Accounts.create_user(
        %{username: "rescan-#{unique}", password: "password123"},
        "rescan-token-#{unique}"
      )

    {:ok, %{auth_token: AuthToken.sign(user.id)}}
  end

  describe "rescan_models completion contract" do
    test "the push is answered only by its own scan's completion event", %{
      auth_token: auth_token
    } do
      {socket, _init_payload} = join_lobby(auth_token)

      stub(Nest.Models, :rescan, fn -> 4242 end)
      Mimic.allow(Nest.Models, self(), socket.channel_pid)
      ref = push(socket, "rescan_models", %{})

      # A per-provider partial must never produce the reply. `refute_no_reply/2`
      # synchronises the channel process, so this is a deterministic check on
      # the reply the channel *would* have sent — not a timing window.
      send_models_updated(socket)
      refute_no_reply(socket, ref)

      # Neither may a completion for a different scan.
      send_scan_complete(socket, 999_999, [], [])
      refute_no_reply(socket, ref)

      # Only the matching scan's terminal event does. Its empty lists are the
      # reply's claim that every provider answered.
      send_scan_complete(socket, 4242, [], [])
      assert_reply ref, :ok, %{"scan_id" => 4242, "pending" => [], "failed" => []}
    end

    test "every push waiting on the same scan is answered with the providers it is missing", %{
      auth_token: auth_token
    } do
      {socket, _init_payload} = join_lobby(auth_token)

      stub(Nest.Models, :rescan, fn -> 7 end)
      Mimic.allow(Nest.Models, self(), socket.channel_pid)

      ref_a = push(socket, "rescan_models", %{})
      ref_b = push(socket, "rescan_models", %{})

      # The deadline fired with these two still silent and one provider's fetch
      # errored: the scan is over, so both pushes are answered, and the answer
      # says what is missing rather than reading as a clean finish.
      send_scan_complete(socket, 7, ["pegasus", "other-auto"], ["dead-auto"])

      assert_reply ref_a, :ok, %{
        "scan_id" => 7,
        "pending" => ["pegasus", "other-auto"],
        "failed" => ["dead-auto"]
      }

      assert_reply ref_b, :ok, %{
        "scan_id" => 7,
        "pending" => ["pegasus", "other-auto"],
        "failed" => ["dead-auto"]
      }
    end

    test "a completion that omits the lists still answers the push", %{auth_token: auth_token} do
      # An event without `pending`/`failed` must not fall through to the
      # unknown-frame clause: that would leave the push unanswered forever — the
      # permanently disabled button this file exists to prevent — and say
      # nothing. The reply carries `nil`, which the client renders as "the
      # server did not say" rather than as a clean scan.
      {socket, _init_payload} = join_lobby(auth_token)

      stub(Nest.Models, :rescan, fn -> 11 end)
      Mimic.allow(Nest.Models, self(), socket.channel_pid)
      ref = push(socket, "rescan_models", %{})

      send(socket.channel_pid, {:models_scan_complete, %{scan_id: 11}})

      assert_reply ref, :ok, %{"scan_id" => 11, "pending" => nil, "failed" => nil}
    end
  end

  # Assert that `ref` has produced no reply at all.
  #
  # The previous form was `refute_reply ref, :ok, 200`, which is the
  # three-argument `refute_reply(ref, status, payload)` — so it refuted a
  # reply whose payload was the integer `200`, a shape this channel can
  # never produce, while spending the 100 ms default timeout doing it.
  # The assertion was vacuous and cost ~200 ms per run of this file.
  #
  # `:sys.get_state/2` is a synchronous call to the channel process: when it
  # returns, the event sent just above has already been handled (the send and
  # this call come from the same process, so ordering is guaranteed), and any
  # reply the channel was going to send is already in the test mailbox.
  # `refute_receive ..., 0` then checks it with no wait.
  defp refute_no_reply(socket, ref) do
    # allowlist: barrier — refute_no_reply/2's anchor
    _ = :sys.get_state(socket.channel_pid, 500)
    refute_receive %Phoenix.Socket.Reply{ref: ^ref}, 0
  end

  defp send_models_updated(socket) do
    send(socket.channel_pid, {:models_updated, []})
  end

  defp send_scan_complete(socket, scan_id, pending, failed) do
    send(
      socket.channel_pid,
      {:models_scan_complete, %{scan_id: scan_id, models: [], pending: pending, failed: failed}}
    )
  end
end
