# shellcheck shell=bash
# An app whose old pod stops before the new one starts (`deploy.strategy =
# "recreate"`) is away until the new one answers. The longest part of that is
# often the download of the image, so the node gets it while the old pod still
# serves: a pod of its own names the image, and goes once the image is there.
#
# A download that fails ends the deploy before anything is stopped.

# Seconds for the download of one image, and how long the registry may refuse
# it in between.
PUSH_PULL_TIMEOUT="${PUSH_PULL_TIMEOUT:-900}"
PUSH_PULL_REFUSED="${PUSH_PULL_REFUSED:-60}"

# The pod that makes the node pull: no scheduler, no reservation, no rights. Its
# labels match no Service. Whether `true` is in the image does not matter: by
# then it has been pulled.
_pull_first_pod() {
  local name="$1" node="$2" image="$3" deployment="$4"
  jq -n --arg name "$name" --arg node "$node" --arg image "$image" --argjson d "$deployment" '{
    apiVersion: "v1", kind: "Pod",
    metadata: {name: $name, namespace: $d.metadata.namespace, labels: {"push.slopkit.dev/pull-first": "true"}},
    spec: {
      nodeName: $node, restartPolicy: "Never", terminationGracePeriodSeconds: 0, automountServiceAccountToken: false,
      imagePullSecrets: ($d.spec.template.spec.imagePullSecrets // []),
      containers: [{name: "pull", image: $image, imagePullPolicy: "IfNotPresent", command: ["true"]}]
    }}
    # A cluster that holds the app to these holds this pod to them as well.
    | if $d.spec.template.spec | has("hostUsers") then
        .spec += ($d.spec.template.spec | {hostUsers, securityContext, runtimeClassName})
        | .spec.containers[0].securityContext = {allowPrivilegeEscalation: false, capabilities: {drop: ["NET_RAW"]}}
      else . end'
}

# `there`, `refused <why>` or `pulling`.
_pull_first_state() {
  jq -r '(.status.containerStatuses // [])[0] as $c | ($c.state.waiting.reason // "") as $why
    | if $c == null then "pulling"
      elif $c.state.running or $c.state.terminated or ($c.imageID // "") != "" then "there"
      elif ["CreateContainerError", "CreateContainerConfigError", "RunContainerError"] | index($why) then "there"
      elif ["ErrImagePull", "ImagePullBackOff", "InvalidImageName"] | index($why) then "refused \($why): \($c.state.waiting.message // "")"
      else "pulling" end'
}

# One image on one node. Fails only when the image cannot be had.
_pull_first_one() {
  local ns="$1" pod="$2" node="$3" image="$4" deployment="$5" start=$SECONDS refused="" file err state="" rc=""
  file="$(mktemp)"
  _pull_first_pod "$pod" "$node" "$image" "$deployment" >"$file"
  # One of a deploy that was cut off.
  kubectl delete pod "$pod" -n "$ns" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  if ! err="$(kubectl create -f "$file" 2>&1)"; then
    rm -f "$file"
    echo "  cannot download it first, so the swap does: $err"
    return 0
  fi
  rm -f "$file"
  while [ -z "$rc" ]; do
    state="$(kubectl get pod "$pod" -n "$ns" -o json 2>/dev/null | _pull_first_state 2>/dev/null || true)"
    case "$state" in
      there) rc=0 ;;
      refused*)
        refused="${refused:-$SECONDS}"
        [ $((SECONDS - refused)) -lt "$PUSH_PULL_REFUSED" ] || rc=1
        ;;
      *) refused="" ;;
    esac
    [ -n "$rc" ] || [ $((SECONDS - start)) -lt "$PUSH_PULL_TIMEOUT" ] || rc=1
    [ -n "$rc" ] || sleep 1
  done
  kubectl delete pod "$pod" -n "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  if [ "$rc" -ne 0 ]; then
    echo "ERROR: $image cannot be downloaded (${state:-no answer}). Nothing was stopped: the version before still runs." >&2
    return 1
  fi
  echo "  there after $((SECONDS - start)) s"
}

# pull_images_first <manifest>: for every Deployment in it that stops its old
# pod first, when such a pod runs and has another image.
pull_images_first() {
  local manifest="$1" deployment ns name pods node image
  [ -f "$manifest" ] || return 0
  while IFS= read -r deployment; do
    [ -n "$deployment" ] || continue
    ns="$(jq -r '.metadata.namespace' <<<"$deployment")"
    name="$(jq -r '.metadata.name' <<<"$deployment")"
    pods="$(kubectl get pods -n "$ns" -l "app=$name" -o json 2>/dev/null | jq -c '
      [.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running" and (.spec.nodeName // "") != "")]' 2>/dev/null || echo '[]')"
    node="$(jq -r '.[0].spec.nodeName // empty' <<<"$pods")"
    [ -n "$node" ] || continue
    while IFS= read -r image; do
      echo ""
      echo "--- Downloading $image to $node while $name still runs ---"
      # Explicit: a caller that tests this function runs it with errexit off.
      _pull_first_one "$ns" "$(printf 'pull-first-%s' "$name" | cut -c 1-63 | sed 's/-*$//')" "$node" "$image" "$deployment" || return 1
    done < <(jq -r --argjson pods "$pods" '
      [$pods[0].spec.containers[].image] as $has | .spec.template.spec.containers[].image | select(IN($has[]) | not)' <<<"$deployment")
  done < <(manifest_items "$manifest" | jq -c 'select(.kind == "Deployment" and .spec.strategy.type == "Recreate" and (.spec.replicas // 1) > 0)')
}
