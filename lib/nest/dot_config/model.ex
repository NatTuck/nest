defmodule Nest.DotConfig.Model do
  @moduledoc """
  Model configuration struct.

  One entry of a provider's `models` list (`[[providers.<name>.models]]`), or of
  the flat `config.models` map `Nest.DotConfig.load/0` returns — which is keyed
  by `{provider_name, name}`, because two providers may serve the same model
  name and the name alone is not an identity.

  `context_limit` is the model's context window when the config names it;
  `nil` means "not known here", which leaves the provider's
  `default_context_limit` and then the discovery cache to answer. `multi_modal`
  is a three-state claim (`true`/`false`/`nil` for "not stated"), and
  `thinking_effort` is the configured reasoning-effort level (an integer or a
  string — see `t:Nest.DotConfig.thinking_effort/0`), or `nil` for the default.

  `thinking_levels` is the *discovered* set the provider's `/models` body
  advertised for this model, or `[]` when it advertised none. It is additive
  only: `Nest.Models.ThinkingEffort` unions it onto the baseline list rather
  than letting it narrow anything, so an omission costs nothing.
  """

  defstruct [
    :name,
    :provider_name,
    :context_limit,
    :multi_modal,
    :thinking_effort,
    thinking_levels: []
  ]
end
