/**
 * Lobby-channel functions: join/leave the lobby and all lobby pushes
 * (space create/archive/unarchive, model change, model rescan, invites).
 * Split from `channels.js` to keep that file under the source-line cap.
 */

import { useStore } from "../store";
import {
  clearLobbyChannel,
  getStore,
  lobbyChannel,
  setLobbyChannel,
  socket,
} from "./state";

/**
 * Join lobby channel
 */
export function joinLobby(onOk, onError) {
  if (lobbyChannel) {
    if (onOk) onOk();
    return;
  }

  setLobbyChannel(socket.channel("lobby"));

  lobbyChannel.on("init", (payload) => {
    const store = getStore();
    store.setAgents(payload.agents || []);
    store.setArchivedAgents(payload.archived_agents || []);
    store.setBrokenAgents(payload.broken_agents || []);
    store.applyAgentStatuses(payload.broken_agents || []);
    store.setModels(payload.models || []);
    store.setVocations(payload.vocations || []);
    store.setProviders(payload.providers || []);
    store.setDeletedProviders(payload.deleted_providers);
    store.setSpaces(payload.spaces || []);
    store.setArchivedSpaces(payload.archived_spaces || []);
    store.setPausedSpaces(payload.paused_space_ids || []);
    // The space-wide job lists (#225): one entry per visible space, empty ones
    // included, so a page load renders what is already running without waiting
    // for the next change.
    for (const entry of payload.space_jobs || []) {
      if (entry?.space_id != null) {
        store.setSpaceJobs(entry.space_id, entry.jobs ?? []);
      }
    }
    store.setBlueprints(payload.blueprints || []);
    store.setSuggestedName(payload.suggested_name);
    // Server defaults: the level "default" stands for and the max-tool-calls fallback.
    store.setDefaultThinkingEffort(payload.default_thinking_effort ?? null);
    store.setDefaultMaxToolCalls(payload.default_max_tool_calls ?? null);
    if (payload.current_user !== undefined) {
      store.setCurrentUser(payload.current_user);
    }
    if (payload.invites !== undefined) {
      store.setInvites(payload.invites || []);
    }
  });

  lobbyChannel.on("invite:created", (invite) => {
    const store = getStore();
    store.setInvites([invite, ...store.invites]);
    store.setInvitesError(null);
  });

  lobbyChannel.on("invite:revoked", (payload) => {
    const store = getStore();
    if (payload?.id !== undefined) {
      store.setInvites(store.invites.filter((i) => i.id !== payload.id));
    }
    store.setInvitesError(null);
  });

  lobbyChannel.on("broken_agents_updated", (payload) => {
    const store = getStore();
    store.setBrokenAgents(payload.broken_agents || []);
    store.applyAgentStatuses(payload.broken_agents || []);
  });

  lobbyChannel.on("agent:created", (payload) => {
    getStore().addAgent(payload);
  });

  // A stop is carried as the row's status (#73). The frame is emitted by the
  // agent itself as it dies, so for an archived agent it can arrive *after*
  // `agent:archived` — `markAgentStopped` only touches rows still in the active
  // list, which is what makes that ordering harmless instead of a
  // resurrection.
  lobbyChannel.on("agent:stopped", (payload) => {
    if (payload?.name != null && payload?.space_id != null) {
      getStore().markAgentStopped(payload);
    }
  });

  lobbyChannel.on("agent:archived", (payload) => {
    if (payload?.name != null && payload?.space_id != null) {
      getStore().archiveAgent(payload);
    }
  });

  lobbyChannel.on("agent:unarchived", (payload) => {
    if (payload?.name != null && payload?.space_id != null) {
      getStore().unarchiveAgent(payload);
    }
  });

  lobbyChannel.on("space:created", (payload) => {
    if (payload?.space) {
      getStore().addSpace(payload.space);
    }
  });

  lobbyChannel.on("space:archived", (payload) => {
    if (payload?.space_id != null) {
      getStore().archiveSpace(payload.space_id);
    }
  });

  // An environment edit is in progress, so the space's work is held: turns and
  // tool calls wait until it finishes. Every session that can see the space gets
  // this, which is what lets a second browser show the banner.
  lobbyChannel.on("space:paused", (payload) => {
    if (payload?.space_id != null) {
      getStore().setSpacePaused(payload.space_id, true);
    }
  });

  lobbyChannel.on("space:resumed", (payload) => {
    if (payload?.space_id != null) {
      getStore().setSpacePaused(payload.space_id, false);
    }
  });

  // A space's environment was edited. The frame carries the *whole* space (the
  // server broadcasts the row), so the store replaces its copy rather than
  // patching one field — another session of the same user then shows every
  // edited value, not just the one it knows about.
  lobbyChannel.on("space:updated", (payload) => {
    const space = payload?.space;
    if (space?.id != null) {
      getStore().updateSpace(space);
    }
  });

  lobbyChannel.on("space:unarchived", (payload) => {
    if (payload?.space_id != null) {
      getStore().unarchiveSpace(payload.space_id);
    }
  });

  lobbyChannel.on("agent:updated", (payload) => {
    const { name, model, max_tool_calls } = payload ?? {};
    if (name && model)
      getStore().applyAgentModelUpdate(name, model, max_tool_calls);
  });

  // A space-scoped status frame (#53). Only spaces this client is
  // subscribed to deliver it, so a frame for an unknown agent is a no-op.
  lobbyChannel.on("agent:status", (payload) => {
    if (
      payload?.name != null &&
      payload?.space_id != null &&
      payload?.status != null
    ) {
      getStore().applyAgentStatus(payload);
    }
  });

  // An agent's running background-job count (#175). A space-scoped frame like
  // `agent:status`, and separate from it because a job starting or finishing
  // does not change the agent's status.
  lobbyChannel.on("agent:jobs", (payload) => {
    if (payload?.name != null && payload?.space_id != null) {
      getStore().applyAgentJobs(payload);
    }
  });

  // The space-wide job list (#225): every agent's jobs in one space, pushed
  // whenever any of them changes — the namespace-lost marking included, so a
  // job that dies with the space's holder (#224) leaves the list without the
  // viewer joining its owner's channel. A space-scoped frame like agent:jobs.
  lobbyChannel.on("space:jobs", (payload) => {
    if (payload?.space_id != null && Array.isArray(payload.jobs)) {
      getStore().setSpaceJobs(payload.space_id, payload.jobs);
    }
  });

  // One note with a human at one end (`Nest.Notes`), which every `user_notes`
  // insert broadcasts on its space's topic — the topic this channel subscribed
  // to for every space the user can see, so a frame for another space never
  // arrives. The server has already dropped a note between two other humans
  // (`Nest.Notes.for_user?/2`); the feed's store keeps it if that space's feed
  // is open, and drops it otherwise (its next read fetches the whole list).
  lobbyChannel.on("user_note:created", (payload) => {
    if (payload?.note) {
      getStore().appendSpaceNote(payload.note);
    }
  });

  lobbyChannel.on("models_updated", (payload) => {
    getStore().setModels(payload.models || []);
  });

  lobbyChannel.on("providers_updated", (payload) => {
    getStore().setProviders(payload.providers || []);
    getStore().setDeletedProviders(payload.deleted_providers);
  });

  // Cache stats are broadcast by every `clear_probe_cache` (so a second
  // admin's clear refreshes this GUI too) and are also carried by the
  // replies to `probe_cache_stats` / `clear_probe_cache`.
  lobbyChannel.on("probe_cache_stats", (payload) => {
    getStore().setProbeCacheStats(payload?.stats);
  });

  lobbyChannel
    .join()
    .receive("ok", () => {
      // The server answers lobby pushes only from here on: a page whose first
      // read is one of them waits for this flag (`SpaceFeed`).
      getStore().setLobbyJoined(true);
      if (onOk) onOk();
    })
    .receive("error", (err) => {
      console.error("Lobby channel join error:", err);
      if (onError) onError(err);
    });
}

