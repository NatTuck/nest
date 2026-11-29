# Agent Channel Protocol Specification

This document specifies the wire format for real-time communication between the Nest browser client and the Phoenix backend via `NestWeb.AgentChannel`.

## Core Principles

- **Indexed Conversation**: Messages are assigned sequential `index` values.
- **PubSub-Driven**: The channel acts as a gateway; the `Agent` GenServer broadcasts events to a PubSub topic, which the channel then pushes to all connected clients.
- **State Mirroring**: The backend maintains a `partial` accumulator (mirror) to allow clients to reconstruct the in-flight response during reconnection or multi-client synchronization.
- **Strict Flow Control**: A busy agent — `streaming`, `executing_tools` or `compacting` — **queues** an incoming human message and delivers it at its next turn boundary, so a send is never rejected for being early. Only the blocked statuses (`needs_repair`, `model_missing`, `context_overflow`, `compaction_failed`, `compaction_loop_detected`) refuse a message, with `agent_status_<status>`.

## Channel Topic

`agent:{space_id}:{name}` — e.g., `agent:12:clever-raven`. The space id is part of the topic because an agent name is unique per space, not globally.

---

## Server to Client Events

### `init`
Sent automatically upon a successful channel join.

**Payload Example:**
```json
{
  "name": "Code Reviewer",
  "model": {"name": "gpt-4o", "provider": "openai"},
  "vocation": {"id": "...", "name": "Developer"},
  "messageCount": 12,
  "status": "idle",
  "partial": {
    "index": 13,
    "text": "Hello",
    "thinking": "I should greet the user",
    "thinking_signature": "sig_abc123"
  },
  "modes": ["plan", "build"],
  "defaultMode": "plan",
  "currentMode": "plan",
  "contextLimit": 128000,
  "contextLimitSource": "config",
  "usage": {"input_tokens": 1024, "output_tokens": 256}
}
```

### `chat:delta`
Sent for every streaming chunk received from the LLM.

**Payload Example:**
```json
{
  "index": 13,
  "content": " world",
  "charsStart": 5,
  "charsEnd": 11,
  "partType": "text",
  "toolCallId": null,
  "toolCallName": null,
  "toolCallBlockIndex": null
}
```
*   `partType`: Can be `text`, `thinking`, `tool_use_start`, or `tool_use_delta`.
*   `charsStart`/`charsEnd`: Absolute character offsets within the accumulated message.

### `chat:message`
Sent when a message (user, assistant, tool, or system) is finalized and appended to the conversation.

**Payload Shape:**
The payload is the result of `Nest.Messages.Message.to_json/1`.
- **Assistant messages** include `content`, `thinking`, `toolCalls`, and `apiLogs`.
- **Tool messages** include `toolResults`.
- **User/System messages** include `content`.
- All include `index`, `role`, and optionally `tokens`.

### `chat:status`
Broadcast whenever the agent's operational status or metadata changes.

**Payload Example:**
```json
{
  "name": "Code Reviewer",
  "model": {"name": "gpt-4o", "provider": "openai"},
  "messageCount": 14,
  "status": "streaming",
  "partial": { ... },
  "contextLimit": 128000,
  "contextLimitSource": "config",
  "currentMode": "build",
  "usage": {"input_tokens": 2048, "output_tokens": 512}
}
```

### `chat:error`
Sent when a request fails or the agent encounters a critical error.

**Payload Example:**
```json
{
  "index": 13,
  "content": "Error: API rate limit exceeded"
}
```

### `chat:compaction`
Sent when the conversation has been compacted to fit the context window.

**Payload Example:**
```json
{
  "marker": {"index": 5, "role": "compaction", "content": "Messages archived..."}
}
```
*   The marker only: the archived messages are fetched on demand (`chat:history`), not shipped with the frame.

### `chat:compaction-loop`
Sent when a compaction loop is detected (repeated compaction without progress).

**Payload Example:**
```json
{
  "content": "Compaction loop detected. Please adjust your prompt or model.",
  "attempt_count": 3,
  "max_attempts": 3
}
```

