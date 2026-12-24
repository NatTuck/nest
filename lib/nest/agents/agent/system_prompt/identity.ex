defmodule Nest.Agents.Agent.SystemPrompt.Identity do
  @moduledoc """
  The facts `Nest.Agents.Agent.SystemPrompt.compose_vocation_config/5`
  states about the agent it is writing for: its spawn `depth` (rendered into the
  identity line), its `provider` and its `model` (the model section, which is
  the only place an agent is told what its own model accepts), and the
  effective tool-call cap (`max_tool_calls`, optional — `nil` states the
  configured value).

  They travel as a struct rather than as more positional arguments (#128).
  Both used to arrive as anonymous trailing arguments whose types are `term()`,
  and a transposition of that shape is not hypothetical: a caller once passed
  `mode` and `depth` the wrong way round and every agent started reading "at
  spawn depth act of 3". A keyword list would not have helped — the keys are
  only labels, and `Keyword.get/2` is silent about a missing one — so the
  `@enforce_keys` below is what makes an omitted value a loud failure at the
  call site instead of a silent `nil` in the prompt.

  `depth` is the agent's distance from its tree root (0 for a root,
  `parent.depth + 1` for a child); `provider` and `model` are the model's
  identity, each a string or `nil` for a caller with no model to state. The pair
  matters because a model name alone does not say what the model accepts — two
  providers may serve one name and disagree — so the capability sentence is
  looked up for the provider the agent actually runs on. The agent's own name
  stays a separate argument of the composer: it is the label the caller already
  holds, and it is not adjacent to either of these.
  """

  @enforce_keys [:depth, :provider, :model]
  defstruct [:depth, :provider, :model, max_tool_calls: nil]

  @type t :: %__MODULE__{
          depth: non_neg_integer(),
          provider: String.t() | nil,
          model: String.t() | nil,
          # The effective tool-call cap (#252) the prompt's budget sentence
          # states, or nil for "use the configured value". It is on the identity
          # rather than a positional argument because the composer re-renders
          # the prompt at compaction, and that re-render has to state the same
          # number the start did (prefix cache).
          max_tool_calls: pos_integer() | nil
        }
end
