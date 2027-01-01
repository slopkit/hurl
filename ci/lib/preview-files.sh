# shellcheck shell=bash
# Previews that get their files while they run (`components.<name>.previewFiles`).
# No image is built, pushed or pulled: the pod runs an image that is there
# already, and each deploy sends it a folder. What is in the folder and how it
# came to be is the app's matter.
#
# In the pod are modules/backends/kubernetes/in-pod/hold.sh and take.sh.

PUSH_FILES_SETUP=push.slopkit.dev/files-setup

# Names of the components of COMPONENTS_JSON that get files, in a preview only.
push_files_components() {
  push_is_preview || return 0
  jq -r 'to_entries[] | select(.value.previewFiles != null) | .key' <<<"$COMPONENTS_JSON"
}

# What the cluster was told to run. When it is the same as before, only files
# can be different. Prints nothing when that cannot be known, or when another
# component has an image that must be built.
push_files_setup() {
  local rev text
  [ -n "${FILES_SETUP:-}" ] || return 0
  [ "$(push_files_components | wc -l)" = "$(jq length <<<"$COMPONENTS_JSON")" ] || return 0
  rev="$(git -C "$PUSH_FLAKE" rev-parse HEAD 2>/dev/null)" || return 0
  # FILES_SETUP was read before the preview had its name. What deploy.nix says
  # only for that name, `env` for example, is not in it, so its text counts too.
  text="$(sha256sum <"$DEPLOY_NIX_ABS")" || return 0
  printf '%s\n' "$FILES_SETUP" "$text" "$rev" "$APP_NAME" "$DEPLOY_ROOT_DOMAIN" | sha256sum | cut -c 1-32
}

# What a Deployment says when it is as <setup> left it: the setup and its pod.
# Somebody else may have changed the pod since, such as a commit that deploys
# an image. Sleep changes only the number of pods.
_push_files_mark() {
  printf '%s-%s\n' "$2" "$(jq -cS .spec.template <<<"$1" | sha256sum | cut -c 1-16)"
}

# push_files_ready <setup>: is this preview there as it should be? One that
# sleeps is, and wakes.
push_files_ready() {
  local setup="$1" name replicas deployment
  [ -n "$setup" ] || return 1
  while read -r name; do
    deployment="$(kubectl get deployment "$name" -n "$APP_NAME" -o json 2>/dev/null)" || return 1
    [ "$(jq -r --arg k "$PUSH_FILES_SETUP" '.metadata.annotations[$k] // ""' <<<"$deployment")" = "$(_push_files_mark "$deployment" "$setup")" ] || return 1
  done < <(push_files_components)
  while read -r name; do
    replicas="$(jq --arg n "$name" '.[$n].replicas // 1' <<<"$COMPONENTS_JSON")"
    kubectl patch deployment "$name" -n "$APP_NAME" --type=merge -p "{\"spec\":{\"replicas\":$replicas}}" >/dev/null || return 1
  done < <(push_files_components)
}

# The running pods of a Deployment as it is now, once all are there. During a
# rollout the pods of the version before are still there, and files sent to
# them would go with them. The first pod may have to pull the image.
_push_files_pods() {
  local name="$1" end=$((SECONDS + ${PUSH_FILES_POD_TIMEOUT:-600})) deployment hash want pods
  while [ "$SECONDS" -lt "$end" ]; do
    deployment="$(kubectl get deployment "$name" -n "$APP_NAME" -o json)" || return 1
    if [ "$(jq '.metadata.generation == .status.observedGeneration' <<<"$deployment")" = true ]; then
      want="$(jq '.spec.replicas // 1' <<<"$deployment")"
      hash="$(kubectl get replicasets -n "$APP_NAME" -l "app=$name" -o json | jq -r --argjson d "$deployment" '
        "deployment.kubernetes.io/revision" as $r
        | .items[] | select(.metadata.annotations[$r] == $d.metadata.annotations[$r]) | .metadata.labels["pod-template-hash"]' | head -n 1)"
      pods="$(kubectl get pods -n "$APP_NAME" -l "app=$name,pod-template-hash=$hash" -o json | jq -r '
        .items[] | select(.metadata.deletionTimestamp == null and any(.status.containerStatuses[]?; .state.running)) | .metadata.name')"
      if [ -n "$hash" ] && [ "$(grep -c . <<<"$pods")" -ge "$want" ]; then
        printf '%s\n' "$pods"
        return 0
      fi
    fi
    sleep 0.5
  done
  echo "ERROR: $name has no running pod to send files to; pod state and events follow" >&2
  kubectl get pods -n "$APP_NAME" -o wide >&2 || true
  kubectl get events -n "$APP_NAME" --sort-by=.lastTimestamp 2>/dev/null | tail -n 20 >&2 || true
  return 1
}

