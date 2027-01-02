# shellcheck shell=bash
# Sourced by provision-app.sh: an app of somebody's own, such as one of a
# Personal Organisation in Pile.
#
# The deploy key of an ordinary app is for people who are trusted with the
# cluster: it can name any bucket or database, any host in an Ingress, and its
# pods reach every service. An app of a stranger gets a namespace that is closed
# by the cluster itself, whatever its key asks for:
#
#   Role                        no databases, buckets or Middlewares
#   NetworkPolicy               in: Traefik. Out: DNS and the internet, but no
#                               private network and no address of a node
#   ResourceQuota, LimitRange   what it may use
#   Pod Security `baseline`     no host paths, host network, privileged containers
#   ValidatingAdmissionPolicy   its own hosts, its own images, no Service that
#                               leads out of the namespace, users of its own on
#                               the node (`hostUsers: false`), no raw sockets
#   RuntimeClass                the node closes what the NetworkPolicy leaves
#                               open: its first moment, and IPv6
#                               (../personal-host.nix)
#
# With the policies that is the level `restricted`, but for two things. Most images
# start as root and change owners and users then, so containers may run as root
# (`runAsNonRoot`) and keep the other capabilities of `baseline`. With
# `hostUsers: false` both count inside of the pod only.
#
# The namespace names its hosts and the place of its images in annotations. Its
# key cannot change those.
PERSONAL_LABEL="push.slopkit.dev/personal"

personal_deploy_rules() {
  cat <<'EOT'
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
  # A deploy looks for old ones to remove. A Middleware can make Traefik send
  # requests anywhere in the cluster, so it cannot make one.
  - apiGroups: ["traefik.io"]
    resources: ["middlewares"]
    verbs: ["get", "list", "watch"]
EOT
}

