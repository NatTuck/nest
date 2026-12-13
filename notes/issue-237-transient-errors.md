# Transient provider errors (issue #237)

An LLM API failure used to become an assistant message: `Terminal.error_assistant_message/2`
persisted the streamed partial **plus the error text** as a row tagged
`metadata: %{"error" => true}`, and the agent rested idle. That row went on the
wire (the model read `Error: HTTP 500: …` as its own previous turn), into
compaction summaries, and into `agents-history` — and the only "retry" the UI
offered was a channel rejoin, which does nothing for a model failure.

## The three states

```
                       transient failure, attempts left
 :generating ────────────────────────────────────────────▶ :retrying  (busy)
      ▲                                                    │  │
      │            :retry_timer → resend the SAME request   │  │  Stop → :idle
      └────────────────────────────────────────────────────┘  │
                                                              │
      permanent failure, or all three retries spent           │
      ───────────────────────────────────────────────▶ :llm_failed  (blocked = jammed)
                                                              │
                        Retry (button) → resend, budget reset ─┘→ :generating
                        Dismiss (button) → terminal heal → :idle
```

* `:retrying` is **busy** (`Phase.enter/4`): the agent still owes its reply, so it
  gives up nothing, and `Inbox.busy_status?/1` includes it so arriving messages
  queue rather than being refused. A delivery must not extend the list mid-retry.
* `:llm_failed` is **blocked** (`Phase.block/4`): the reply debt is given up (a
  waiting peer is told), the channels refuse sends with `agent_status_llm_failed`,
  and `Inbox.handle_delivery/4` refuses peers with `{:status, :llm_failed}`.
  Nothing about a jam is persisted, so a process restart comes up idle with the
  open tail healed by `classify_load/2` — the jam is process-lifetime, not
  permanent, which is why it is safe to need an operator.

## Nothing is appended

An attempt that may be retried cannot persist its text: that would extend the
message list and make the re-send a *different* request. So a failed attempt's
partial is shown live (the deltas are already on the wire) and abandoned
(`{:abandon_stream}`); the transcript records responses, not attempts. The banner
says so, so the disappearance is explained rather than mysterious.

Consequence: the retry is a true re-send — `Retry.resend/1` re-enters `:generating`
and emits `:iterate`, and `Turn.prepare/1` rebuilds `work.ctx` from the unchanged
list. No request is stashed anywhere.

## The budget and the classification

`Config.configured_llm_retry_delays_ms/0` — app env `:llm_retry_delays_ms`, default
`[1_000, 4_000, 16_000]`: three retries, so the fourth failure jams. Tests pin
`[0, 0, 0]`, so a retry is a mailbox hop and no test sleeps.

This is the **outer** layer. `Nest.LLM.HttpWorker`'s Req policy already retries a
request twice before any body arrives; it cannot retry a stream that died after it
started, which is what most of these failures are.

`Runner.retryable?/1` decides, and fails closed: transport, `:stream_idle_timeout`,
`:stream_incomplete`, 408/409/425/429/5xx, and in-stream `server_error` /
`overloaded_error` / `rate_limit_error` are retryable; 4xx and unrecognised shapes
are not, so a permanent error shows its message immediately instead of after 21
seconds of backoff.

## The sequence invariants

Nothing is appended by a failure, so the tail is exactly what the failed request
was built from — a `{:user, _}` or `{:tool, _}` row. That shape is already
supported: `pairing_bridge/2` bridges a following user message,
`idle_bridge_ack(:compaction_request)` a compaction request, and
`classify_load/2` heals it on a restart. Dismiss runs the stop path's terminal heal
(`{:finalize, error_metadata()}`), which closes the tail with one
`idle_bridge_ack` — or with nothing, when the tail is already an assistant — so it
is idempotent.

The one place the "an idle agent never ends on a user message" rule is relaxed is
*while a jam is unresolved*, where the open tail is the point: it is what makes a
retry a true re-send. Every exit closes it.

## The wire

* `chat:error` with `turnError: true` and `index: nil` (nothing was appended, so
  there is no index). The marker keeps it off `setAgentError`, which would flip the
  *connection* status and disable the composer for a connection that is fine.
* `chat:status` carries `lastError` (message/source/attempt), `retryAttempt` and
  `retryMax`; `init` carries the same three, so a reload while jammed renders the
  banner and its buttons.
* `Machine.current_failure_payload/1` is the wire projection: it drops the backoff
  timer's reference, which no JSON encoder can carry.