### `chat:notification`
General purpose notifications (e.g., system alerts).

---

## Client to Server Messages

### `chat:message`
Sends a user message to the agent.
**Payload:** `{"content": "Hello!", "mode": "build"}` (mode is optional).
**Responses:**
- `{:ok, %{}}`: The message was accepted. While the agent is busy (`streaming`, `executing_tools`, `compacting`) it is **queued** rather than started, and the row appears when it is delivered at the turn boundary.
- `{:error, %{"reason" => "agent_status_<status>"}}`: The agent is in a blocked status (e.g. `agent_status_context_overflow`, `agent_status_needs_repair`).
- `{:error, %{"reason" => "agent_not_found"}}` / `{"reason" => "agent_archived"}`: The agent is not in the registry, or its row is out of service.
- `{:error, %{"reason" => "invalid_content"}}`: The payload's `content` is missing or not a string.

### `change_model`
Updates the agent's model configuration.
**Payload:** `{"model": {"name": "claude-3-opus", "provider": "anthropic"}}`

### `chat:stop`
Signals the agent to immediately terminate the current LLM request or tool execution.
**Payload:** `{}`

### `chat:sync`
Requests missing messages after a reconnection.
**Payload:** `{"lastIndex": 10}`
**Response:**
```json
{
  "messages": [ ... ],
  "partial": { ... },
  "status": "idle",
  "messageCount": 15
}
```

### `chat:retry-compaction`
Manual trigger to retry a failed compaction.
**Payload:** `{}`

### `chat:command`
A slash command: a draft whose trimmed text starts with `/`. The client sends the text verbatim and the server owns the command set (`Nest.Agents.Commands`), so the parse and every refusal happen here — an unknown name is never sent to the model as chat.
**Payload:** `{"text": "/compact [focus]"}`. `focus` is optional operator guidance for the summary (what it should preserve); `/compact` alone is the same request as no guidance.
**Responses:**
- `{:ok, %{}}`: The command was accepted. For `/compact` this means the compaction **request was staged** — the agent was `idle` — and not that it succeeded or committed: a staging failure (e.g. the system prompt is oversized) arrives asynchronously as a `chat:error` broadcast, and progress is reported by the existing `chat:status` (`compacting` → `idle`) and the `chat:compaction` marker.
- `{:error, %{"reason" => "unknown_command", "command" => name}}`: No such command. The name is on the wire because the banner quotes it back.
- `{:error, %{"reason" => "empty_command"}}`: The text is a bare `/` (no command name).
- `{:error, %{"reason" => "invalid_command"}}`: The payload's `text` is missing or not a string.
- `{:error, %{"reason" => "agent_status_<status>"}}`: The command exists but cannot run now (e.g. `agent_status_compacting`, `agent_status_streaming`).
- `{:error, %{"reason" => "agent_not_found"}}` / `{"reason" => "agent_archived"}`: The agent is not in the registry, or its row is out of service.

### `chat:loop-detected-ok`
Acknowledges a compaction loop and resets agent status to `:idle`.
**Payload:** `{}`

---

## Status Values

| Status | Meaning | UI Behavior |
|---|---|---|
| `idle` | Ready for input | Composer enabled |
| `streaming` | LLM is generating text | Composer enabled: a send is queued for the next turn boundary, and Stop is offered |
| `executing_tools` | Tools are running | Composer enabled: a send is queued for the next turn boundary, and Stop is offered |
| `compacting` | Reducing context size | Composer enabled: a send is queued until the compaction finishes |
| `compaction_failed` | Compaction error | Composer replaced by the status banner (Retry) |
| `compaction_loop_detected` | Infinite compaction loop | Composer replaced by the status banner (OK) |
| `context_overflow` | Prompt too large for model | Composer replaced by the status banner |
| `model_missing` | Configured model unavailable | Composer replaced by the status banner (model picker) |
| `needs_repair` | Active sequence has wire violations | Composer replaced by the status banner (repair command) |
