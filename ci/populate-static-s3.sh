#!/usr/bin/env bash
# Upload static-site files to the app S3 bucket.
# Prefer rclone on the runner (S3 API). If that is not configured or fails,
# fall back to an in-cluster rclone pod.
set -euo pipefail

# Rewrite a Kubernetes in-cluster URL (foo.bar.svc[:port]) to a ClusterIP URL.
static_s3_rewrite_cluster_dns() {
  local url="${1:?url required}"
  local cluster_ip="${2:?cluster IP required}"
  local scheme rest hostport host port path=""

  case "$url" in
    http://*|https://*) ;;
    *)
      printf '%s\n' "$url"
      return 0
      ;;
  esac

  scheme="${url%%://*}"
  rest="${url#*://}"
  hostport="${rest%%/*}"
  if [ "$hostport" != "$rest" ]; then
    path="/${rest#*/}"
  fi
  if [[ "$hostport" == *:* ]]; then
    host="${hostport%%:*}"
    port="${hostport#*:}"
  else
    host="$hostport"
    port=""
  fi

  case "$host" in
    *.svc.cluster.local|*.svc)
      if [ -n "$port" ]; then
        printf '%s://%s:%s%s\n' "$scheme" "$cluster_ip" "$port" "$path"
      else
        printf '%s://%s%s\n' "$scheme" "$cluster_ip" "$path"
      fi
      ;;
    *)
      printf '%s\n' "$url"
      ;;
  esac
}

static_s3_cluster_ns_svc() {
  local url="${1:?url required}"
  local rest hostport host

  rest="${url#*://}"
  hostport="${rest%%/*}"
  host="${hostport%%:*}"
  case "$host" in
    *.svc.cluster.local) host="${host%.svc.cluster.local}" ;;
    *.svc) host="${host%.svc}" ;;
    *) return 1 ;;
  esac
  if [[ "$host" != *.* ]]; then
    return 1
  fi
  printf '%s %s\n' "${host#*.}" "${host%%.*}"
}

static_s3_secret_field() {
  local json="$1" key="$2"
  local b64
  b64="$(jq -r --arg k "$key" '.data[$k] // empty' <<<"$json")"
  [ -n "$b64" ] || return 1
  base64 -d <<<"$b64"
}

static_s3_rclone() {
  if command -v rclone >/dev/null 2>&1; then
    rclone "$@"
  else
    nix run --impure nixpkgs#rclone -- "$@"
  fi
}

static_s3_runner_endpoint() {
  local secret_endpoint="$1"
  if [ -n "${PUSH_S3_ENDPOINT:-}" ]; then
    printf '%s\n' "$PUSH_S3_ENDPOINT"
    return 0
  fi
  local ns_svc ns svc ip
  ns_svc="$(static_s3_cluster_ns_svc "$secret_endpoint")" || {
    printf '%s\n' "$secret_endpoint"
    return 0
  }
  ns="${ns_svc%% *}"
  svc="${ns_svc#* }"
  ip="$(kubectl get svc "$svc" -n "$ns" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
  if [ -z "$ip" ] || [ "$ip" = "None" ]; then
    printf '%s\n' "$secret_endpoint"
    return 0
  fi
  static_s3_rewrite_cluster_dns "$secret_endpoint" "$ip"
}

# Sets STATIC_S3_ENDPOINT for a bucket whose Secret names the address $1. A
# runner on the node reaches the cluster's inside. From anywhere else, such as a
# Check in Pile, the storage is at s3.<PUSH_ROOT_DOMAIN>, when something there
# answers as S3 does. Failing that, the way goes through the cluster's API until
# static_s3_disconnect. Fails when neither way is open: rclone would try the
# same address for half an hour before it gives up.
static_s3_connect() {
  local secret_endpoint="$1" ns_svc port local_port log public
  STATIC_S3_FORWARD=""
  STATIC_S3_ENDPOINT="$(static_s3_runner_endpoint "$secret_endpoint")"
  [ -z "${PUSH_S3_ENDPOINT:-}" ] && command -v curl >/dev/null 2>&1 || return 0
  # Any answer will do, also "access denied".
  if curl -s -o /dev/null --connect-timeout 5 --max-time 15 "$STATIC_S3_ENDPOINT"; then
    return 0
  fi
  public="https://s3.${PUSH_ROOT_DOMAIN:-invalid}"
  if curl -s --connect-timeout 5 --max-time 15 "$public/" | grep -q '<Code>AccessDenied</Code>'; then
    STATIC_S3_ENDPOINT="$public"
    return 0
  fi
  ns_svc="$(static_s3_cluster_ns_svc "$secret_endpoint")" || return 0
  port="${secret_endpoint#*://}"
  port="${port%%/*}"
  case "$port" in
    *:*) port="${port##*:}" ;;
    *) port=80 ;;
  esac

  echo "  $STATIC_S3_ENDPOINT does not answer here; going through the cluster's API"
  log="$(mktemp)"
  kubectl port-forward -n "${ns_svc%% *}" "svc/${ns_svc#* }" ":$port" >"$log" 2>&1 &
  STATIC_S3_FORWARD=$!
  for _ in $(seq 1 75); do
    local_port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$log")"
    if [ -n "$local_port" ]; then
      STATIC_S3_ENDPOINT="http://127.0.0.1:$local_port"
      break
    fi
    kill -0 "$STATIC_S3_FORWARD" 2>/dev/null || break
    sleep 0.2
  done
  [ -n "$local_port" ] || cat "$log" >&2
  rm -f "$log"
  [ -n "$local_port" ] || { static_s3_disconnect; return 1; }
}

