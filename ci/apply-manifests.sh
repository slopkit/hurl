#!/usr/bin/env bash
# Apply Kubernetes objects in parallel. Namespaces are provisioned by the
# privileged Push provisioner before the job runs; a deploy credential has no
# cluster scope and never creates or deletes a Namespace.
#
# After a good rollout, prune_after_rollout deletes what left deploy.nix.
set -euo pipefail

manifest_items() {
  local file="$1"
  if jq -e '.kind == "List"' "$file" >/dev/null 2>&1; then
    jq -c '.items[]'
  elif jq -e 'type == "array"' "$file" >/dev/null 2>&1; then
    jq -c '.[]'
  else
    jq -c '.'
  fi <"$file"
}

apply_one_manifest() {
  local file="$1"
  local err ns

  if err="$(kubectl apply -f "$file" 2>&1)"; then
    printf '%s\n' "$err"
    return 0
  fi
  printf '%s\n' "$err" >&2

  ns="$(jq -r '.metadata.namespace // empty' "$file")"
  if [ -n "$ns" ] && grep -Fq "namespaces \"${ns}\" not found" <<<"$err"; then
    echo "ERROR: namespace ${ns} is not provisioned. Run the Push provisioner for this app" >&2
    echo "  (see docs/guide.md#deploy-credentials-and-provisioning) before deploying." >&2
  fi
  return 1
}

apply_k8s_manifests() {
  local manifest="${1:?manifest path required}"
  local dir item i=0 pids=() ec=0 file

  if [ -d "$manifest" ]; then
    kubectl apply -f "$manifest"
    return
  fi

  dir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf $(printf '%q' "$dir")" RETURN

  while IFS= read -r item; do
    [ -n "$item" ] || continue
    if [ "$(jq -r '.kind' <<<"$item")" = "Namespace" ]; then
      continue
    fi
    i=$((i + 1))
    file="${dir}/${i}.json"
    printf '%s\n' "$item" >"$file"
    apply_one_manifest "$file" &
    pids+=("$!")
  done < <(manifest_items "$manifest")

  if [ "${#pids[@]}" -eq 0 ]; then
    echo "ERROR: no namespaced resources to apply in $manifest" >&2
    return 1
  fi

  for pid in "${pids[@]}"; do
    wait "$pid" || ec=1
  done
  return "$ec"
}

# --- Removing what left deploy.nix -------------------------------------------
#
# Every object the modules emit carries PUSH_APP_LABEL=<namespace>
# (modules/backends/kubernetes/default.nix). After a good rollout the deploy
# deletes an object that is not in the manifest it just applied, and only when
# every one of these holds:
#   - its kind is in PUSH_PRUNE_KINDS: what the manifest can make again. Never a
#     PersistentVolumeClaim, S3Bucket or Database (they hold data), a
#     ServiceAccount or a Namespace.
#   - it is in the app's namespace and carries the label with that namespace as
#     value, so an object another deploy or a person made is out of reach, and
#     so is one from before the label.
#   - `kubectl apply` made it (the last-applied annotation). A Secret that
#     cert-manager or an operator writes has none, even where a label was
#     copied onto it, and the pull secret and token Secrets carry no label.
#   - nothing owns it (ownerReferences), so an operator's objects stay.
# `kubectl apply --prune` applies by the same rules, but it applies every
# object once more after the wait, which can undo a deploy that landed in
# between, and the flag is still alpha. This lists and deletes only.
PUSH_APP_LABEL="push.slopkit.dev/app-name"
PUSH_APPLIED_ANNOTATION="kubectl.kubernetes.io/last-applied-configuration"
# Kind:kubectl resource.
PUSH_PRUNE_KINDS=(
  Deployment:deployments.apps
  Service:services
  ConfigMap:configmaps
  Secret:secrets
  Ingress:ingresses.networking.k8s.io
  Middleware:middlewares.traefik.io
)

prune_resources() {
  local entry out=()
  for entry in "${PUSH_PRUNE_KINDS[@]}"; do
    out+=("${entry#*:}")
  done
  (IFS=,; printf '%s' "${out[*]}")
}

# {"Deployment": "deployments.apps", ...}
prune_kinds_json() {
  local entry
  for entry in "${PUSH_PRUNE_KINDS[@]}"; do
    jq -n --arg kind "${entry%%:*}" --arg resource "${entry#*:}" '{($kind): $resource}'
  done | jq -s 'add'
}

# The manifest's objects as a JSON array of "Kind/name". Fails, so nothing is
# deleted, unless the manifest holds objects, one of them a Deployment or an
# S3Bucket (every app has one), and every one lives in the app's namespace and
# carries the label: that is a complete manifest of a deploy of this version,
# not an empty file, a half one or one from a Push without the label.
prune_manifest_keys() {
  local manifest="$1" ns="$2"
  manifest_items "$manifest" | jq -s -e --arg ns "$ns" --arg label "$PUSH_APP_LABEL" '
    map(select(.kind != "Namespace")) as $items
    | if ($items | length) == 0 then error("the manifest has no objects")
      elif any($items[]; .metadata.namespace != $ns or .metadata.labels[$label] != $ns)
      then error("an object is outside the namespace or lacks the label")
      elif any($items[]; .kind == "Deployment" or .kind == "S3Bucket") | not
      then error("the manifest has no Deployment or S3Bucket")
      else [$items[] | "\(.kind)/\(.metadata.name)"] end'
}

