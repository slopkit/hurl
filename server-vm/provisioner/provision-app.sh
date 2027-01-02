#!/usr/bin/env bash
# Privileged SlopKit Push provisioner.
#
# Runs on the cluster host with the k3s admin kubeconfig. Deploy jobs never get
# this credential or its permissions: they only reach this helper through the
# provisioner service (provision-server.py) or an operator running it locally.
#
# What it owns:
#   - app namespace, ServiceAccount, Role and RoleBinding (ensure-app)
#   - preview namespace, ServiceAccount, Role and RoleBinding (ensure-preview)
#   - preview credential issuance (preview-credential)
#   - copies of an app's live data for its previews (preview-data.py)
#   - preview removal (remove-preview)
#   - production credential issuance (provision-app / issue-kubeconfig)
#   - an app that nobody had to set up by hand (new-app), for new_apps.py
#   - one of somebody who is no part of this cluster's team (new-personal-app)
#   - privileged image import/pull and the VM welcome banner refresh
#
# Exit codes: 0 ok, 2 invalid request, 3 not found (or no copies allowed),
# 4 the name or a host belongs to somebody else, 1 runtime failure.
set -euo pipefail

ADMIN_KUBECONFIG="${PUSH_ADMIN_KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
export KUBECONFIG="$ADMIN_KUBECONFIG"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

invalid() {
  echo "ERROR: $*" >&2
  exit 2
}

require_admin_kubeconfig() {
  if [ ! -r "$ADMIN_KUBECONFIG" ]; then
    die "admin kubeconfig is not readable: $ADMIN_KUBECONFIG"
  fi
  command -v kubectl >/dev/null 2>&1 || die "kubectl is not on PATH"
}

validate_dns_label() {
  local name="$1" what="$2"
  [ -n "$name" ] || invalid "$what is required"
  [ "${#name}" -le 63 ] || invalid "$what '$name' is longer than 63 characters"
  if ! [[ "$name" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    invalid "$what '$name' is not a DNS-1123 label"
  fi
}

is_reserved_name() {
  case "$1" in
    default|kube-system|kube-public|kube-node-lease|garage|postgresql|push-provisioner|cert-manager|authelia|traefik|sso-bridge|metallb-system|prometheus|grafana|crowdsec)
      return 0
      ;;
    *) return 1 ;;
  esac
}

validate_app() {
  local app="${1:-}"
  validate_dns_label "$app" "app name"
  if is_reserved_name "$app"; then
    invalid "app name '$app' is reserved"
  fi
  if [[ "$app" == *-rev-* ]]; then
    invalid "app name '$app' contains '-rev-', which is reserved for previews"
  fi
}

validate_preview() {
  local app="${1:-}" preview="${2:-}" prefix slug
  validate_app "$app"
  validate_dns_label "$preview" "preview name"
  prefix="${app}-rev-"
  if [[ "$preview" != "${prefix}"* ]]; then
    invalid "preview '$preview' is not a preview of app '$app' (expected ${prefix}<slug>)"
  fi
  slug="${preview#"$prefix"}"
  validate_dns_label "$slug" "preview slug"
}

# A deploy credential may create pods. Without a Pod Security level that is root
# on the node: a pod can mount the host's / and read the admin kubeconfig. The
# credential cannot change a namespace's labels, so the level holds.
# PUSH_PRIVILEGED_APPS names the apps (with their previews) whose containers need
# more; whoever holds the credential of one of those has the node.
pod_security_level() {
  if [[ " ${PUSH_PRIVILEGED_APPS:-} " == *" $1 "* ]]; then
    printf privileged
  else
    printf baseline
  fi
}