# A folder, or a tar file, packed or not, as one plain tar at $2.
_push_files_tar() {
  local from="$1" to="$2"
  if [ -d "$from" ]; then
    # The same files are the same bytes, so an unchanged app is not restarted.
    # Without git's own, when `from` is the repository: no app runs them, and
    # they are different for each commit.
    tar --anchored --exclude=./.git --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$from" -cf "$to" .
    return
  fi
  if [ ! -f "$from" ]; then
    echo "ERROR: previewFiles.from is not there: $from. It has to be made before the deploy." >&2
    return 1
  fi
  case "$from" in
    *.tar) cat "$from" >"$to" ;;
    *.tar.gz | *.tgz) gzip -dc "$from" >"$to" ;;
    *.tar.zst) zstd -dcq "$from" >"$to" ;;
    *) echo "ERROR: previewFiles.from is neither a folder nor a .tar, .tar.gz or .tar.zst file: $from" >&2; return 1 ;;
  esac
}

# How many files and folders come out of it. A tar can name one twice, or leave
# out the folder that a file is in.
_push_files_count() {
  tar -tf "$1" | sed 's|^\./||; s|/$||' | awk '
    $0 == "" || $0 == "." { next }
    { path = ""; n = split($0, part, "/"); for (i = 1; i <= n; i++) { path = path "/" part[i]; seen[path] = 1 } }
    END { n = 0; for (path in seen) n++; print n }'
}

# Send one component its files, and wait until it answers with them.
_push_files_send_one() {
  local name="$1" tar="$2" from version count port path pod pods
  from="$(jq -r --arg n "$name" '.[$n].previewFiles.from' <<<"$COMPONENTS_JSON")"
  port="$(jq --arg n "$name" '.[$n].port // 80' <<<"$COMPONENTS_JSON")"
  path="$(jq -r --arg n "$name" '.[$n].healthPath // ""' <<<"$COMPONENTS_JSON")"
  _push_files_tar "$APP_DIR/$from" "$tar" || return 1
  version="$(sha256sum "$tar" | cut -c 1-16)" count="$(_push_files_count "$tar")"
  pods="$(_push_files_pods "$name")" || return 1
  for pod in $pods; do
    if ! kubectl exec -n "$APP_NAME" "$pod" -- sh /push/take.sh has "$version" </dev/null 2>/dev/null; then
      echo "--- $name: sending files $version to $pod ($(($(stat -c %s "$tar") / 1048576)) MB) ---"
      kubectl exec -i -n "$APP_NAME" "$pod" -- sh /push/take.sh get "$version" "$count" <"$tar" || return 1
    fi
    kubectl exec -n "$APP_NAME" "$pod" -- sh /push/take.sh show "$version" "$port" "$path" "${PUSH_FILES_TIMEOUT:-180}" </dev/null || return 1
    echo "--- $name: $pod runs files $version ---"
  done
}

push_files_send() {
  local name tar rc=0
  tar="$(mktemp)"
  while read -r name; do
    _push_files_send_one "$name" "$tar" || { rc=1; break; }
  done < <(push_files_components)
  rm -f "$tar"
  return "$rc"
}

# push_files_done <setup>: the next deploy may only send files.
push_files_done() {
  local name deployment
  [ -n "$1" ] || return 0
  while read -r name; do
    deployment="$(kubectl get deployment "$name" -n "$APP_NAME" -o json)" || return 1
    kubectl annotate deployment "$name" -n "$APP_NAME" --overwrite "$PUSH_FILES_SETUP=$(_push_files_mark "$deployment" "$1")" >/dev/null || return 1
  done < <(push_files_components)
}