static_s3_disconnect() {
  [ -n "${STATIC_S3_FORWARD:-}" ] || return 0
  kill "$STATIC_S3_FORWARD" 2>/dev/null || true
  wait "$STATIC_S3_FORWARD" 2>/dev/null || true
  STATIC_S3_FORWARD=""
}

# Makes /404.html of the site what visitors see at an address that does not
# exist, instead of Garage's own few words. A site without one keeps those.
# The bucket's key needs `owner` for this. A bucket from before Push asked for it
# gets it from the s3-operator moments after the deploy applied the S3Bucket,
# hence the tries. Never fails a deploy: the pages are up already.
static_s3_error_page() {
  local endpoint="$1" bucket="$2" region="$3" access="$4" secret_key="$5"
  local tries="${PUSH_ERROR_PAGE_TRIES:-10}" i code=""
  local body='<WebsiteConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IndexDocument><Suffix>index.html</Suffix></IndexDocument><ErrorDocument><Key>404.html</Key></ErrorDocument></WebsiteConfiguration>'
  for i in $(seq 1 "$tries"); do
    # The key goes in through stdin: arguments are open to every process.
    code="$(printf 'user = "%s:%s"\n' "$access" "$secret_key" | curl -sS -K - -o /dev/null -w '%{http_code}' --max-time 30 \
      --aws-sigv4 "aws:amz:${region}:s3" -X PUT -H 'Content-Type: application/xml' --data-binary "$body" "${endpoint}/${bucket}?website")" || true
    if [[ "$code" == 2?? ]]; then
      echo "  /404.html answers for addresses that do not exist"
      return 0
    fi
    [ "$i" -eq "$tries" ] || sleep 3
  done
  echo "WARNING: could not make /404.html the error page (HTTP ${code:-none}); visitors see Garage's own" >&2
}

static_s3_try_direct() {
  local namespace="$1" secret="$2" app_dir="$3" paths_json="$4"
  local json endpoint bucket region access secret_key stage relpath src parent

  if ! command -v rclone >/dev/null 2>&1 && ! command -v nix >/dev/null 2>&1; then
    echo "  direct upload skipped: rclone (and nix) not available" >&2
    return 1
  fi

  json="$(kubectl get secret "$secret" -n "$namespace" -o json)" || return 1
  access="$(static_s3_secret_field "$json" AWS_ACCESS_KEY_ID)" || return 1
  secret_key="$(static_s3_secret_field "$json" AWS_SECRET_ACCESS_KEY)" || return 1
  endpoint="$(static_s3_secret_field "$json" AWS_ENDPOINT_URL)" || return 1
  bucket="$(static_s3_secret_field "$json" BUCKET)" || return 1
  region="$(static_s3_secret_field "$json" AWS_DEFAULT_REGION || true)"
  region="${region:-garage}"
  static_s3_connect "$endpoint" || return 1
  endpoint="$STATIC_S3_ENDPOINT"

  echo "  endpoint: $endpoint"
  stage="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf $(printf '%q' "$stage"); static_s3_disconnect; trap - RETURN" RETURN

  while IFS= read -r relpath; do
    [ -n "$relpath" ] || continue
    src="${app_dir}/${relpath}"
    if [ ! -f "$src" ]; then
      echo "ERROR: static path missing on runner: $src" >&2
      return 1
    fi
    parent="$(dirname "$relpath")"
    mkdir -p "${stage}/${parent}"
    cp "$src" "${stage}/${relpath}"
    echo "  staged ${relpath}"
  done < <(jq -r '.[]' <<<"$paths_json")

  export RCLONE_CONFIG_DST_TYPE=s3
  export RCLONE_CONFIG_DST_PROVIDER=Other
  export RCLONE_CONFIG_DST_ACCESS_KEY_ID="$access"
  export RCLONE_CONFIG_DST_SECRET_ACCESS_KEY="$secret_key"
  export RCLONE_CONFIG_DST_ENDPOINT="$endpoint"
  export RCLONE_CONFIG_DST_REGION="$region"
  export RCLONE_CONFIG_DST_FORCE_PATH_STYLE=true
  # Astro puts a content hash in every /_astro file name, so browsers may keep
  # these files for good. They go first: no page may point at a missing file.
  # --ignore-times uploads them on every deploy: for a file that only has a new
  # mtime, rclone rewrites the metadata and Garage drops the header.
  # The caller's `if` turns off set -e, hence `|| return 1`.
  if [ -d "$stage/_astro" ]; then
    static_s3_rclone copy "$stage/_astro" "dst:${bucket}/_astro" --s3-endpoint "$endpoint" \
      --ignore-times --header-upload "Cache-Control: public, max-age=31536000, immutable" || return 1
  fi
  static_s3_rclone copy "$stage" "dst:${bucket}" --s3-endpoint "$endpoint" --exclude "/_astro/**" || return 1
  if [ -f "$stage/404.html" ] && command -v curl >/dev/null 2>&1; then
    static_s3_error_page "$endpoint" "$bucket" "$region" "$access" "$secret_key"
  fi
}

