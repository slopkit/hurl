#!/usr/bin/env bash
# A kubectl for tests. The cluster is a directory, $FAKE_CLUSTER, with one JSON
# file per object: <namespace>/<Kind>~<name>.json. Every call is appended to
# $FAKE_KUBECTL_LOG. A test links this file as `kubectl` into a directory on its
# PATH.
#
# Files in $FAKE_CLUSTER switch behaviour:
#   _fail_get      every list fails
#   _fail_get_unlabelled  a list for objects without a label (-l key!=value) fails
#   _fail_apply    every apply fails
#   _fail_delete   holds the name of the one object whose delete fails
#   _rollout_rc    exit status of `rollout status` (default 0)
#   _wait_rc       exit status of `wait` (default 0)
#   _stuck_rollout holds the name of a Deployment whose rolling update is stuck
#                  when it is applied: the old pod serves and is Available, a
#                  new one is not ready
#   _lenient       any command this script does not know exits 0
#
# An applied Deployment is rolled out: its replicas are all updated and
# Available, at the generation the controller has observed.
set -euo pipefail

echo "kubectl $*" >>"$FAKE_KUBECTL_LOG"

kind_of() {
  case "$1" in
    deployments.apps | deployment) echo Deployment ;;
    services) echo Service ;;
    configmaps) echo ConfigMap ;;
    secrets | secret) echo Secret ;;
    ingresses.networking.k8s.io) echo Ingress ;;
    middlewares.traefik.io) echo Middleware ;;
    persistentvolumeclaims) echo PersistentVolumeClaim ;;
    *) return 1 ;;
  esac
}

cmd="${1:-}"
shift || true
case "$cmd" in
  apply)
    file=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = -f ]; then
        file="$2"
        break
      fi
      shift
    done
    if [ -e "$FAKE_CLUSTER/_fail_apply" ]; then
      echo 'Error from server (Forbidden): apply is forbidden' >&2
      exit 1
    fi
    kind="$(jq -r '.kind' "$file")"
    ns="$(jq -r '.metadata.namespace' "$file")"
    name="$(jq -r '.metadata.name' "$file")"
    mkdir -p "$FAKE_CLUSTER/$ns"
    stuck=""
    [ ! -e "$FAKE_CLUSTER/_stuck_rollout" ] || stuck="$(cat "$FAKE_CLUSTER/_stuck_rollout")"
    jq --arg stuck "$stuck" '
      .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] = "{}"
      | if .kind == "Deployment" then
          (.spec.replicas // 1) as $r
          | .metadata.generation = 1
          | .status = {observedGeneration: 1, replicas: $r, updatedReplicas: $r, availableReplicas: $r,
              conditions: [{type: "Available", status: "True"}]}
          | if .metadata.name == $stuck then .status.replicas = $r + 1 else . end
        else . end' "$file" >"$FAKE_CLUSTER/$ns/$kind~$name.json"
    echo "$kind/$name configured"
    ;;
  get)
    resources="$1"
    shift
    ns="" selector="" output="" name=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -n) ns="$2"; shift ;;
        -l) selector="$2"; shift ;;
        -o) output="$2"; shift ;;
        -*) ;;
        *) name="$1" ;;
      esac
      shift
    done
    if [ -e "$FAKE_CLUSTER/_fail_get" ]; then
      echo 'Error from server (Forbidden): secrets is forbidden' >&2
      exit 1
    fi
    if [ -e "$FAKE_CLUSTER/_fail_get_unlabelled" ] && [[ "$selector" == *'!='* ]]; then
      echo 'Error from server (Forbidden): the list is forbidden' >&2
      exit 1
    fi
    if [ -n "$name" ]; then
      # One object, as the rollout wait and the certificate check read it.
      kind="$(kind_of "$resources")" || { echo "error: the server doesn't have a resource type \"$resources\"" >&2; exit 1; }
      file="$FAKE_CLUSTER/$ns/$kind~$name.json"
      if [ ! -f "$file" ]; then
        echo "Error from server (NotFound): $resources \"$name\" not found" >&2
        exit 1
      fi
      case "$output" in
        'jsonpath={.metadata.generation}') jq -r '.metadata.generation // empty' "$file" ;;
        'jsonpath={.status.observedGeneration}') jq -r '.status.observedGeneration // empty' "$file" ;;
        'jsonpath={.status.conditions[?(@.type=="Available")].status}')
          jq -r '.status.conditions[]? | select(.type == "Available") | .status' "$file" ;;
        'jsonpath={.data.tls\.crt}') jq -r '.data["tls.crt"] // empty' "$file" ;;
        *) cat "$file" ;;
      esac
      exit 0
    fi
    kinds=()
    IFS=, read -ra list <<<"$resources"
    for r in "${list[@]}"; do
      kinds+=("$(kind_of "$r")") || { echo "error: the server doesn't have a resource type \"$r\"" >&2; exit 1; }
    done
    files=()
    for f in "$FAKE_CLUSTER/$ns"/*.json; do
      [ -f "$f" ] || continue
      for k in "${kinds[@]}"; do
        case "$(basename "$f")" in "$k"~*) files+=("$f") ;; esac
      done
    done
    if [ "${#files[@]}" -eq 0 ]; then
      echo '{"apiVersion":"v1","kind":"List","items":[]}'
    else
      jq -s --arg sel "$selector" '
        {apiVersion: "v1", kind: "List", items: map(select(
          ($sel == "")
          or (if ($sel | contains("!=")) then ($sel | split("!=")) as $kv | .metadata.labels[$kv[0]] != $kv[1]
              else ($sel | split("=")) as $kv | .metadata.labels[$kv[0]] == $kv[1] end)))}' "${files[@]}"
    fi
    ;;
  delete)
    resource="$1" name="$2"
    shift 2
    ns=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = -n ]; then
        ns="$2"
        shift
      fi
      shift
    done
    if [ -e "$FAKE_CLUSTER/_fail_delete" ] && [ "$name" = "$(cat "$FAKE_CLUSTER/_fail_delete")" ]; then
      echo "Error from server (Forbidden): cannot delete $name" >&2
      exit 1
    fi
    kind="$(kind_of "$resource")" || exit 1
    rm -f "$FAKE_CLUSTER/$ns/$kind~$name.json"
    ;;
  rollout)
    rc=0
    [ ! -e "$FAKE_CLUSTER/_rollout_rc" ] || rc="$(cat "$FAKE_CLUSTER/_rollout_rc")"
    if [ "$rc" -ne 0 ]; then
      echo 'error: timed out waiting for the condition' >&2
    fi
    exit "$rc"
    ;;
  wait)
    exit "$(cat "$FAKE_CLUSTER/_wait_rc" 2>/dev/null || echo 0)"
    ;;
  auth)
    exit 1
    ;;
  *)
    if [ -e "$FAKE_CLUSTER/_lenient" ]; then
      exit 0
    fi
    echo "unexpected kubectl $cmd $*" >&2
    exit 1
    ;;
esac
