#!/usr/bin/env bash
# Populate a static-site content PVC from files on the CI runner.
set -euo pipefail

populate_static_content_pvc() {
  local namespace="${1:?"namespace required"}"
  local app_name="${2:?"app name required"}"
  local app_dir="${3:?"app dir required"}"
  local revision="${4:?"content revision required"}"
  local push_flake="${5:?"push flake path required"}"
  local deploy_nix_abs="${6:?"deploy.nix path required"}"

  local pvc="${app_name}-content-${revision}"
  local loader="${app_name}-content-loader-${revision}"
  local paths_json

  paths_json="$(nix eval --impure --json --expr "
    let
      pushFlake = builtins.getFlake \"${push_flake}\";
    in pushFlake.lib.x86_64-linux.listStaticPaths (/. + \"${deploy_nix_abs#/}\")
  ")" || {
    echo "ERROR: failed to read app.staticPaths from $deploy_nix_abs" >&2
    return 1
  }

  local path_count
  path_count="$(jq 'length' <<<"$paths_json")"
  if [ "$path_count" -eq 0 ]; then
    echo "ERROR: app.staticPaths is empty for static deploy" >&2
    return 1
  fi

  echo "--- Populating PVC ${pvc} (${path_count} file(s)) ---"
  kubectl delete pod "$loader" -n "$namespace" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true

  kubectl run "$loader" \
    -n "$namespace" \
    --image=docker.io/library/busybox:1.36 \
    --restart=Never \
    --overrides="$(jq -n \
      --arg pvc "$pvc" \
      '{
        spec: {
          containers: [{
            name: "loader",
            image: "docker.io/library/busybox:1.36",
            command: ["sleep", "600"],
            volumeMounts: [{
              name: "content",
              mountPath: "/content"
            }]
          }],
          volumes: [{
            name: "content",
            persistentVolumeClaim: { claimName: $pvc }
          }]
        }
      }')"

  echo "--- Waiting for PVC ${pvc} ---"
  kubectl wait --for=jsonpath='{.status.phase}'=Bound "pvc/${pvc}" -n "$namespace" --timeout=120s

  kubectl wait --for=condition=Ready "pod/${loader}" -n "$namespace" --timeout=120s

  while IFS= read -r relpath; do
    [ -n "$relpath" ] || continue
    local src="${app_dir}/${relpath}"
    if [ ! -f "$src" ]; then
      echo "ERROR: static path missing on runner: $src" >&2
      return 1
    fi
    local parent
    parent="$(dirname "$relpath")"
    if [ "$parent" != "." ]; then
      kubectl exec -n "$namespace" "$loader" -- mkdir -p "/content/${parent}"
    fi
    kubectl cp "$src" "${namespace}/${loader}:/content/${relpath}"
    echo "  copied ${relpath}"
  done < <(jq -r '.[]' <<<"$paths_json")

  kubectl delete pod "$loader" -n "$namespace" --wait=false >/dev/null

  echo "--- Pruning old static content PVCs ---"
  while IFS= read -r old_pvc; do
    [ -n "$old_pvc" ] || continue
    if [ "$old_pvc" = "$pvc" ]; then
      continue
    fi
    echo "  deleting ${old_pvc}"
    kubectl delete pvc "$old_pvc" -n "$namespace" --wait=false >/dev/null 2>&1 || true
  done < <(kubectl get pvc -n "$namespace" -l "push.slopkit.dev/content=true" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
}
