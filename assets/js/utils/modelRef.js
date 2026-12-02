/**
 * A model's identity in the browser: the `"provider/name"` reference string.
 *
 * Two providers may serve the same model name, so the name alone does not say
 * which endpoint — or which capability claim — a selection means. The catalog
 * (`Nest.Models.list/0`) carries one entry per `{provider, name}` pair, and this
 * is that pair as one string.
 *
 * The spelling is the one the server already uses for a model reference:
 * `models-list` prints `"provider/name"`, and `agents-spawn`'s `model` argument
 * accepts it (`Nest.Agents.Agent.SubAgent`, split on the **first** slash so a
 * model name that itself contains slashes survives). Provider names therefore
 * may not contain a slash — `Nest.DotConfig.FieldValidation.provider_name/1`
 * refuses one at load.
 *
 * The reference is not injective on its own: `{provider: "a", name: "b/c"}` and
 * `{provider: null, name: "a/b/c"}` both spell `"a/b/c"`. That is unobservable
 * here because every catalog entry carries a provider, so only the first shape
 * is ever an *option*; the second can only be an agent's legacy selection, and
 * `findModel` resolves it to the entry whose provider is `a` — the same endpoint
 * the legacy row was already talking to.
 */

/**
 * The reference string for a model entry, or for a persisted model map
 * (`{name, provider, thinking_level}`).
 *
 * A map with no provider yields its bare name: it can still be found when one
 * provider serves that name, and is deliberately not found when several do
 * (`findModel`), because picking one silently is the bug this identity removes.
 */
export function modelRef(model) {
  if (!model?.name) return "";
  return model.provider ? `${model.provider}/${model.name}` : model.name;
}

/**
 * The catalog entry a reference names, or `undefined`.
 *
 * A `"provider/name"` reference matches that provider's entry and only that one.
 * A bare name matches only when **exactly one** entry has it: several is
 * `undefined`, which callers render as "nothing selected" and require the user
 * to choose, rather than resolving to whichever entry came first.
 *
 * The split is on the first slash, so a model name that contains slashes survives
 * (`"alpha/vllm/Qwen3.5"`). A model with *no* provider whose name contains a
 * slash produces that same shape — `modelRef` writes just the name — so a pair
 * that matches nothing falls back to the whole reference as a name, under the
 * same exactly-one rule. That cannot weaken the ambiguity rule above: a bare
 * name served twice is still `undefined`.
 */
export function findModel(models, ref) {
  const list = models || [];
  if (!ref) return undefined;

  const slash = ref.indexOf("/");

  if (slash > 0) {
    const provider = ref.slice(0, slash);
    const name = ref.slice(slash + 1);
    const hit = list.find((m) => m.provider === provider && m.name === name);
    if (hit) return hit;
  }

  const matches = list.filter((m) => m.name === ref);
  return matches.length === 1 ? matches[0] : undefined;
}

/**
 * The model name inside a reference, for the one case with no catalog entry to
 * read it from: the New Space form's `gpt-4` fallback, offered when the catalog
 * is empty. A reference's provider half is everything before the first slash.
 */
export function modelNameFromRef(ref) {
  if (!ref) return "";
  const slash = ref.indexOf("/");
  return slash > 0 ? ref.slice(slash + 1) : ref;
}

/**
 * The label a picker shows for an entry. The provider suffix is what makes two
 * entries with the same model name tell themselves apart.
 */
export function modelLabel(model) {
  if (!model?.name) return "";
  return model.provider ? `${model.name} (${model.provider})` : model.name;
}
