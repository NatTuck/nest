defmodule Nest.Messages.MessageTest do
  @moduledoc """
  Tests for the shared message helpers: the `synthetic` metadata marker the
  runtime stamps on assistant rows it authored (so the UI does not expect an
  API response log for them), and `maybe_put_tokens/2`.
  """

  use ExUnit.Case, async: true

  alias Nest.Messages.Message

  describe "synthetic_metadata/0 and synthetic?/1" do
    test "the marker is a string-keyed map that synthetic?/1 recognizes" do
      assert Message.synthetic_metadata() == %{"synthetic" => true}
      assert Message.synthetic?(Message.synthetic_metadata())
    end

    test "synthetic?/1 accepts the atom key too, and is false for everything else" do
      # `Assistant.to_json/1` stringifies atom keys, so a hand-built row with
      # `%{synthetic: true}` is the same marker on the wire.
      assert Message.synthetic?(%{synthetic: true})

      refute Message.synthetic?(nil)
      refute Message.synthetic?(%{})
      refute Message.synthetic?(%{"synthetic" => false})
      refute Message.synthetic?(%{"error" => true})
    end
  end

  describe "maybe_put_tokens/2" do
    test "adds the key only for a non-negative integer" do
      assert Message.maybe_put_tokens(%{}, 5) == %{"tokens" => 5}
      assert Message.maybe_put_tokens(%{}, 0) == %{"tokens" => 0}
      assert Message.maybe_put_tokens(%{}, nil) == %{}
    end
  end
end