# For the whole cluster, and about namespaces with PERSONAL_LABEL only. Each
# request for an app applies them again, so a new version of Push brings its own.
emit_personal_policies() {
  cat <<'EOT'
apiVersion: node.k8s.io/v1
kind: RuntimeClass
metadata:
  name: push-personal
handler: push-personal
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: push-personal-pods
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["pods"]
      - apiGroups: ["apps"]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["deployments", "replicasets"]
  variables:
    - name: pod
      expression: "object.kind == 'Pod' ? object.spec : object.spec.template.spec"
    - name: containers
      expression: "variables.pod.containers + (has(variables.pod.initContainers) ? variables.pod.initContainers : [])"
    - name: images
      expression: "namespaceObject.metadata.annotations['push.slopkit.dev/registry']"
  validations:
    - expression: "!has(variables.pod.ephemeralContainers) && variables.containers.all(c, ['/', ':', '@'].exists(s, c.image.startsWith(variables.images + s)))"
      messageExpression: "'images have to be below ' + variables.images"
    - expression: "has(variables.pod.hostUsers) && variables.pod.hostUsers == false"
      message: "pods need `hostUsers: false`, so that root in a container is nobody on the node"
    - expression: >-
        has(variables.pod.securityContext) && has(variables.pod.securityContext.seccompProfile)
        && variables.pod.securityContext.seccompProfile.type == 'RuntimeDefault'
        && variables.containers.all(c, has(c.securityContext) && has(c.securityContext.allowPrivilegeEscalation)
        && c.securityContext.allowPrivilegeEscalation == false
        && (!has(c.securityContext.seccompProfile) || c.securityContext.seccompProfile.type == 'RuntimeDefault')
        && (!has(c.securityContext.procMount) || c.securityContext.procMount == 'Default'))
      message: "pods need the seccomp profile RuntimeDefault, and containers `allowPrivilegeEscalation: false`"
    # With raw sockets a pod has any address it likes, and the policies go by those.
    - expression: >-
        variables.containers.all(c, has(c.securityContext) && has(c.securityContext.capabilities)
        && has(c.securityContext.capabilities.drop) && c.securityContext.capabilities.drop.exists(d, d in ['ALL', 'NET_RAW'])
        && (!has(c.securityContext.capabilities.add) || !c.securityContext.capabilities.add.exists(a, a.endsWith('NET_RAW') || a == 'ALL')))
      message: "containers need `capabilities.drop` with NET_RAW or ALL"
    - expression: >-
        !has(variables.pod.volumes) || variables.pod.volumes.all(v, has(v.configMap) || has(v.secret) || has(v.emptyDir)
        || has(v.persistentVolumeClaim) || has(v.projected) || has(v.downwardAPI))
      message: "volumes are configMap, secret, emptyDir, persistentVolumeClaim, projected or downwardAPI"
    - expression: >-
        (!has(variables.pod.priorityClassName) || variables.pod.priorityClassName == '')
        && !has(variables.pod.resourceClaims)
      message: "no priorityClassName or resourceClaims"
    # The scheduler keeps every pod that a running one has anti-affinity to off its
    # node, whatever the namespace: no app here could start again.
    - expression: "!has(variables.pod.affinity)"
      message: "no affinity"
    - expression: "has(variables.pod.runtimeClassName) && variables.pod.runtimeClassName == 'push-personal'"
      message: "pods need `runtimeClassName: push-personal`, with which the node watches over their network"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: push-personal-ingresses
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: ["networking.k8s.io"]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["ingresses"]
  variables:
    - name: hosts
      expression: "namespaceObject.metadata.annotations['push.slopkit.dev/hosts'].split(' ')"
  validations:
    - expression: "has(object.spec.rules) && size(object.spec.rules) > 0 && object.spec.rules.all(r, has(r.host) && r.host in variables.hosts)"
      messageExpression: "'this app answers at ' + variables.hosts.join(', ') + ' only'"
    - expression: "!has(object.spec.defaultBackend) && !has(object.spec.tls)"
      message: "no defaultBackend and no tls: the certificate of the server is used"
    # Traefik puts a path into a rule of its own language.
    - expression: >-
        has(object.spec.rules) && object.spec.rules.all(r, !has(r.http) || r.http.paths.all(p, has(p.backend.service)
        && (!has(p.path) || p.path.matches('^/[A-Za-z0-9/_.~%-]*$'))))
      message: "paths are plain, and lead to a Service"
    - expression: "!has(object.spec.ingressClassName) || object.spec.ingressClassName == 'traefik'"
      message: "the only ingress class is traefik"
    - expression: >-
        !has(object.metadata.annotations) || object.metadata.annotations.all(k, k.startsWith('push.slopkit.dev/')
        || k.startsWith('kubenix/') || k.startsWith('kubectl.kubernetes.io/') || k == 'traefik.ingress.kubernetes.io/router.entrypoints')
      message: "no annotations that change what Traefik or cert-manager do"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: push-personal-services
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["services"]
  validations:
    - expression: "(!has(object.spec.type) || object.spec.type == 'ClusterIP') && !has(object.spec.externalName) && (!has(object.spec.externalIPs) || size(object.spec.externalIPs) == 0)"
      message: "Services are of type ClusterIP, without externalIPs or externalName"
    - expression: "has(object.spec.selector) && size(object.spec.selector) > 0"
      message: "Services need a selector"
    - expression: >-
        !has(object.metadata.annotations) || object.metadata.annotations.all(k, k.startsWith('push.slopkit.dev/')
        || k.startsWith('kubenix/') || k.startsWith('kubectl.kubernetes.io/'))
      message: "no annotations that change what Traefik does"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: push-personal-volumes
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["persistentvolumeclaims"]
  validations:
    # The cluster writes down which volume it found. That may be an old one that
    # nobody uses, but one made for this claim has the claim's id in its name.
    - expression: >-
        request.operation == 'CREATE' || object.spec.?volumeName == oldObject.spec.?volumeName
        || object.spec.volumeName == 'pvc-' + object.metadata.uid
      message: "volumes are new ones: nobody chooses the volumeName"
    - expression: >-
        request.operation != 'CREATE' || (!has(object.spec.volumeName) && !has(object.spec.selector)
        && !has(object.spec.dataSource) && !has(object.spec.dataSourceRef)
        && (!has(object.spec.storageClassName) || object.spec.storageClassName != ''))
      message: "volumes are new ones: no volumeName, selector, dataSource or empty storageClassName"
EOT
  local kind
  # Ingresses last: personal_is_closed waits for that one.
  for kind in pods services volumes ingresses; do
    cat <<EOT
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: push-personal-${kind}
spec:
  policyName: push-personal-${kind}
  validationActions: [Deny]
  matchResources:
    namespaceSelector:
      matchLabels:
        ${PERSONAL_LABEL}: "true"
EOT
  done
}