deploy_rules() {
  cat <<'EOF'
  - apiGroups: [""]
    resources: ["pods", "services", "secrets", "configmaps", "persistentvolumeclaims"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: [""]
    resources: ["serviceaccounts"]
    verbs: ["get", "list", "watch", "patch", "update"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
  - apiGroups: [""]
    resources: ["events"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["traefik.io"]
    resources: ["middlewares"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["s3.techtailors.net"]
    resources: ["s3buckets"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
  - apiGroups: ["kinda.rocks"]
    resources: ["databases"]
    verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
EOF
}

# emit_deploy_rbac <namespace> [what prints its rules]
emit_deploy_rbac() {
  local ns="$1"
  cat <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${ns}-deploy
  namespace: ${ns}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${ns}-deploy
  namespace: ${ns}
rules:
$("${2:-deploy_rules}")
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${ns}-deploy
  namespace: ${ns}
subjects:
  - kind: ServiceAccount
    name: ${ns}-deploy
    namespace: ${ns}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: ${ns}-deploy
EOF
}

# Read-only access to the garage Service so the S3 upload can resolve its
# ClusterIP from the runner. Scoped to the one Service by resourceNames.
emit_garage_reader() {
  local ns="$1"
  cat <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: push-s3-endpoint-reader
  namespace: garage
rules:
  - apiGroups: [""]
    resources: ["services"]
    resourceNames: ["garage"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${ns}-s3-endpoint-reader
  namespace: garage
subjects:
  - kind: ServiceAccount
    name: ${ns}-deploy
    namespace: ${ns}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: push-s3-endpoint-reader
EOF
}

apply_from_stdin() {
  kubectl apply -f -
}

namespace_managed() {
  kubectl get namespace "$1" -o jsonpath='{.metadata.labels.push\.slopkit\.dev/managed}' 2>/dev/null || true
}

# An error is not a no: that would give a stranger the key of an ordinary app.
is_personal() {
  local label
  label="$(kubectl get namespace "$1" --ignore-not-found \
    -o jsonpath='{.metadata.labels.push\.slopkit\.dev/personal}')" || die "cannot read the namespaces"
  [ "$label" = "true" ]
}

ensure_app() {
  local adopt=0 app="${1:-}"
  if [ "$app" = "--adopt" ]; then
    adopt=1
    app="${2:-}"
  fi
  validate_app "$app"
  require_admin_kubeconfig
  # With the rights of an ordinary app its key would be a stranger's way in.
  if is_personal "$app"; then
    invalid "'${app}' is an app of somebody's own: new-personal-app gives it its key"
  fi

  if kubectl get namespace "$app" >/dev/null 2>&1; then
    if [ "$(namespace_managed "$app")" != "true" ] && [ "$adopt" != "1" ]; then
      die "namespace '${app}' already exists and is not managed by Push; rerun with --adopt to add the app's RBAC to it"
    fi
  fi

  cat <<EOF | apply_from_stdin >&2
apiVersion: v1
kind: Namespace
metadata:
  name: ${app}
  labels:
    push.slopkit.dev/managed: "true"
    push.slopkit.dev/app: ${app}
    pod-security.kubernetes.io/enforce: $(pod_security_level "$app")
EOF

  emit_deploy_rbac "$app" | apply_from_stdin >&2
  emit_garage_reader "$app" | apply_from_stdin >&2
  echo "App ${app} provisioned (namespace and RoleBinding ${app}-deploy)" >&2
}

preview_label() {
  kubectl get namespace "$1" -o jsonpath='{.metadata.labels.push\.slopkit\.dev/preview-of}' 2>/dev/null || true
}

ensure_preview() {
  local app="${1:-}" preview="${2:-}" existing_label
  validate_preview "$app" "$preview"
  require_admin_kubeconfig

  if ! kubectl get namespace "$app" >/dev/null 2>&1; then
    die "app namespace '${app}' does not exist; provision the app first (push-provisioner provision-app ${app})"
  fi

  # Its copy would stand in a namespace that holds nothing back.
  if is_personal "$app"; then
    invalid "'${app}' is an app of somebody's own, and those have no previews"
  fi

  if kubectl get namespace "$preview" >/dev/null 2>&1; then
    existing_label="$(preview_label "$preview")"
    if [ "$existing_label" != "$app" ]; then
      die "namespace '${preview}' exists but is not a preview of '${app}'; refusing to take it over"
    fi
  fi

  cat <<EOF | apply_from_stdin >&2
apiVersion: v1
kind: Namespace
metadata:
  name: ${preview}
  labels:
    push.slopkit.dev/managed: "true"
    push.slopkit.dev/app: ${app}
    push.slopkit.dev/preview-of: ${app}
    pod-security.kubernetes.io/enforce: $(pod_security_level "$app")
EOF

  emit_deploy_rbac "$preview" | apply_from_stdin >&2
  emit_garage_reader "$preview" | apply_from_stdin >&2
  echo "Preview ${preview} provisioned (namespace and RoleBinding ${preview}-deploy)" >&2
}

api_server_url() {
  if [ -n "${PUSH_API_SERVER:-}" ]; then
    printf '%s' "$PUSH_API_SERVER"
    return 0
  fi
  local server
  server="$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
  [ -n "$server" ] || die "cannot determine the API server URL from ${ADMIN_KUBECONFIG}; set PUSH_API_SERVER"
  printf '%s' "$server"
}

admin_ca_data() {
  kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' 2>/dev/null
}

write_kubeconfig() {
  local token="$1" ca_data="$2" namespace="$3" server
  server="$(api_server_url)"
  [ -n "$ca_data" ] || die "no certificate-authority-data in ${ADMIN_KUBECONFIG}"
  cat <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: push
    cluster:
      server: ${server}
      certificate-authority-data: ${ca_data}
contexts:
  - name: push
    context:
      cluster: push
      user: push
      namespace: ${namespace}
current-context: push
users:
  - name: push
    user:
      token: ${token}
EOF
}

issue_ephemeral_kubeconfig() {
  local namespace="$1" sa="$2" token duration
  duration="${PUSH_TOKEN_DURATION:-2h}"
  token="$(kubectl create token "$sa" -n "$namespace" --duration="$duration")" || die "failed to issue a token for ${namespace}/${sa}"
  write_kubeconfig "$token" "$(admin_ca_data)" "$namespace"
}

ensure_token_secret() {
  local namespace="$1" sa="$2"
  local secret="${sa}-token" token ca
  cat <<EOF | apply_from_stdin >&2
apiVersion: v1
kind: Secret
metadata:
  name: ${secret}
  namespace: ${namespace}
  annotations:
    kubernetes.io/service-account.name: ${sa}
type: kubernetes.io/service-account-token
EOF
  for _ in $(seq 1 30); do
    token="$(kubectl get secret "$secret" -n "$namespace" -o jsonpath='{.data.token}' 2>/dev/null || true)"
    if [ -n "$token" ]; then
      break
    fi
    sleep 2
  done
  [ -n "$token" ] || die "token Secret ${namespace}/${secret} was not populated"
  ca="$(kubectl get secret "$secret" -n "$namespace" -o jsonpath='{.data.ca\.crt}' 2>/dev/null || true)"
  if [ -z "$ca" ]; then
    ca="$(admin_ca_data)"
  fi
  token="$(printf '%s' "$token" | base64 -d 2>/dev/null)" || die "token Secret ${namespace}/${secret} has no decodable token"
  # The app's own key can write into this Secret, and a kubeconfig can name
  # programs that whoever uses it runs.
  [[ "$token" =~ ^[A-Za-z0-9._-]+$ ]] || die "token Secret ${namespace}/${secret} holds something else than a token"
  write_kubeconfig "$token" "$ca" "$namespace"
}

issue_kubeconfig() {
  local namespace="${1:?namespace required}" sa="${2:-${1}-deploy}"
  validate_dns_label "$namespace" "namespace"
  validate_dns_label "$sa" "service account"
  require_admin_kubeconfig
  ensure_token_secret "$namespace" "$sa"
}

preview_credential() {
  local app="${1:-}" preview="${2:-}" label
  validate_preview "$app" "$preview"
  require_admin_kubeconfig
  if ! kubectl get namespace "$preview" >/dev/null 2>&1; then
    exit 3
  fi
  label="$(preview_label "$preview")"
  if [ "$label" != "$app" ]; then
    die "namespace '${preview}' is not a preview of '${app}'"
  fi
  issue_ephemeral_kubeconfig "$preview" "${preview}-deploy"
}

preview_data() {
  python3 "${PUSH_PREVIEW_DATA:-$(dirname "${BASH_SOURCE[0]}")/preview-data.py}" "$@"
}

copy_data() {
  local app="${1:-}" preview="${2:-}"
  validate_preview "$app" "$preview"
  require_admin_kubeconfig
  preview_data copy "$@"
}

remove_preview() {
  local app="${1:-}" preview="${2:-}" label
  validate_preview "$app" "$preview"
  require_admin_kubeconfig
  if ! kubectl get namespace "$preview" >/dev/null 2>&1; then
    kubectl delete rolebinding "${preview}-s3-endpoint-reader" -n garage --ignore-not-found=true >&2
    # A removal that stopped half way leaves these.
    preview_data release "$app" "$preview" >&2
    echo "Preview ${preview} does not exist; nothing to remove" >&2
    return 0
  fi
  label="$(preview_label "$preview")"
  if [ "$label" != "$app" ]; then
    die "namespace '${preview}' is not a preview of '${app}'; refusing to delete it"
  fi

  echo "Removing preview ${preview}" >&2
  kubectl delete rolebinding "${preview}-s3-endpoint-reader" -n garage --ignore-not-found=true >&2
  kubectl delete namespace "$preview" --timeout="${PUSH_PREVIEW_DELETE_TIMEOUT:-180s}" >&2
  preview_data release "$app" "$preview" >&2
  echo "Preview ${preview} removed" >&2
}

provision_app() {
  local adopt_args=() app="${1:-}"
  if [ "$app" = "--adopt" ]; then
    adopt_args=(--adopt)
    app="${2:-}"
  fi
  validate_app "$app"
  ensure_app "${adopt_args[@]}" "$app" >&2
  issue_kubeconfig "$app" "${app}-deploy"
}

# The message is for the person who chose the name.
taken() {
  echo "$*" >&2
  exit 4
}

# "<namespace> <host>..." for each Ingress of the cluster.
ingress_hosts() {
  kubectl get ingress -A -o jsonpath='{range .items[*]}{.metadata.namespace}{range .spec.rules[*]}{" "}{.host}{end}{"\n"}{end}'
}

# claim_name <app> <repository id> [host...]
# Ends with `taken` when the name or a host is somebody else's. Prints the
# namespace when this repository has it already.
claim_name() {
  local app="${1:-}" repository="${2:-}" found hosts ns used host
  validate_dns_label "$app" "app name"
  validate_dns_label "${app}-deploy" "service account"
  [[ "$repository" =~ ^[A-Za-z0-9-]+$ ]] || invalid "invalid repository id"
  shift 2
  if is_reserved_name "$app"; then
    taken "The name '${app}' is reserved."
  fi
  validate_app "$app"
  if [ "$(pod_security_level "$app")" = privileged ]; then
    taken "The name '${app}' belongs to an app with special rights."
  fi
  require_admin_kubeconfig

  found="$(kubectl get namespace "$app" --ignore-not-found \
    -o jsonpath='{.metadata.name} {.metadata.annotations.push\.slopkit\.dev/repository}')" || die "cannot read the namespaces"
  if [ -n "$found" ] && [ "${found#* }" != "$repository" ]; then
    taken "The name '${app}' is in use on the cluster."
  fi

  hosts="$(ingress_hosts)" || die "cannot read the hosts in use"
  while read -r ns used; do
    [ "$ns" != "$app" ] || continue
    for host in "$@"; do
      # An Ingress for *.example.com answers for one more label.
      if [[ " $used " == *" $host "* || " $used " == *" *.${host#*.} "* ]]; then
        taken "The address '${host}' is in use by '${ns}'."
      fi
    done
  done <<<"$hosts"
  printf '%s' "${found%% *}"
}

# stands_apart <app> <true for an app of somebody's own>
# Traefik calls what an Ingress leads to `<namespace>-<Service>-<port>`, with one
# dash for many. Of two with the same name the last one gets the visitors of both:
# the Service `b-web` of `p-a` would be `web` of `p-a-b`. So no stranger's name goes
# on where another name ends, in either direction.
stands_apart() {
  local app spaces ns personal
  app="$(tr -s - <<<"$1")"
  spaces="$(kubectl get namespace -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.push\.slopkit\.dev/personal}{"\n"}{end}' \
    | tr -s -)" || die "cannot read the namespaces"
  while read -r ns personal; do
    if [[ "${2:-$personal}" == true && ("$app-" == "$ns-"* || "$ns-" == "$app-"*) ]]; then
      taken "The name '${1}' is too close to '${ns}', which is in use: one goes on where the other ends."
    fi
  done <<<"$spaces"
}

# new-app <app> <repository id> [host...]
# provision-app for a name and hosts that nobody has. The namespace says for
# which repository it was made, and only that one gets its key again.
new_app() {
  local app="${1:-}" repository="${2:-}" found
  found="$(claim_name "$@")"
  # `create`, not `apply`: it fails when somebody else was faster, and a later
  # `apply` without the annotation leaves it alone.
  if [ -z "$found" ]; then
    stands_apart "$app"
    kubectl create -f - >&2 <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${app}
  labels:
    push.slopkit.dev/managed: "true"
    push.slopkit.dev/app: ${app}
  annotations:
    push.slopkit.dev/repository: "${repository}"
EOF
  fi
  provision_app "$app"
}

# shellcheck source=server-vm/provisioner/personal-app.sh
. "$(dirname "${BASH_SOURCE[0]}")/personal-app.sh"

k3s_bin() {
  if [ -n "${PUSH_K3S_BIN:-}" ] && [ -x "${PUSH_K3S_BIN}" ]; then
    printf '%s' "${PUSH_K3S_BIN}"
    return 0
  fi
  if command -v k3s >/dev/null 2>&1; then
    command -v k3s
    return 0
  fi
  die "k3s binary not found (set PUSH_K3S_BIN)"
}

image_import() {
  local bin
  bin="$(k3s_bin)"
  "$bin" ctr images import - >&2
  echo "Image imported"
}

image_pull() {
  local image="${1:-}" platform="${2:-}" bin allowed
  allowed="${PUSH_ALLOWED_PULL_IMAGES:-docker.io/library/nginx:latest docker.io/library/nginx:alpine}"
  if ! [[ "$image" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]]; then
    invalid "invalid image reference '$image'"
  fi
  if [[ " ${allowed} " != *" ${image} "* ]]; then
    invalid "image '$image' is not allowed to be pulled by the provisioner (allowed: ${allowed})"
  fi
  if ! [[ "$platform" =~ ^[a-z0-9]+/[a-z0-9]+(/[a-z0-9]+)?$ ]]; then
    invalid "invalid platform '$platform'"
  fi
  bin="$(k3s_bin)"
  "$bin" ctr images rm "$image" >/dev/null 2>&1 || true
  "$bin" ctr images pull --platform "$platform" "$image" >&2
  echo "Image pulled: ${image}"
}

welcome_refresh() {
  if command -v systemctl >/dev/null 2>&1; then
    # The unit is a Type=oneshot with RemainAfterExit=yes: `start` on an active
    # unit does not run ExecStart again.
    systemctl restart push-apps-welcome.service 2>/dev/null || true
  fi
  if [ -r /run/issue ]; then
    cat /run/issue
  elif [ -r /etc/issue ]; then
    cat /etc/issue
  fi
}

usage() {
  cat >&2 <<'EOF'
Usage: provision-app.sh <command> [args]
  ensure-app [--adopt] <app>
  provision-app [--adopt] <app>   ensure the app and print its production kubeconfig
  new-app <app> <repository id> [host...]
                                  provision-app for a name and hosts nobody has
  new-personal-app <app> <repository id> <registry path> <host...>
                                  the same for a stranger, in a closed namespace
  ensure-preview <app> <preview>
  preview-credential <app> <preview>
  copy-data <app> <preview> [--fresh]
                                  copy the app's live data for the preview, once or anew
  remove-preview <app> <preview>
  issue-kubeconfig <namespace> [service-account]
  image-import                    (tar stream on stdin)
  image-pull <image> <platform>
  welcome-refresh
EOF
  exit 2
}

command="${1:-}"
[ -n "$command" ] || usage
shift
case "$command" in
  ensure-app) ensure_app "$@" ;;
  provision-app) provision_app "$@" ;;
  new-app) new_app "$@" ;;
  new-personal-app) new_personal_app "$@" ;;
  ensure-preview) ensure_preview "$@" ;;
  preview-credential) preview_credential "$@" ;;
  copy-data) copy_data "$@" ;;
  remove-preview) remove_preview "$@" ;;
  issue-kubeconfig) issue_kubeconfig "$@" ;;
  image-import) image_import ;;
  image-pull) image_pull "$@" ;;
  welcome-refresh) welcome_refresh ;;
  *) usage ;;
esac
