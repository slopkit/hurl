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
# (modules/backends/kubernetes/labels.nix). After a good rollout the deploy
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
# And only when the cluster, read once, shows that this deploy is the latest and
# is complete (prune_plan): every object of the manifest is there with this
# manifest's kubenix/hash, so no newer deploy has applied over it, and every
# Deployment has finished rolling out. The wait of wait-rollout.sh is not
# enough: it passes a Deployment that is Available at its current generation
# after `rollout status` timed out, which is what a failed rolling update looks
# like while the old pods serve, and those pods still use what is about to go.
# `kubectl apply --prune` applies by the same rules, but it applies every
# object once more after the wait, which can undo a deploy that landed in
# between, and the flag is still alpha. This lists and deletes only.
PUSH_APP_LABEL="push.slopkit.dev/app-name"
PUSH_HASH_LABEL="kubenix/hash"
PUSH_APPLIED_ANNOTATION="kubectl.kubernetes.io/last-applied-configuration"
# deploy.sh ends with this code when the deploy is good and the prune failed.
# templates/deploy/template.yml lists it under allow_failure:exit_codes, so the
# job is orange and the pipeline goes on.
PUSH_PRUNE_FAILED_EXIT=75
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

# on, off or dry-run, from PUSH_PRUNE without regard to case. Any other value
# fails: a typo in the switch that turns deleting off must not turn it on.
prune_mode() {
  local value="${PUSH_PRUNE:-}"
  case "${value,,}" in
    "" | on | 1 | true | yes) echo on ;;
    off | 0 | false | no) echo off ;;
    dry-run) echo dry-run ;;
    *) return 1 ;;
  esac
}

# What the manifest says, as {keys, hash, certs}: "Kind/name" of its objects, the
# one kubenix/hash they all carry, and the TLS Secret of each host an Ingress
# serves. Fails, so nothing is deleted, unless the manifest holds objects, one of
# them a Deployment or an S3Bucket (every app has one), and every one lives in
# the app's namespace and carries the label and that hash: that is a complete
# manifest of a deploy of this version, not an empty file, a half one or one
# from a Push without the label.
prune_manifest_plan() {
  local manifest="$1" ns="$2"
  manifest_items "$manifest" | jq -s -e --arg ns "$ns" --arg label "$PUSH_APP_LABEL" --arg hash "$PUSH_HASH_LABEL" '
    map(select(.kind != "Namespace")) as $items
    | if ($items | length) == 0 then error("the manifest has no objects")
      elif any($items[]; .metadata.namespace != $ns or .metadata.labels[$label] != $ns)
      then error("an object is outside the namespace or lacks the label")
      elif any($items[]; .kind == "Deployment" or .kind == "S3Bucket") | not
      then error("the manifest has no Deployment or S3Bucket")
      elif ([$items[].metadata.labels[$hash]] | unique | length) != 1 or $items[0].metadata.labels[$hash] == null
      then error("the objects do not all carry one hash")
      else {
        keys: [$items[] | "\(.kind)/\(.metadata.name)"],
        hash: $items[0].metadata.labels[$hash],
        certs: ([$items[] | select(.kind == "Ingress") | .spec.tls[]? | .secretName as $secret | .hosts[]? | {key: ., value: $secret}] | from_entries)
      } end'
}