# `node` has an address on the internet, too, where its own firewall trusts it.
emit_personal_limits() {
  local ns="$1" address
  cat <<EOT
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: push-personal
  namespace: ${ns}
spec:
  podSelector: {}
  policyTypes: ["Ingress", "Egress"]
  ingress:
    - from:
        - podSelector: {}
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              app.kubernetes.io/name: traefik
  egress:
    - to:
        - podSelector: {}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - { protocol: UDP, port: 53 }
        - { protocol: TCP, port: 53 }
    - to:
        - ipBlock:
            cidr: 0.0.0.0/0
            except:
              - 0.0.0.0/8
              - 10.0.0.0/8
              - 100.64.0.0/10
              - 127.0.0.0/8
              - 169.254.0.0/16
              - 172.16.0.0/12
              - 192.168.0.0/16
              - 224.0.0.0/4
EOT
  for address in "${@:2}"; do
    printf '              - %s\n' "$address"
  done
  cat <<EOT
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: push-personal
  namespace: ${ns}
spec:
  hard:
    requests.cpu: 500m
    requests.memory: 1Gi
    limits.cpu: "2"
    limits.memory: 2Gi
    limits.ephemeral-storage: 8Gi
    requests.storage: 10Gi
    persistentvolumeclaims: "3"
    pods: "10"
    services: "5"
    services.nodeports: "0"
    services.loadbalancers: "0"
    secrets: "40"
    configmaps: "20"
    count/ingresses.networking.k8s.io: "5"
    count/deployments.apps: "5"
    # \`pods\` counts only those that still run. A Deployment keeps ten old ReplicaSets.
    count/pods: "20"
    count/replicasets.apps: "60"
---
apiVersion: v1
kind: LimitRange
metadata:
  name: push-personal
  namespace: ${ns}
spec:
  limits:
    - type: Container
      # A container that says nothing gets this.
      defaultRequest: { cpu: 50m, memory: 128Mi, ephemeral-storage: 64Mi }
      default: { cpu: 500m, memory: 512Mi, ephemeral-storage: 1Gi }
EOT
}

# 1.2.3.4/32 of each node and what PUSH_PERSONAL_CLOSED adds. k3s writes no rules
# for IPv6, which every pod has on its own link: the node drops that.
personal_closed() {
  local addresses address
  addresses="$(kubectl get nodes -o jsonpath='{.items[*].status.addresses[*].address}')" || die "cannot read the nodes"
  for address in $addresses; do
    if [[ "$address" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then printf '%s/32 ' "$address"; fi
  done
  printf '%s' "${PUSH_PERSONAL_CLOSED:-}"
}

# The API server takes a moment to know a new policy, and a cluster that does
# not know the kind would let everything through. So no key leaves before the
# cluster has refused a host that is nobody's.
personal_is_closed() {
  local ns="$1" said
  for _ in $(seq 1 "${PUSH_PERSONAL_TRIES:-30}"); do
    said="$(kubectl create --dry-run=server -f - 2>&1 <<EOT || true
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: push-personal-try
  namespace: ${ns}
spec:
  rules:
    - host: not-yours.invalid
EOT
)"
    if [[ "$said" == *push-personal-ingresses*denied* ]]; then return 0; fi
    sleep 1
  done
  die "the cluster does not hold back apps of Personal Organisations, so '${ns}' gets no key: ${said}"
}

# new-personal-app <app> <repository id> <registry path> <host...>
# new-app for a stranger.
new_personal_app() {
  local app="${1:-}" repository="${2:-}" registry="${3:-}" found closed
  [[ "$registry" =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9][a-z0-9._-]*)+$ ]] || invalid "invalid place for images '$registry'"
  [ "$#" -ge 4 ] || invalid "an app needs an address"
  shift 3
  [[ "$app" == p-* ]] || invalid "app name '$app' has to begin with 'p-'"
  found="$(claim_name "$app" "$repository" "$@")"
  if [ -n "$found" ] && ! is_personal "$app"; then
    taken "The name '${app}' is in use on the cluster."
  fi
  [ -n "$found" ] || stands_apart "$app" true
  closed="$(personal_closed)"

  emit_personal_policies | apply_from_stdin >&2
  kubectl "$([ -n "$found" ] && echo apply || echo create)" -f - >&2 <<EOT
apiVersion: v1
kind: Namespace
metadata:
  name: ${app}
  labels:
    push.slopkit.dev/managed: "true"
    push.slopkit.dev/app: ${app}
    ${PERSONAL_LABEL}: "true"
    pod-security.kubernetes.io/enforce: baseline
  annotations:
    push.slopkit.dev/repository: "${repository}"
    push.slopkit.dev/registry: "${registry}"
    push.slopkit.dev/hosts: "$*"
EOT
  # shellcheck disable=SC2086 # a list of addresses
  emit_personal_limits "$app" $closed | apply_from_stdin >&2
  personal_is_closed "$app"
  emit_deploy_rbac "$app" personal_deploy_rules | apply_from_stdin >&2
  issue_kubeconfig "$app" "${app}-deploy"
}
