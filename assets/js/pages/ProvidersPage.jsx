/**
 * Providers admin screen (admin-only). Lists the configured LLM
 * providers and their models, lets the user add/edit/delete them, and
 * a Save button persists the full set to `~/.config/nest/local.toml`
 * (never `config.toml`). Setting a provider's "Auto-discover models"
 * flag lets the runtime discover its models from the `/models` endpoint.
 *
 * The page also carries the multimodal probe cache's status panel and a
 * "Rescan providers" button (`ProbeCachePanel`), since the cache is a
 * consequence of scanning: the panel shows what the last scans learned
 * and clearing it is what makes the next scan re-probe.
 */

import { useEffect, useState } from "react";
import { Navigate } from "react-router-dom";
import { useStore } from "../store";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import {
  requestProbeCacheStats,
  rescanModels,
  saveProviders,
} from "../channels";
import { ProbeCachePanel } from "../components/ProbeCachePanel";
import { ProviderEditor } from "../components/ProviderEditor";
import { ScanPendingNotice } from "../components/ScanPendingNotice";
import { emptyProvider, makeId } from "../components/providerConstants";
import { errorText } from "../utils/errorText";

export function ProvidersPage() {
  const providers = useStore((state) => state.providers);
  const deletedProviders = useStore((state) => state.deletedProviders);
  const isAdmin = useStore((state) => state.currentUser?.is_admin);

  useDocumentTitle(["Providers"]);

  // Seed the editable draft immediately so the first render already
  // carries stable ids (the effect below keeps it in sync with the
  // store's provider list). Store-seeded providers/models come back
  // without ids.
  const [draft, setDraft] = useState(() => assignIds(providers));
  const [saving, setSaving] = useState(false);
  const [isRescanning, setIsRescanning] = useState(false);
  // The last finished rescan's reply, so the page can say what that scan did
  // not learn. `null` until one finishes; cleared when a new one starts.
  const [rescanReply, setRescanReply] = useState(null);
  const [error, setError] = useState(null);

  // Re-seed the editable draft whenever the store's provider list
  // changes (initial lobby `init`, or a `providers_updated` broadcast
  // after a successful save elsewhere). Store-seeded providers/models
  // get a stable client-side `id` used purely as a React key so that
  // editing a name doesn't remount the editor and drop focus. The ids
  // persist across edits because this effect only re-runs when the
  // store's `providers` reference changes.
  useEffect(() => {
    setDraft(assignIds(providers));
  }, [providers]);

  if (!isAdmin) {
    return <Navigate to="/spaces" replace />;
  }

  const updateProvider = (idx, provider) =>
    setDraft(draft.map((p, i) => (i === idx ? provider : p)));

  const removeProvider = (idx) => setDraft(draft.filter((_, i) => i !== idx));
  const addProvider = () => setDraft([...draft, emptyProvider()]);

  const handleSave = () => {
    setSaving(true);
    setError(null);

    saveProviders(
      toPayload(draft),
      () => setSaving(false),
      (err) => {
        setError(errorText(err, "Failed to save provider config"));
        setSaving(false);
      },
    );
  };

  // The server holds the `rescan_models` push open until the scan is
  // genuinely complete, so the reply — not the per-provider
  // `models_updated` partials — is what ends the spinner. A completed
  // scan has probed every model it did not already have a cached verdict
  // for, so the panel's numbers are stale from that moment on and get
  // re-fetched here. The reply also says what the scan is missing
  // (`pending` providers that never answered, `failed` providers whose fetch
  // errored), which the notice under the panel reports: the scan is over
  // either way, but a catalog missing providers is not a whole one.
  const handleRescanModels = () => {
    setIsRescanning(true);
    setRescanReply(null);
    setError(null);

    rescanModels(
      (reply) => {
        setIsRescanning(false);
        setRescanReply(reply ?? {});
        requestProbeCacheStats();
      },
      (err) => {
        setIsRescanning(false);
        setError(errorText(err, "Failed to rescan providers"));
      },
    );
  };

  return (
    <div className="max-w-3xl mx-auto py-6 sm:py-12">
      <div className="mb-6 sm:mb-8">
        <h1 className="text-2xl font-bold text-gray-900 mb-1">Providers</h1>
        <p className="text-sm text-gray-600">
          Configure LLM providers and their models. Saving writes to{" "}
          <code className="text-gray-800">~/.config/nest/local.toml</code> and
          leaves <code className="text-gray-800">config.toml</code> untouched.
        </p>
      </div>

      <DeletedProviders deleted={deletedProviders} />

      <ProbeCachePanel
        isRescanning={isRescanning}
        onRescan={handleRescanModels}
      />

      <ScanPendingNotice reply={rescanReply} className="mb-6" />

      {error && (
        <div className="mb-6 p-4 bg-red-50 border border-red-200 rounded-lg">
          <p className="text-red-700 text-sm">{error}</p>
        </div>
      )}

      <div className="space-y-4">
        {draft.map((provider, idx) => (
          <ProviderEditor
            key={provider.id}
            provider={provider}
            onChange={(p) => updateProvider(idx, p)}
            onRemove={() => removeProvider(idx)}
          />
        ))}

        {draft.length === 0 && (
          <p className="text-sm text-gray-400 text-center py-8">
            No providers configured. Add one below.
          </p>
        )}
      </div>

      <div className="mt-6 flex items-center justify-between gap-3">
        <button
          type="button"
          onClick={addProvider}
          disabled={saving}
          className="px-4 py-2 rounded-lg text-sm font-medium text-blue-700 border border-blue-300 hover:bg-blue-50 transition-colors"
        >
          + Add provider
        </button>
        <button
          type="button"
          onClick={handleSave}
          disabled={saving}
          className="px-4 py-2 rounded-lg text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 transition-colors disabled:opacity-50"
        >
          {saving ? "Saving..." : "Save"}
        </button>
      </div>
    </div>
  );
}