/**
 * Leave lobby channel
 */
export function leaveLobby() {
  if (lobbyChannel) {
    lobbyChannel.leave();
    clearLobbyChannel();
    getStore().setLobbyJoined(false);
  }
}

/**
 * Create a new space (with its root agent) via the lobby.
 */
export function createSpace(model, vocationSlug, onOk, onError, opts = {}) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  const payload = { model };
  if (vocationSlug) payload.vocation = vocationSlug;
  if (opts.name) payload.name = opts.name;
  if (opts.slug) payload.slug = opts.slug;
  if (opts.blueprint_id) payload.blueprint_id = opts.blueprint_id;
  if (opts.agent_name) payload.agent_name = opts.agent_name;
  if (typeof opts.network_access === "boolean") {
    payload.network_access = opts.network_access;
  }
  if (typeof opts.context_warnings === "boolean") {
    payload.context_warnings = opts.context_warnings;
  }
  if (opts.sandbox_backend) payload.sandbox_backend = opts.sandbox_backend;
  const max = opts.max_tool_calls;
  if (Number.isInteger(max)) payload.max_tool_calls = max;
  // A workspace is the space's, and `Space.create_changeset/2` requires one, so
  // dropping this field made every create fail with `workspace_required` no
  // matter what the form said.
  if (opts.workspace_path) payload.workspace_path = opts.workspace_path;
  if (opts.shared) payload.shared = true;

  lobbyChannel
    .push("create_space", payload)
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Archive a space (hide it from the main space list).
 */
