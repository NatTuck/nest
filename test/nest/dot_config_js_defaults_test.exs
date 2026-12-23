defmodule Nest.DotConfigJsDefaultsTest do
  @moduledoc """
  The Providers editor's copies are the server's values.

  The browser cannot read `Nest.DotConfig` — it has no config file — so three
  things are written down twice: the two silence bounds, the protocols a
  provider may name, and the reasoning-effort vocabulary. This pins every copy:

    * changing a silence default in `lib/nest/dot_config.ex` without the
      editor's placeholder fails here, instead of leaving the GUI telling an
      operator that leaving a field blank means the old number;
    * adding a protocol on one side only fails here, instead of the editor
      offering a value the config refuses at load (or the config accepting one
      the editor cannot express);
    * changing the effort vocabulary on one side only fails here, instead of the
      picker suggesting a level the server rejects, or hiding one it accepts.

  The effort vocabulary is pinned through `providerConstants.js`, which is its
  single definition in JS.

  The agent forms' fallback level list (`FALLBACK_THINKING_LEVELS` in
  `agentForm.js`) is a subset of the server's vocabulary, pinned below as well:
  it is what the picker offers when a model has no server-reported list. The
  resolved default level itself is not a client constant — the server reports
  it per model and in the lobby `init` payload, so there is nothing to pin.

  The file is read directly rather than through `Nest.Test.SourceScan`, which
  exists to spread a tree-wide credo scan over the schedulers; this is one
  file, and the assertion is about its text.
  """
  use ExUnit.Case, async: true

  alias Nest.DotConfig
  alias Nest.DotConfig.FieldValidation

  @constants Path.join(["assets", "js", "components", "providerConstants.js"])

  test "the editor's constants match the server's" do
    source = File.read!(Path.join(File.cwd!(), @constants))

    assert source =~
             "DEFAULT_FIRST_BYTE_TIMEOUT_SECONDS = " <>
               "#{DotConfig.default_first_byte_timeout_seconds()};"

    assert source =~
             "DEFAULT_STREAM_IDLE_TIMEOUT_SECONDS = " <>
               "#{DotConfig.default_stream_idle_timeout_seconds()};"

    # The protocol list, in the editor's own literal form. `FieldValidation`
    # owns the rule both sides call, and `NestWeb.LobbyChannel.Providers` hands
    # a GUI value to it — so a list that differs from the editor's `<select>`
    # means the editor can offer a value the config refuses.
    assert source =~
             "export const PROTOCOLS = " <>
               "[#{Enum.map_join(FieldValidation.protocols(), ", ", &inspect/1)}];"
  end

  test "the reasoning-effort vocabulary matches the server's" do
    # The picker offers these as suggestions, and a level it does not know is
    # still typable — but a level the *server* knows and the picker does not
    # would be a discovery failure for the operator, so the two lists are
    # pinned together here rather than left to drift.
    source =
      File.read!(Path.join(File.cwd!(), "assets/js/components/providerConstants.js"))

    assert source =~
             "export const THINKING_LEVELS = [\n" <>
               Enum.map_join(DotConfig.thinking_levels(), ",\n", &("  " <> inspect(&1))) <>
               ",\n];"
  end

  test "the fallback thinking levels are all in the server's vocabulary" do
    # The agent forms' reasoning-effort picker falls back to a short list of
    # common levels when the selected model has no server-reported list. Every
    # entry in that list must be one the server knows by name, or the picker
    # would offer a level `Nest.DotConfig.ThinkingEffort.parse/1` treats as free
    # text (or worse, rejects). The server remains the authority; this only pins
    # the fallback list to a subset of it.
    agent_form = File.read!(Path.join(File.cwd!(), "assets/js/utils/agentForm.js"))

    assert agent_form =~
             ~s(export const FALLBACK_THINKING_LEVELS = ["off", "low", "high", "xhigh"];)

    for level <- ["off", "low", "high", "xhigh"] do
      assert level in DotConfig.thinking_levels(),
             "#{level} is in the UI's fallback thinking levels but not in the server's vocabulary"
    end
  end
end
