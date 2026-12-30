#!/usr/bin/env bash
# Apply Kubernetes objects in parallel. Namespaces are provisioned by the
# privileged Push provisioner before the job runs; a deploy credential has no
# cluster scope and never creates or deletes a Namespace.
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
