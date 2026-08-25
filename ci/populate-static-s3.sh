#!/usr/bin/env bash
# Upload static-site files to the app S3 bucket using in-cluster rclone.
set -euo pipefail

populate_static_s3() {
  local namespace="${1:?"namespace required"}"
  local app_name="${2:?"app name required"}"
  local app_dir="${3:?"app dir required"}"
  local push_flake="${4:?"push flake path required"}"
  local deploy_nix_abs="${5:?"deploy.nix path required"}"

  local secret="${app_name}-s3"
  local loader="${app_name}-s3-loader"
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

  echo "--- Waiting for S3Bucket ${app_name} ---"
  kubectl wait --for=jsonpath='{.status.ready}'=true \
    "s3bucket.s3.techtailors.net/${app_name}" -n "$namespace" --timeout=180s

  echo "--- Waiting for secret ${secret} ---"
  local i
  for i in $(seq 1 60); do
    if kubectl get secret "$secret" -n "$namespace" >/dev/null 2>&1; then
      break
    fi
    if [ "$i" -eq 60 ]; then
      echo "ERROR: secret ${secret} not created" >&2
      return 1
    fi
    sleep 2
  done

  echo "--- Uploading ${path_count} file(s) to S3 ---"
  kubectl delete pod "$loader" -n "$namespace" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true

  kubectl run "$loader" \
    -n "$namespace" \
    --image=docker.io/rclone/rclone:1.69.3 \
    --restart=Never \
    --overrides="$(jq -n \
      --arg secret "$secret" \
      '{
        spec: {
          containers: [{
            name: "loader",
            image: "docker.io/rclone/rclone:1.69.3",
            command: ["/bin/sh", "-c", "sleep 600"],
            envFrom: [{ secretRef: { name: $secret } }]
          }]
        }
      }')"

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
    kubectl exec -n "$namespace" "$loader" -- mkdir -p "/tmp/content/${parent}"
    kubectl cp "$src" "${namespace}/${loader}:/tmp/content/${relpath}"
    echo "  copied ${relpath}"
  done < <(jq -r '.[]' <<<"$paths_json")

  kubectl exec -n "$namespace" "$loader" -- /bin/sh -c '
    set -eu
    export RCLONE_CONFIG_DST_TYPE=s3
    export RCLONE_CONFIG_DST_PROVIDER=Other
    export RCLONE_CONFIG_DST_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
    export RCLONE_CONFIG_DST_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
    export RCLONE_CONFIG_DST_ENDPOINT="$AWS_ENDPOINT_URL"
    export RCLONE_CONFIG_DST_REGION="${AWS_DEFAULT_REGION:-garage}"
    export RCLONE_CONFIG_DST_FORCE_PATH_STYLE=true
    rclone copy /tmp/content "dst:${BUCKET}"
  '

  kubectl delete pod "$loader" -n "$namespace" --wait=false >/dev/null
  echo "--- S3 upload complete ---"
}