static_s3_purge_bucket() {
  local namespace="${1:?namespace required}"
  local secret="${2:?secret required}"
  local json endpoint bucket region access secret_key

  json="$(kubectl get secret "$secret" -n "$namespace" -o json)" || {
    echo "WARNING: no S3 secret ${secret}; skipping object purge" >&2
    return 0
  }
  access="$(static_s3_secret_field "$json" AWS_ACCESS_KEY_ID)" || return 1
  secret_key="$(static_s3_secret_field "$json" AWS_SECRET_ACCESS_KEY)" || return 1
  endpoint="$(static_s3_secret_field "$json" AWS_ENDPOINT_URL)" || return 1
  # Static website Secrets carry BUCKET; objectStorage Secrets carry S3_BUCKET.
  bucket="$(static_s3_secret_field "$json" BUCKET || static_s3_secret_field "$json" S3_BUCKET)" || return 1
  region="$(static_s3_secret_field "$json" AWS_DEFAULT_REGION || true)"
  region="${region:-garage}"
  static_s3_connect "$endpoint" || return 1
  endpoint="$STATIC_S3_ENDPOINT"

  echo "  purging s3://${bucket} at $endpoint"
  export RCLONE_CONFIG_DST_TYPE=s3
  export RCLONE_CONFIG_DST_PROVIDER=Other
  export RCLONE_CONFIG_DST_ACCESS_KEY_ID="$access"
  export RCLONE_CONFIG_DST_SECRET_ACCESS_KEY="$secret_key"
  export RCLONE_CONFIG_DST_ENDPOINT="$endpoint"
  export RCLONE_CONFIG_DST_REGION="$region"
  export RCLONE_CONFIG_DST_FORCE_PATH_STYLE=true
  # Objects only: the app's key may not DeleteBucket (Garage answers 403, and
  # the error aborted the stop before the CRs were deleted). Once the bucket is
  # empty, deleting the preview's S3Bucket lets the s3-operator remove the
  # Garage bucket and its key.
  local rc=0
  static_s3_rclone delete "dst:${bucket}" --s3-endpoint "$endpoint" || rc=$?
  static_s3_disconnect
  return "$rc"
}

static_s3_upload_via_pod() {
  local namespace="$1" app_name="$2" app_dir="$3" paths_json="$4"
  local secret="${app_name}-s3"
  local loader="${app_name}-s3-loader"
  local relpath src parent

  # One that a deploy moments ago left behind has to be gone: the name is the same.
  kubectl delete pod "$loader" -n "$namespace" --ignore-not-found=true --timeout=90s >/dev/null 2>&1 || true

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
    src="${app_dir}/${relpath}"
    if [ ! -f "$src" ]; then
      echo "ERROR: static path missing on runner: $src" >&2
      return 1
    fi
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
    # Same two steps as static_s3_try_direct.
    if [ -d /tmp/content/_astro ]; then
      rclone copy /tmp/content/_astro "dst:${BUCKET}/_astro" \
        --ignore-times --header-upload "Cache-Control: public, max-age=31536000, immutable"
    fi
    rclone copy /tmp/content "dst:${BUCKET}" --exclude "/_astro/**"
  '

  kubectl delete pod "$loader" -n "$namespace" --wait=false >/dev/null
}

populate_static_s3() {
  local namespace="${1:?"namespace required"}"
  local app_name="${2:?"app name required"}"
  local app_dir="${3:?"app dir required"}"
  local paths_json="${4:?"staticPaths JSON required"}"

  local secret="${app_name}-s3"
  local path_count i

  path_count="$(jq 'length' <<<"$paths_json")"
  if [ "$path_count" -eq 0 ]; then
    echo "ERROR: app.staticPaths is empty for static deploy" >&2
    return 1
  fi

  echo "--- Waiting for S3Bucket ${app_name} ---"
  kubectl wait --for=jsonpath='{.status.ready}'=true \
    "s3bucket.s3.techtailors.net/${app_name}" -n "$namespace" --timeout=180s

  echo "--- Waiting for secret ${secret} ---"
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
  if static_s3_try_direct "$namespace" "$secret" "$app_dir" "$paths_json"; then
    echo "--- S3 upload complete ---"
    return 0
  fi

  echo "Direct S3 upload failed; falling back to in-cluster rclone"
  static_s3_upload_via_pod "$namespace" "$app_name" "$app_dir" "$paths_json"
  echo "--- S3 upload complete ---"
}