# The plan for one read of the cluster (stdin: kubectl get ... -o json). Prints
# one line, "unsafe<TAB>reason", when the cluster is not in the state of this
# deploy: an object of the manifest is gone or carries another hash (a newer
# deploy has landed), or a Deployment has not finished rolling out. Otherwise
# "stale<TAB>kind<TAB>name<TAB>resource<TAB>secrets" for each object to delete;
# secrets are the TLS Secrets, comma separated, that Ingresses of the manifest
# use for hosts that this stale Ingress serves with a Secret of its own. An
# Ingress that only shares the Secret of the one that stays (sso.publicPaths)
# has none.
# Arguments: plan, kinds, namespace.
prune_plan() {
  jq -r --argjson plan "$1" --argjson kinds "$2" --arg ns "$3" --arg label "$PUSH_APP_LABEL" \
    --arg hash "$PUSH_HASH_LABEL" --arg applied "$PUSH_APPLIED_ANNOTATION" '
    def key: "\(.kind)/\(.metadata.name)";
    def rolled_out:
      (.metadata.generation // 0) as $generation
      | (.spec.replicas // 1) as $replicas
      | .status.observedGeneration == $generation
        and (.status.updatedReplicas // 0) == $replicas
        and (.status.replicas // 0) == $replicas
        and (.status.availableReplicas // 0) == $replicas;
    . as $list
    | ([.items[] | {key: key, value: .}] | from_entries) as $live
    | [$plan.keys[] | select(split("/")[0] | in($kinds))] as $expected
    | (first($expected[] | select($live[.] == null) | "\(.) is not in the cluster")
      // first($expected[] | select($live[.].metadata.labels[$hash] != $plan.hash)
        | "\(.) carries the hash of another deploy: a newer deploy has landed")
      // first($plan.keys[] | select(startswith("Deployment/")) | select($live[.] | rolled_out | not)
        | "\(.) has not finished rolling out")
      // null) as $unsafe
    | if $unsafe != null then ["unsafe", $unsafe] | @tsv
      else
        $list.items[]
        | select(.kind | in($kinds))
        | select(.metadata.namespace == $ns and .metadata.labels[$label] == $ns)
        | select(.metadata.deletionTimestamp == null)
        | select((.metadata.ownerReferences // []) | length == 0)
        | select((.metadata.annotations // {}) | has($applied))
        | select(key | IN($plan.keys[]) | not)
        | ["stale", .kind, .metadata.name, $kinds[.kind],
            (if .kind == "Ingress"
             then ([(.spec.tls // [])[] | .secretName as $secret | (.hosts // [])[] | {key: ., value: $secret}] | from_entries) as $own
               | [$own | to_entries[] | select($plan.certs[.key] != null and $plan.certs[.key] != .value) | $plan.certs[.key]]
               | unique | join(",")
             else "" end)]
        | @tsv
      end'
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

# Whether every TLS Secret in $2 (comma separated) holds a certificate: cert-manager
# writes tls.crt when it has issued one. Without one, Traefik serves its default
# certificate for the hosts of the Ingress that has the Secret.
prune_certs_ready() {
  local ns="$1" secret
  for secret in ${2//,/ }; do
    [ -n "$(kubectl get secret "$secret" -n "$ns" -o 'jsonpath={.data.tls\.crt}' 2>/dev/null)" ] || return 1
  done
}

# prune_removed_objects <manifest> <namespace>
# Returns 0 when it is done (or when there was nothing to do), 2 when the
# cluster is not in the state of this deploy (see prune_plan) and nothing was
# deleted, and 1 when the manifest cannot be trusted, the cluster cannot be read
# or a delete failed: in the first two nothing is deleted, in the last it tried
# every object. The lists go from kubectl straight into jq: they hold Secrets,
# which never reach a file or the log.
prune_removed_objects() {
  local manifest="${1:-}" ns="${2:-}"
  local mode plan kinds out leftovers tag kind name resource secrets line failed=0

  if ! mode="$(prune_mode)"; then
    echo "ERROR: PUSH_PRUNE=${PUSH_PRUNE} is not on, off or dry-run; nothing is pruned" >&2
    return 1
  fi
  if [ ! -f "$manifest" ] || [ -z "$ns" ]; then
    echo "ERROR: no manifest file (${manifest:-none}) or namespace (${ns:-none}); nothing is pruned" >&2
    return 1
  fi
  if ! plan="$(prune_manifest_plan "$manifest" "$ns" 2>/dev/null)"; then
    echo "ERROR: the manifest is empty, has no workload or is not labelled ${PUSH_APP_LABEL}=${ns} and ${PUSH_HASH_LABEL} on every object; nothing is pruned" >&2
    return 1
  fi
  kinds="$(prune_kinds_json)"

  if ! out="$(kubectl get "$(prune_resources)" -n "$ns" -l "${PUSH_APP_LABEL}=${ns}" -o json \
    | prune_plan "$plan" "$kinds" "$ns" 2>/dev/null)"; then
    echo "ERROR: cannot list the objects of ${ns}; nothing is pruned" >&2
    return 1
  fi
  if [ "${out%%$'\t'*}" = unsafe ]; then
    echo "NOT PRUNING ${ns}: ${out#*$'\t'}. Objects that left deploy.nix stay until a deploy that finds the cluster in its own state." >&2
    return 2
  fi

  if [ -z "$out" ]; then
    echo "Nothing to prune: every labelled object of ${ns} is still in deploy.nix."
  fi
  while IFS=$'\t' read -r tag kind name resource secrets; do
    [ "$tag" = stale ] || continue
    if ! prune_certs_ready "$ns" "$secrets"; then
      echo "kept ${kind}/${name}: it is no longer in deploy.nix, but its hosts are served by an Ingress that has no certificate yet (Secret ${secrets}); a later deploy removes it"
    elif [ "$mode" = dry-run ]; then
      echo "would prune ${kind}/${name} (no longer in deploy.nix; PUSH_PRUNE=dry-run)"
    elif kubectl delete "$resource" "$name" -n "$ns" --ignore-not-found >/dev/null; then
      echo "pruned ${kind}/${name} (no longer in deploy.nix)"
    else
      echo "ERROR: could not delete ${kind}/${name}" >&2
      failed=1
    fi
  done <<<"$out"

  if leftovers="$(kubectl get "$(prune_resources)" -n "$ns" -l "${PUSH_APP_LABEL}!=${ns}" -o json 2>/dev/null \
    | prune_leftover_objects "$(jq -c '.keys' <<<"$plan")" "$kinds" "$ns" 2>/dev/null)"; then
    if [ -n "$leftovers" ]; then
      echo "Leftovers in ${ns}: not in deploy.nix, made before deploys labelled their objects. Not deleted; check each and delete it by hand:"
      while IFS= read -r line; do
        echo "  $line"
      done <<<"$leftovers"
    fi
  else
    echo "WARNING: cannot list the objects of ${ns} that have no ${PUSH_APP_LABEL} label; leftovers from before the label are not listed this time" >&2
  fi
  return "$failed"
}

# prune_after_rollout <manifest> <namespace>
# Needs wait_rollout_loaded (wait-rollout.sh). Returns 0 unless the prune failed:
# a rollout that is not ready, or a cluster that is not in the state of this
# deploy, leaves everything as it is and says so, and the deploy stays what it
# was. A prune that failed returns PUSH_PRUNE_FAILED_EXIT after a loud banner,
# for deploy.sh to end its job with once the rest is done, because the rollout it
# follows is good and a path left public is not.
#   PUSH_PRUNE=off      removes nothing (a CI/CD variable turns it off for a project or a group)
#   PUSH_PRUNE=dry-run  says what it would remove
prune_after_rollout() {
  local manifest="${1:-}" ns="${2:-}" mode rc=0

  echo ""
  if ! mode="$(prune_mode)"; then
    prune_failed_banner "$ns" "PUSH_PRUNE=${PUSH_PRUNE} is not on, off or dry-run; nothing is pruned"
    return "$PUSH_PRUNE_FAILED_EXIT"
  fi
  if [ "$mode" = off ]; then
    echo "--- PUSH_PRUNE=${PUSH_PRUNE}: not removing what left deploy.nix ---"
    return 0
  fi
  echo "--- Waiting for the rollout, then removing what left deploy.nix ---"
  if ! wait_rollout_loaded; then
    echo "NOT PRUNING: the rollout of ${ns} is not ready. Objects that left deploy.nix stay until a deploy whose rollout is ready." >&2
    return 0
  fi
  prune_removed_objects "$manifest" "$ns" || rc=$?
  case "$rc" in
    0 | 2) return 0 ;;
  esac
  prune_failed_banner "$ns" "read the errors above"
  return "$PUSH_PRUNE_FAILED_EXIT"
}

prune_failed_banner() {
  {
    echo "=== PRUNE FAILED in $1 ==="
    echo "$2."
    echo "The rollout is good, but objects that left deploy.nix may still be in the cluster, an Ingress among them."
    echo "The job ends orange (exit ${PUSH_PRUNE_FAILED_EXIT}) when the rest of the deploy is done. The next deploy tries again."
  } >&2
}