/**
 * The providers `local.toml` records as deleted: the merge drops them even
 * though `config.toml` still defines them.
 *
 * This line exists because the alternative is a provider that is simply not
 * there. A save from a stale tab records as deleted every provider its payload
 * did not carry — including one the operator added to `config.toml` afterwards —
 * and with nothing on screen saying so, the only clue is that it vanished.
 *
 * `null` is "the server has not said", not "none deleted", so it renders as an
 * explicit unknown rather than as the empty list (the same rule the probe-cache
 * panel follows).
 */
function DeletedProviders({ deleted }) {
  if (deleted == null) {
    return (
      <p className="mb-6 text-sm text-red-600">
        The server did not report which providers are removed here.
      </p>
    );
  }

  if (deleted.length === 0) return null;

  return (
    <p className="mb-6 text-sm text-gray-600">
      Removed here (still in <code className="text-gray-800">config.toml</code>
      ): {deleted.join(", ")}
    </p>
  );
}

// Assign a stable client-side `id` to any provider/model that doesn't
// already have one (store-seeded providers come back without ids).
// Used purely as a React key so name edits don't remount editors.
//
// `previous_name` is the name the row was seeded under, kept so a rename can
// carry the provider's api key: the browser never receives the key (#202), so
// the server has to be told which stored key belongs to the renamed provider.
function assignIds(providers) {
  return providers.map((provider) => ({
    ...provider,
    id: provider.id ?? makeId(),
    previous_name: provider.name ?? "",
    models: (provider.models || []).map((model) => ({
      ...model,
      id: model.id ?? makeId(),
    })),
  }));
}

// The provider payload: the draft minus what is client-only, plus the api key's
// three explicit states.
//
// The key is write-only (#202): `has_api_key` comes back, the value never does,
// so the draft's `api_key` is only what the operator typed in this session. A
// non-empty value replaces it, `clear_api_key` removes it, and an omitted
// `api_key` keeps what is on disk. Nothing is inferred — `api_key: ""` would be
// indistinguishable from "clear", and "absent means empty" would wipe every key
// on every save.
function toPayload(providers) {
  return providers.map(
    ({
      id: _providerId,
      has_api_key: _hasApiKey,
      previous_name,
      api_key,
      clear_api_key,
      models,
      ...rest
    }) => {
      const provider = {
        ...rest,
        models: (models || []).map(({ id: _modelId, ...model }) => model),
      };

      // Only when it differs: a rename is the same provider, and the stored key
      // is found under the old name.
      if (previous_name && previous_name !== rest.name) {
        provider.previous_name = previous_name;
      }

      if (clear_api_key) {
        provider.clear_api_key = true;
      } else if (api_key) {
        provider.api_key = api_key;
      }

      return provider;
    },
  );
}