export function archiveSpace(spaceId, onOk, onError) {
  if (!lobbyChannel) return;
  lobbyChannel
    .push("archive_space", { space_id: spaceId })
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Edit a space's **environment**: its workspace, its network access and its
 * sandbox backend — plus the one setting the same dialog carries that is not
 * the environment, its context warnings.
 *
 * One push for the three because they are one decision: every agent in the
 * space inherits them, and the server tells the live ones about the change
 * (`Agent.space_changed/2`). Nothing is restarted; a *backend* change releases
 * this space's container, so its agents' `/tmp` (offloads, background-job logs)
 * and any running background job go with it — the dialog says so before the
 * save.
 *
 * `context_warnings` is written on its own server-side (nothing about it reaches
 * the sandbox), and takes effect as each agent starts.
 *
 * The reply is the values that are now in force, with string keys. The whole
 * space arrives separately, as a `space:updated` frame, and that is what updates
 * the store.
 */
export function editSpace(spaceId, values, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  const payload = {
    space_id: spaceId,
    workspace_path: values.workspace_path,
    network_access: values.network_access,
    sandbox_backend: values.sandbox_backend,
    context_warnings: values.context_warnings,
    max_agents: values.max_agents,
    default_max_tool_calls: values.default_max_tool_calls ?? null,
  };

  // The second push of a two-phase edit: the user has seen what the first one
  // would stop and said yes. Absent on the first push, which is what makes the
  // server answer `confirmation_required` rather than saving.
  if (values.confirm) payload.confirm = true;

  lobbyChannel
    .push("edit_space", payload)
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Say no to a space edit, releasing the pause the preview took.
 *
 * The first `edit_space` push holds the space's latch (`Nest.Agents.SpaceGate`)
 * so nothing can start in it while the user decides. Cancelling is therefore not
 * just "close the dialog": it has to tell the server, or the space stays paused
 * until the claim's TTL expires. The server releases only a claim this session
 * owns, so a stray push cannot unpause another session's edit.
 */
export function cancelEditSpace(spaceId, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("cancel_edit_space", { space_id: spaceId })
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Restore an archived space to the main space list.
 */
export function unarchiveSpace(spaceId, onOk, onError) {
  if (!lobbyChannel) return;
  lobbyChannel
    .push("unarchive_space", { space_id: spaceId })
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Restore an archived agent to its space's active list.
 */
export function unarchiveAgent(name, spaceId, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("unarchive_agent", { name, space_id: spaceId })
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Archive an agent: stop it and move it — and everything below it — into the
 * space's `Archived` group.
 *
 * The confirmation is the caller's (`ConfirmArchiveAgentDialog`), because a stop
 * is not just a hide: the agent's `/tmp/<name>/` scratch directory is removed
 * with the process, and that part is irreversible. The rows come back with
 * `unarchiveAgent`; the directory does not.
 *
 * Nothing is applied to the store from here: the server broadcasts
 * `agent:archived` for every agent it archived, and `channels.js` moves the rows.
 */
export function archiveAgent(name, spaceId, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("archive_agent", { name, space_id: spaceId })
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Ask the lobby for a unique, readable space-name suggestion.
 */
export function suggestSpaceName(onOk) {
  if (!lobbyChannel) return;
  lobbyChannel.push("suggest_space_name", {}).receive("ok", (resp) => {
    if (resp?.name) {
      getStore().setSuggestedName(resp.name);
      if (onOk) onOk(resp.name);
    }
  });
}

/**
 * Request a server-side rescan of the model catalog.
 *
 * `onOk` receives the server's reply: `{ scan_id, pending, failed }`. The scan
 * is finished either way — the button must be re-enabled — but `pending` names
 * the providers that never answered and `failed` the ones whose fetch errored,
 * and either means the catalog it produced may be missing models.
 */
export function rescanModels(onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("rescan_models", {})
    .receive("ok", (resp) => {
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Save the configured providers/models to `local.toml` (admin-only
 * server-side). `providers` is the full list of provider maps the GUI
 * edits; the server persists it and broadcasts `providers_updated` +
 * `models_updated` on success.
 */
export function saveProviders(providers, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("save_providers", { providers })
    .receive("ok", () => {
      if (onOk) onOk();
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Ask the lobby for the multimodal probe cache's stats (admin-only
 * server-side). The reply carries `{entries, oldest_age_s, path}`; it is
 * stored rather than handed back, so the page reads one source of truth
 * (`probeCacheStats`) whether the stats arrived as a reply or as a
 * broadcast.
 */
export function requestProbeCacheStats(onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("probe_cache_stats", {})
    .receive("ok", (resp) => {
      getStore().setProbeCacheStats(resp?.stats);
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Clear the persisted multimodal probe cache (admin-only server-side,
 * idempotent). The reply carries the post-clear stats and the lobby
 * broadcasts them to every session; a reply without stats stores `null`
 * so the GUI says "state unknown" instead of leaving pre-clear numbers
 * on screen for a cache that is now empty.
 *
 * Nothing about a scan in flight is touched: a verdict a probe settles
 * after the clear is written normally.
 */
export function clearProbeCache(onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("clear_probe_cache", {})
    .receive("ok", (resp) => {
      getStore().setProbeCacheStats(resp?.stats);
      if (onOk) onOk(resp);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Change the LLM model of an agent at runtime.
 */
export function changeAgentModel(name, spaceId, model, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  const payload = {
    name,
    space_id: spaceId,
    model: {
      name: model.name,
      provider: model.provider ?? null,
      thinking_level: model.thinking_level ?? null,
    },
  };

  lobbyChannel
    .push("change_model", payload)
    .receive("ok", () => {
      if (onOk) onOk();
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Edit an agent's model, thinking level and max tool calls via the lobby's
 * `edit_agent` action. A workspace is a *space* property, edited on the space.
 */
export function editAgent(name, spaceId, model, maxToolCalls, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  const payload = {
    name,
    space_id: spaceId,
    model: {
      name: model.name,
      provider: model.provider ?? null,
      thinking_level: model.thinking_level ?? null,
    },
  };
  // `undefined` leaves the override alone; `null` clears it (inherit).
  if (maxToolCalls !== undefined) payload.max_tool_calls = maxToolCalls;

  lobbyChannel
    .push("edit_agent", payload)
    .receive("ok", () => {
      if (onOk) onOk();
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Spawn an agent in a space by hand (#209) — a peer of the space's root.
 *
 * The payload is built by the caller and passed through: `space_id` always, and
 * `name`, `vocation`, `model` only when the operator chose them. Omitted is not
 * the same as empty here — a blank name means "generate one", so it must not
 * arrive as `""`, and an unchosen model means "the server's default", so it must
 * not arrive as a half-built map.
 *
 * The reply carries the spawned agent's `name` and is handed to `onOk`. Nothing
 * is added to the store from here: the server broadcasts `agent_created`, and
 * `channels.js` applies it, so a push that succeeded and a frame that arrived
 * cannot disagree about what exists.
 */
export function spawnAgent(payload, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("spawn_agent", payload)
    .receive("ok", (reply) => {
      if (onOk) onOk(reply);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Clone an agent as it was at one of its messages (#238).
 *
 * `index` is the message the button was on: the clone shares the parent's
 * sequence up to and including it, and owns no messages of its own. It is the
 * same clone whether or not the parent has compacted since, which is the
 * server's (`Nest.Agents.Agent.ManualFork`), not this function's.
 *
 * The reply carries the new agent's name, which the server generated — the
 * caller navigates to it. Nothing is added to the store from here: the spawn
 * path broadcasts `agent:created`, and `channels.js` applies it, so a push that
 * succeeded and a frame that arrived cannot disagree about what exists.
 */
export function cloneAgent(name, spaceId, index, onOk, onError) {
  if (!lobbyChannel) {
    if (onError) onError(new Error("Not connected to lobby"));
    return;
  }

  lobbyChannel
    .push("clone_agent", { name, space_id: spaceId, index })
    .receive("ok", (reply) => {
      if (onOk) onOk(reply);
    })
    .receive("error", (err) => {
      if (onError) onError(err);
    });
}

/**
 * Issue a fresh invite via the lobby channel. No callback signature —
 * the InvitesPage reads `invites` / `invitesError` from `useStore`.
 */
export function createInvite() {
  if (!lobbyChannel) {
    useStore.getState().setInvitesError("Not connected to lobby");
    return;
  }

  lobbyChannel.push("create_invite", {}).receive("error", (err) => {
    const message =
      err && typeof err === "object" && "error" in err
        ? err.error
        : "Failed to create invite";
    useStore.getState().setInvitesError(message);
  });
}

/**
 * Revoke an existing invite via the lobby channel.
 */
export function revokeInvite(id) {
  if (!lobbyChannel) {
    useStore.getState().setInvitesError("Not connected to lobby");
    return;
  }

  lobbyChannel.push("revoke_invite", { id }).receive("error", (err) => {
    const message =
      err && typeof err === "object" && "error" in err
        ? err.error
        : "Failed to revoke invite";
    useStore.getState().setInvitesError(message);
  });
}