# Stale objects as TSV: kind, name, kubectl resource.
prune_stale_objects() {
  jq -r --argjson keep "$1" --argjson kinds "$2" --arg ns "$3" --arg label "$PUSH_APP_LABEL" \
    --arg applied "$PUSH_APPLIED_ANNOTATION" '
    .items[]
    | select(.kind | in($kinds))
    | select(.metadata.namespace == $ns and .metadata.labels[$label] == $ns)
    | select(.metadata.deletionTimestamp == null)
    | select((.metadata.ownerReferences // []) | length == 0)
    | select((.metadata.annotations // {}) | has($applied))
    | select("\(.kind)/\(.metadata.name)" | IN($keep[]) | not)
    | [.kind, .metadata.name, $kinds[.kind]] | @tsv'
}

# Objects of the kinds above that a Push deploy made (kubectl apply, kubenix's
# annotation), that are not in the manifest and do not carry the label: made
# before deploys labelled their objects. They stay; a person decides.
prune_leftover_objects() {
  jq -r --argjson keep "$1" --argjson kinds "$2" --arg ns "$3" --arg label "$PUSH_APP_LABEL" \
    --arg applied "$PUSH_APPLIED_ANNOTATION" '
    .items[]
    | select(.kind | in($kinds))
    | select(.metadata.namespace == $ns and .metadata.labels[$label] != $ns)
    | select(.metadata.deletionTimestamp == null)
    | select((.metadata.ownerReferences // []) | length == 0)
    | select((.metadata.annotations // {}) | has($applied) and has("kubenix/project-name"))
    | select("\(.kind)/\(.metadata.name)" | IN($keep[]) | not)
    | "\(.kind)/\(.metadata.name)"'
}

# prune_removed_objects <manifest> <namespace>
# Fails, with nothing deleted, when the manifest cannot be trusted or the
# cluster cannot be read; fails after trying all of them when a delete fails.
# The lists go from kubectl straight into jq: they hold Secrets, which never
# reach a file or the log.
prune_removed_objects() {
  local manifest="${1:-}" ns="${2:-}"
  local keep kinds stale leftovers line kind name resource failed=0

  if [ ! -f "$manifest" ] || [ -z "$ns" ]; then
    echo "ERROR: no manifest file (${manifest:-none}) or namespace (${ns:-none}); nothing is pruned" >&2
    return 1
  fi
  if ! keep="$(prune_manifest_keys "$manifest" "$ns" 2>/dev/null)"; then
    echo "ERROR: the manifest is empty, has no workload or is not labelled ${PUSH_APP_LABEL}=${ns} on every object; nothing is pruned" >&2
    return 1
  fi
  kinds="$(prune_kinds_json)"

  if ! stale="$(kubectl get "$(prune_resources)" -n "$ns" -l "${PUSH_APP_LABEL}=${ns}" -o json \
    | prune_stale_objects "$keep" "$kinds" "$ns" 2>/dev/null)"; then
    echo "ERROR: cannot list the objects of ${ns}; nothing is pruned" >&2
    return 1
  fi

  if [ -z "$stale" ]; then
    echo "Nothing to prune: every labelled object of ${ns} is still in deploy.nix."
  fi
  while IFS=$'\t' read -r kind name resource; do
    [ -n "$kind" ] || continue
    if [ "${PUSH_PRUNE:-}" = dry-run ]; then
      echo "would prune ${kind}/${name} (no longer in deploy.nix; PUSH_PRUNE=dry-run)"
    elif kubectl delete "$resource" "$name" -n "$ns" --ignore-not-found >/dev/null; then
      echo "pruned ${kind}/${name} (no longer in deploy.nix)"
    else
      echo "ERROR: could not delete ${kind}/${name}" >&2
      failed=1
    fi
  done <<<"$stale"

  if leftovers="$(kubectl get "$(prune_resources)" -n "$ns" -l "${PUSH_APP_LABEL}!=${ns}" -o json 2>/dev/null \
    | prune_leftover_objects "$keep" "$kinds" "$ns" 2>/dev/null)" && [ -n "$leftovers" ]; then
    echo "Leftovers in ${ns}: not in deploy.nix, made before deploys labelled their objects. Not deleted; check each and delete it by hand:"
    while IFS= read -r line; do
      echo "  $line"
    done <<<"$leftovers"
  fi
  return "$failed"
}

# prune_after_rollout <manifest> <namespace>
# Needs wait_rollout_loaded (wait-rollout.sh). Never fails the deploy: a rollout
# that is not ready leaves everything as it is, and a prune that fails says so
# loudly, because the rollout it follows is good.
#   PUSH_PRUNE=off      removes nothing (a CI/CD variable turns it off for a project or a group)
#   PUSH_PRUNE=dry-run  says what it would remove
prune_after_rollout() {
  local manifest="${1:-}" ns="${2:-}"

  echo ""
  case "${PUSH_PRUNE:-}" in
    0 | false | no | off)
      echo "--- PUSH_PRUNE=${PUSH_PRUNE}: not removing what left deploy.nix ---"
      return 0
      ;;
  esac
  echo "--- Waiting for the rollout, then removing what left deploy.nix ---"
  if ! wait_rollout_loaded; then
    echo "NOT PRUNING: the rollout of ${ns} is not ready. Objects that left deploy.nix stay until a deploy whose rollout is ready." >&2
    return 0
  fi
  if ! prune_removed_objects "$manifest" "$ns"; then
    {
      echo "=== PRUNE FAILED in ${ns} ==="
      echo "The rollout is ready, but objects that left deploy.nix may still be in the cluster, an Ingress among them."
      echo "Read the errors above. The next deploy tries again."
    } >&2
  fi
  return 0
}
