# Hurl guide

Nix + Kubenix + k3s deployment scaffold for small web apps. Apps declare a `deploy.nix` contract; CI builds container images or uploads static files to S3 and applies Kubernetes manifests to a k3s cluster.

## Components

This project publishes reusable GitLab CI/CD components from the [CI/CD catalog](https://gitlab.techtailors.net/explore/catalog).

### deploy

Deploy an app to k3s using the omega shell runner (`tags: [nix, k8s]`). The consuming project must provide `deploy.nix`. A `flake.nix` is not required.

`deploy.nix` is either a plain attrset or a `{ variables, ... }:` function that
returns an attrset setting only `app`. Any other top-level attribute, such as
`imports` or `kubernetes`, fails evaluation so a branch cannot add cluster
objects outside the app schema. `app.name` must be an RFC 1123 DNS label of at
most 63 characters and cannot be `default`, `garage`, `kube-node-lease`,
`kube-public` or `kube-system`.

```yaml
include:
  - component: $CI_SERVER_FQDN/slopkit/push/deploy@main
    inputs:
      deploy_nix: deploy.nix
      push_root_domain: example.com
      environment_url: https://example.com
```

The component creates `deploy`, `wait`, `deploy_review`, `wait_review` and
`stop_review`. A project adds a job of the same name only for what is genuinely
its own; GitLab merges it over the component's definition, so the script,
variables, tags and rules stay:

```yaml
deploy:
  needs: [test, build]
```

`production: false` drops `deploy` and `wait`, and `review: false` drops the
three preview jobs, for a project that defines its own or has no previews:

```yaml
include:
  - component: $CI_SERVER_FQDN/slopkit/push/deploy@main
    inputs:
      push_root_domain: example.com
      review: false
```

Every Push job retries twice on a runner or GitLab failure (never on a script
failure) and times out after an hour.

Production deploys run on the default branch and are excluded from scheduled
pipelines. A project that does want a scheduled deploy overrides `deploy`'s
`rules`. Deploy and wait jobs are `interruptible: false`, so a newer pipeline
cannot cancel a rollout halfway.

`ci/deploy.sh` enforces the branch itself: a non-preview deploy exits before it
evaluates `deploy.nix`, logs in to a registry, builds, uploads, or calls the
cluster unless `CI_COMMIT_BRANCH` equals `CI_DEFAULT_BRANCH`. Job `rules:` and
`.push:production-rules` are a convenience, not the security boundary; widening
them on a feature branch still fails before the cluster is touched. Previews
(`PUSH_PREVIEW=1` or a `review/*` environment) stay allowed on merge request
branches. For a local run off the default branch, set
`PUSH_ALLOW_NON_DEFAULT_BRANCH=1`.

A `dockerfile` deploy logs in to the registry in a file of its own
(`REGISTRY_AUTH_FILE`, or `DOCKER_CONFIG` for docker) that it deletes when it
ends, so deploys on one runner do not replace each other's login. It starts as a
copy of the logins the runner's user or the job has, for private base images and
Docker Hub.

After apply, `wait` blocks until the rollout finishes (`kubectl rollout status`,
or S3Bucket ready for static apps). It needs `deploy` optionally, and treats a
Deployment that is already `Available` at its current generation as success, so
a stale "progress deadline exceeded" verdict from an earlier rollout does not
fail the job. Set `PUSH_ROLLOUT_TIMEOUT` (default `180s`) to change the timeout.
The `deploy` job waits for the same rollout before it
[removes what left `deploy.nix`](#removing-what-left-deploynix), and stays green
when that rollout is not ready: `wait` is the job that fails.

Production deploys run on the default branch. Merge requests get a preview at `<app>-rev-<slug>.<rootDomain>`. Stopping the GitLab environment empties preview S3 buckets (static sites and `objectStorage`), then deletes the preview resources, which drops a preview's database and its [copies of live data](#previews-with-live-data). The s3-operator then deletes the empty Garage bucket and its key. Production buckets and databases stay deletion-protected.

### How long an app is away

With `deploy.strategy = "rolling"` the new pod answers before the old one stops, so
nobody notices. An app with one replica and storage cannot do that: two pods may not
hold its volume. Its old pod stops first (`recreate`), and it is away until the new
one answers. In that order:

1. The node downloads the new image while the old pod still serves. When that fails,
   the deploy ends and nothing was stopped. `PUSH_PULL_TIMEOUT` (900) is how many
   seconds one image may take.
2. The old pod gets SIGTERM, and ends when the app does, at the latest after
   `deploy.terminationGracePeriodSeconds` (30).
3. The new pod starts and is asked at `healthPath` until it answers: first after 5
   seconds, then every 10.

An app that starts at once can be asked sooner:

```nix
components.web = {
  healthPath = "/health";
  readiness = { initialDelaySeconds = 2; periodSeconds = 5; };
};
```

### Removing what left deploy.nix

Every object a deploy applies carries the label
`push.slopkit.dev/app-name: <app name>`, a preview's own name for a preview. Once
the deploy's rollout is ready, it deletes each object of the app's namespace
that has the label, is not in the manifest it just applied, and is of one of
these kinds: Deployment, Service, ConfigMap, Secret, Ingress and Traefik
Middleware. So a path taken out of `sso.publicPaths` loses its Ingress, a new
`app.domain` or a dropped `extraDomains` entry loses the old Ingress, a removed
component loses its Deployment and Service, and an `env` that is no longer
declared loses its Secret. The log says `pruned <Kind>/<name>` for every
object.

Safety rules, each with a test in `test/prune-manifests.sh` (the order of the
steps in `test/deploy-prune.sh`):

- Nothing is deleted before the rollout is ready, or when the manifest is
  empty, is not JSON, or has an object without the label, in another namespace
  or of another app. A rollout that is not ready leaves the log line
  `NOT PRUNING`, and the `wait` job fails as before.
- Nothing is deleted unless the cluster, read once, is in the state of this
  deploy: every object of the manifest is there and carries this manifest's
  `kubenix/hash` label, and every Deployment has finished rolling out (all
  replicas updated and Available). Otherwise the log says `NOT PRUNING` with
  the object and the reason, and a later deploy tries again. The hash is what
  tells a deploy that a newer one has applied over it while it waited for its
  rollout: the older job would otherwise delete what the newer one added. A
  rolling update that never finished is the other case: the old pods still
  serve, `wait` accepts the Deployment because it is Available, and those pods
  still use the Secrets and Services that are about to go.
- A PersistentVolumeClaim, S3Bucket, Database, ServiceAccount or Namespace is
  never deleted: they hold data or access, and the manifest cannot make them
  again. Delete a volume, bucket or database that left `deploy.nix` by hand.
- Only an object that `kubectl apply` made (it has the last-applied
  annotation) and that nothing owns (no `ownerReferences`) is deleted. The
  registry pull secret and the credential's token Secret carry no label, a
  Secret that cert-manager or an operator writes has no such annotation or
  has an owner, and a Secret made by hand has no label: none of them is touched.
- An Ingress whose host moved to another Ingress of `deploy.nix` that names a
  different TLS Secret, such as a new `app.domain` that keeps the old one as an
  `extraDomains` entry, stays until that Secret holds a certificate: the log
  says `kept Ingress/<name>`, and the next deploy deletes it. The old Ingress is
  the one that has a valid certificate until cert-manager has issued the new one.
- A prune that fails does not make the deploy red, whose rollout is good. The
  log has `PRUNE FAILED` and the errors, the rest of the deploy finishes, and
  then `deploy.sh` ends with exit code 75. The component lists that code under
  `allow_failure: exit_codes`, so the GitLab job is orange, `wait` and the
  stages after it run, and the pipeline passes with a warning. In Pile
  (`ci/run-pile.sh`) the step runs the wait and ends with 75, which is red
  there. A path that is still public because a prune failed has to be seen, so
  look at an orange `deploy` job; the next deploy tries again.
- The CI/CD variable `PUSH_PRUNE` switches it, whatever its case: `off` (or
  `0`, `false`, `no`) removes nothing (a project or a group can set it),
  `dry-run` makes the log say `would prune <Kind>/<name>` and delete nothing,
  and unset, `on` (or `1`, `true`, `yes`) deletes. Any other value is a typo: it
  deletes nothing and fails the prune loudly.

Objects applied before the label existed have none and stay. After the prune the
log lists them under `Leftovers`, with the kind and name of each that a Push
deploy made and `deploy.nix` no longer names. A deploy never deletes them: check
each and delete it by hand, for example
`kubectl delete ingress <name> -n <app>` with the app's credential. If the
list cannot be read, the log says so instead of listing nothing.

Limits of the label:

- One `app.name` in one `deploy.nix`: two files that name the same app share a
  namespace, and each deploy deletes what the other declared.
- A changed `app.name` is a new namespace. The deploy neither deletes nor lists
  what is in the old one, public paths included: remove the old namespace by
  hand.
- Two deploys of one app at the same time: the one that finishes its rollout
  second finds the other's hash and deletes nothing. A gap of a moment remains
  between its read of the cluster and its delete, so give deploy jobs that can
  overlap a `resource_group`.

### Built static sites

A static app can build itself before upload. `build.command` runs in the
`deploy.nix` directory with `build.packages` (nixpkgs attribute names, default
`[ "bun" ]`) on `PATH`; `staticRoot` uploads that directory's whole tree,
dotfiles such as `.well-known/` included, in place of `staticPaths`:

```nix
{
  app = {
    name = "my-site";
    type = "static";
    build.command = "bun install --frozen-lockfile && bun run build";
    staticRoot = "dist";
  };
}
```

A failing build fails the deploy before anything is uploaded. `staticRoot` is
for `type = "static"` only, and cannot be combined with `staticPaths`.

### CORS and externally written buckets

`cors.enable` makes a static app answer cross-origin requests on its primary
host. Push adds a Traefik `headers` Middleware to the app's ingress, so the
headers come from the ingress rather than the bucket's S3 CORS rules, and no
bucket-owner key is needed. Traefik answers preflight (`OPTIONS`) requests
itself, before SSO. The defaults allow any origin to `GET`, `HEAD` and
`OPTIONS`; `cors.allowOrigins`, `cors.allowMethods`, `cors.allowHeaders` and
`cors.maxAge` narrow them.

`staticUpload = false` deploys the bucket, its key and the ingress but uploads
nothing, for a bucket another tool fills (an image repository written by
`rig publish`, for example). Leave `staticPaths`, `staticRoot` and
`build.command` unset. A bucket that already exists under the app's domain is
adopted with its objects, and uploads never delete objects.

```nix
{
  app = {
    name = "my-repo";
    type = "static";
    domain = "repo.example.com";
    staticUpload = false;
    cors.enable = true;
  };
}
```

Both options are for `type = "static"` only.

### Public paths on an SSO app

`sso.enable` puts every route of the app behind SSO. `sso.publicPaths` lists
path prefixes that stay open, such as a public JSON endpoint on a panel. Push
gives them a second Ingress without the SSO middleware, routed to the
component whose prefix covers each path longest on the same host. It shares
the main Ingress's certificate. dockerfile apps only. A path removed from
`publicPaths` loses its Ingress at the next deploy
([Removing what left deploy.nix](#removing-what-left-deploynix)).

```nix
{
  app = {
    name = "panel";
    type = "dockerfile";
    domain = "panel.example.com";
    sso = {
      enable = true;
      publicPaths = [ "/public" ];
    };
  };
}
```

### Postgres and object storage

dockerfile apps can ask for a database and a private bucket in `deploy.nix`:

```nix
{
  app = {
    name = "my-app";
    type = "dockerfile";
    postgres.enable = true;        # db-operator Database on DbInstance `postgres-main`
    objectStorage.enable = true;   # s3-operator S3Bucket `my-app` on S3Instance `garage`
  };
}
```

Every component gets `DATABASE_URL` (plus `POSTGRES_DB`, `POSTGRES_USER`,
`POSTGRES_PASSWORD`) and `S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`,
`S3_SECRET_ACCESS_KEY`, `S3_REGION` (plus the `AWS_*` equivalents) through
envFrom. Pods start once the operators have written the Secrets. Override
`postgres.instance`, `objectStorage.instance` or `objectStorage.bucket` when
the cluster names differ. `apps/example-data` reads and writes both.

### Previews with live data

A preview starts empty. With `previewData = "copy"` it starts with a copy of the
live Postgres database (`postgres`) and of the live volumes (`storage`):

```nix
{
  app = {
    name = "my-app";
    type = "dockerfile";
    postgres.enable = true;
    previewData = "copy";
  };
}
```

**The copy is complete.** Whoever can run code in a preview can read every user's
data and every secret the app keeps in its database or on its volume, and the
copied accounts and sessions work on the live app too. Set it only where everybody
who can push may see all of that.

- Only what the default branch has deployed counts: that deploy leaves a ConfigMap
  `push-preview-data` in the app's namespace, and the provisioner asks for it. A
  branch that sets `previewData` itself gets no copy. So the first preview with live
  data comes after the setting has been deployed.
- A preview keeps its copy, and what is changed in it, through every deploy, until it
  is removed. In Pile the button "Fresh copy" puts a new copy in its place, elsewhere a
  deploy with `PUSH_FRESH_DATA=1` in its environment. When that copy cannot be made, the
  preview keeps what it had.
- GitLab passes no variables to a job that starts by itself, such as `deploy_review`.
  There, run `stop_review` and then `deploy_review` again. Its volumes are then as they
  are live now, and its database at most a day old.
- A preview from before the setting has data of its own and keeps that until somebody
  asks for a fresh copy.
- Files in `objectStorage` are not copied. Rows that point to them have none in the
  preview.
- The preview runs next to the live app with the same data: what it does by itself,
  such as sending mail or calling another service, it does with real addresses. Give it
  test keys through `variables.NAME`.

**What it costs.** Postgres cannot clone a database that is in use, so the provisioner
keeps one prepared copy for each app (`push-copy-<app>`), made with `pg_dump` and at
most a day old, and clones that. On btrfs and XFS a clone, and the copy of a volume,
shares its blocks with the original: it takes seconds and no space until something
changes. On other file systems, such as ext4, each preview is a full copy. The prepared
copy goes with the app's last preview. SQLite databases on a volume are copied whole
while the app writes to them; its writes wait for as long as one file takes.

Needs the provisioner (`PUSH_PROVISION_URL`). It brings Postgres programs of its own
(`push.provision.postgresqlPackage`, version 18), which must not be older than the
server. Clones need a server of version 18 or newer; an older one makes full copies.

### Previews without an image

Building an image, pushing it and pulling it again can take longer than the change
itself. With `previewFiles` a preview gets its files while it runs:

```nix
components.web = {
  dockerfile = "Dockerfile"; # production, as before
  port = 3000;
  healthPath = "/health";
  previewFiles = {
    image = "docker.io/library/node:26"; # any image with `sh` and `tar`
    from = "dist";                       # a folder, or a .tar, .tar.gz or .tar.zst file
    run = "exec node server.js";         # starts the app, in that folder
  };
};
```

The first deploy of a preview starts `image`. Each deploy sends it `from` and starts
`run` again, in the same pod and with the same database and volumes. When only files
are new, Push skips everything else. Push does not know what the app is written in:
make `from` before the deploy, in a step or job that keeps what it compiled. With
nothing to compile, `from = "."` sends the repository without `.git`.

- A version that does not answer at `healthPath` fails the deploy, which then shows
  what the app said. Push asks with the image's `curl` or `wget`; without them, the
  readiness probe decides.
- `env` belongs to the pod. A value that is different for each commit, such as its
  hash, replaces the pod with each deploy. Put it into a file instead.
- The app is away while it starts again. The files are not on a volume: a pod that
  the cluster replaces waits for the next deploy.
- `user` is the number of the user it runs as. Without it, that is the image's.
- Push never empties the database or a volume, and does not know what an app keeps
  there. When a branch changes a migration that its preview already ran, the app has
  to begin anew by itself. Make a list of what the data depends on where you build,
  and compare it at the start:

  ```sh
  # before the deploy, into the folder of `from`
  git ls-files -s migrations seed >dist/data-version

  # in the command of `run`; /data is a volume of the component
  if ! cmp -s data-version /data/version; then
    ./empty-and-seed && cp data-version /data/version
  fi
  ```

### Deploy credentials and provisioning

A deploy, wait or stop-preview job authenticates with a ServiceAccount scoped
to the app's own namespaces. It never uses the k3s admin kubeconfig, a
runner's `$HOME/.kube/config`, an in-cluster token or an SSH admin path, and it
fails before applying anything when its credential is missing.

Namespaces covered:

- production: `<app>` (Role and RoleBinding `<app>-deploy`)
- previews: `<app>-rev-<slug>` (the same Role and RoleBinding named after the
  preview namespace)
- the `garage` Service: read-only (`get`), restricted to the single Service by
  `resourceNames: ["garage"]`, so the S3 upload can resolve its ClusterIP

The namespaced Role grants get, list, watch, create, update, patch and delete
on pods, services, secrets, configmaps, persistentvolumeclaims, deployments,
replicasets, ingresses, Traefik middlewares, S3Buckets and db-operator
Databases; create on `pods/exec`; read on events and serviceaccounts plus
get/patch/update on serviceaccounts (the pull-secret annotation); and read on
`garage` Services. It grants nothing on Namespaces, Roles, RoleBindings, CRDs,
ClusterIssuers or any cluster-scoped object, and nothing in another app's
namespace or in `garage` beyond that one Service read. Static app Ingresses and
redirect Middlewares live in the app namespace; a `garage` ExternalName Service
in the app namespace points at the Garage website service.

A credential that may create pods could still mount the node's disk and read the
admin kubeconfig. So every app and preview namespace enforces the Pod Security
level `baseline`: no host paths, host networking or privileged containers. An app
with `components.<name>.privileged = true` has to be listed in
`push.provision.privilegedApps`; its jobs, previews included, can then become root
on the node.

**Provision a new app (operator, on the cluster host).** `provision-app.sh`
runs with the admin kubeconfig, creates the namespace, ServiceAccount, Role and
RoleBindings, and prints the production kubeconfig. An existing namespace that
Push did not create needs `--adopt` (for example `provision-app --adopt my-app`)
so a typo cannot bind the app's ServiceAccount into `cert-manager` or another
system namespace:

```bash
PUSH_ADMIN_KUBECONFIG=/etc/rancher/k3s/k3s.yaml \
  ci/provision-app.sh provision-app my-app > my-app.kubeconfig
```

On the server VM the same helper is installed as `push-provisioner`
(`server-vm/provisioner.nix`). Then in the consumer GitLab project set:

- `PUSH_DEPLOY_KUBECONFIG_MY_APP` (Protected File; do not mask, GitLab cannot
  mask multiline values, and an unprotected variable is exposed to merge request
  pipelines): `my-app.kubeconfig` (`PUSH_DEPLOY_KUBECONFIG` works for a
  single-app project). Previews only need the provisioning token, so a preview
  job has no reason to read this variable once it is marked Protected.
- `PUSH_PROVISION_TOKEN_MY_APP` (masked): the app's provisioning token
  (`PUSH_PROVISION_TOKEN` for a single-app project)

`<APP>` in either variable name is the app name uppercased with every other
character replaced by `_` (for example `my-app` becomes `MY_APP`).
- `PUSH_PROVISION_URL`: the provisioner service URL (for the local VM,
  `http://127.0.0.1:18787`)

**Preview and privileged operations.** A preview job asks the provisioner to
ensure `<app>-rev-<slug>` exists with its own RoleBinding and to issue a
short-lived token for that namespace. `stop_review` asks the provisioner to
remove the preview namespace and its RBAC after purging buckets. The provisioner
also imports an image after a registry push failure, pulls the pinned
`static-nginx` image, and refreshes the VM welcome banner. It accepts only
requests naming an existing app's previews (`<app>-rev-*`), refuses to delete a
namespace without the provisioner's `push.slopkit.dev/preview-of=<app>` label,
and only imports image tars whose repository path is under the app's configured
`registry` prefix with the app's own repository name (`<registry>/<app>`,
`<registry>/<app>/<component>`, or the same with `<app>-rev-<slug>`).

The provisioner service (`server-vm/provisioner/provision-server.py`) reads a
root-only JSON token file (default `/etc/push-provision/tokens.json`). Each
entry carries the app's token and the registry project prefix whose image
repositories the app may import:

```json
{"my-app": {"token": "a-long-random-secret", "registry": "registry.example/slopkit/my-app"}}
```

`server-vm/provisioner.nix` installs it on the server VM (`push.provision`
options; the local VM enables it with test tokens). **Operator step on omega:**
the credential boundary only holds once the runner no longer exposes an admin
kubeconfig to jobs. Remove the runner-readable copy (`$HOME/.kube/config`), make
`/etc/rancher/k3s/k3s.yaml` root-only (`--write-kubeconfig-mode 600`), drop the
`deploy` user's NOPASSWD sudo rules, run the provisioner service as root on
127.0.0.1:7878 with the tokens file and `PUSH_API_SERVER=https://127.0.0.1:6443`,
and set Traefik `providers.kubernetesIngress.allowExternalNameServices: true`.
Check from a consumer MR job that `kubectl --kubeconfig=$HOME/.kube/config get
ns` fails. Without this step a consumer job that ignores Push scripts can still
read the admin kubeconfig.

**New apps from Pile.** With `push.provision.newApps` a server that signs its
requests makes an app without an operator: Pile does it when a person has said yes
to a new project. It gets the namespace, the deploy key and the provisioning token
of an app that nobody has yet, at a port of its own (7879):

```nix
push.provision.newApps = {
  enable = true;
  issuer = "https://code.example.com";   # its keys are at /.well-known/jwks.json
  organisations."<organisation id>" = "code.example.com/acme";   # where its images are
  domains = [ "example.com" ];
};
```

`POST /v1/apps` needs no body. Everything is in the bearer token, a JWT (ES256) that
the server signs: `iss`, `aud` = `push-provisioner`, `sub` = `pile:new-app`, `exp`,
`org`, `repository`, `repository_id`, `app`, and `hosts`, the names the app will
answer at. The answer is `{"app", "created", "kubeconfig", "token"}`: what
`provision-app` prints, and what the app's `PUSH_PROVISION_TOKEN` is.

| Answer | Why |
|---|---|
| 200 | Made, or made before for the same `repository_id`: the same token and a working key, with `"created": false` |
| 400 | A name or a host that is not one |
| 401, 403 | The token is not good, or not for this |
| 409 | The app or a host belongs to somebody else, or the host is not below `domains`. `error` says which, for a person |
| 503 | The server's keys cannot be read |

Nothing that exists is taken over: not a namespace, an app of the tokens file, a
privileged app, or a host in another namespace's Ingress. The namespace carries the
repository's id (`push.slopkit.dev/repository`). The tokens are in
`/var/lib/push-provision/apps.json`, for root only, and count at once. When that file
is lost, the same request makes a new token. To take an app away, delete its namespace
and its entry there, and restart `push-provisioner`.

**Apps of Personal Organisations.** In Pile everybody can have an Organisation of
their own. What they start there is a stranger's code, and the deploy key of an
ordinary app is not for strangers: it can name any bucket, database or host, its pods
reach every service of the cluster, and its token puts images on the node. With
`push.provision.newApps.personal` such an app gets a place that the cluster itself
closes, whatever its key asks for. Off by default:

```nix
push.provision.newApps.personal = {
  enable = true;
  registry = "code.example.com";     # images of an app are below code.example.com/<organisation>/<repository>
  domains = [ "example.app" ];       # one label below, and nothing else is there
  # each = 3; most = 20;             # apps of one person, and of all
  # closed = [ "203.0.113.7/32" ];   # addresses they cannot reach either
  # k3sDataDir = "/var/lib/rancher/k3s"; dns = "10.43.0.10";   # when your k3s has others
  backup = {                         # or `enable = false`, and tell people so
    to = "s3:https://s3.example.com/personal-apps";
    keyFile = "/run/secrets/…"; secretFile = "/run/secrets/…"; passwordFile = "/run/secrets/…";
  };
};
```

The same request makes it, when the token has the claim `personal` = true and
`org_slug`, and its organisation is not in `organisations`. What is different:

| | |
|---|---|
| Name and hosts | `p-…`, and one to three hosts directly below `domains`. Next to `p-shop` there is no `p-shop-two`: Traefik could take a Service of the one for a Service of the other |
| Network | In: Traefik. Out: DNS and the internet. No other app, no service of the cluster, not the Kubernetes API, no private address and none of the nodes, the public one included |
| What its key can make | Deployments, pods, Services of type ClusterIP, Ingresses for its own hosts, volumes, secrets, config maps. No databases, buckets or Middlewares, and no `affinity`, which could keep every other app off the node |
| Containers | Only images below its own registry path. Root in them is nobody on the node (`hostUsers: false`), with the seccomp profile of the container runtime, without raw sockets, and Pod Security `baseline` |
| Limits | 2 CPUs, 2 GB of memory, 10 pods, 3 volumes of 10 GB together |
| Volumes | New ones. Nobody chooses an existing one, neither at the start nor later |
| Certificate | The default one of Traefik, which has to be for `*.<domain>` |
| Previews, provisioning token | None. The answer has no `token` |

A NetworkPolicy, a ResourceQuota, a LimitRange and four ValidatingAdmissionPolicies
(`push-personal-*`, for the whole cluster, about namespaces with the label
`push.slopkit.dev/personal` only) do this. The helper makes them with each request, and
hands out no key before the cluster has refused an Ingress with a host that is not the
app's. `./test/personal-apps.sh` tries all of it on a real k3s in a VM.

**What the node adds.** A NetworkPolicy has gaps. k3s writes its rules a moment after a
pod runs, and a connection from that moment lives on. It takes them away when somebody
force-deletes the pod, while its processes go on for a while. It writes none for IPv6, and
every pod has a link-local address. So these pods run with a RuntimeClass of their own,
`push-personal`, which is `runc` with one step before it: the node takes the pod's network
interface into its own rules (the nftables tables `push_personal`) before the first process
runs. From there it lets IPv4 through to the internet, to pods of the same app and to the
cluster's DNS, and nothing else. When a part of this is missing, these pods do not start.
Other pods keep the runtime they had, and no rule is about them.

- Switching the option on restarts k3s once, which is how it reads a new runtime. Pods go
  on, and the API is away for some seconds. k3s's `config-v3.toml.tmpl` must not be
  somebody else's.
- Remove these apps before you switch it off. Without the runtime the node can neither
  start nor stop them.
- `systemctl status push-personal` and `nft list table inet push_personal` show it.

- **Take a domain that carries nothing else.** A site can read and set the cookies of its
  whole domain. Below `example.com` it would get the login of everybody who is signed in
  for all of `example.com`. Products of different people still share `example.app`, until
  that is on the [Public Suffix List](https://publicsuffix.org).
- It needs Kubernetes 1.34 or newer (Pod Security refuses probes with a `host` since then), network policies that count (k3s has them on), and
  Traefik in `kube-system` with the label `app.kubernetes.io/name=traefik`.
- What stays open: containers share the node's kernel, and the node's disk can be filled by
  a volume of k3s's local storage that grows past its size, or by large images.
- Backups are made by the node, [see below](#backups-of-these-apps).

In `deploy.nix` such an app says `personal = true`, which leaves out the certificate of its
own and adds what its containers have to say. It cannot use `sso`, `postgres`,
`objectStorage`, `localOnly`, `privileged`, a component without a Dockerfile, or `static`:

```nix
app = {
  name = "p-shop";
  type = "dockerfile";
  personal = true;
  domain = "shop.example.app";
  components.web = { dockerfile = "Dockerfile"; port = 8080; storage.enable = true; };
};
```

Missing credential behaviour: with no `PUSH_DEPLOY_KUBECONFIG(_<APP>)` (or, for
previews, no provisioning token/URL) the job exits non-zero and names the
missing variable and this section before any cluster write. A production deploy
off the default branch is refused before credential resolution by the branch
guard above. A namespace missing because provisioning has not run fails the
apply with a message pointing here.

#### Backups of these apps

`push-personal-backup.timer` saves what these apps store every night at 21:00 UTC, with
[restic](https://restic.net), to a bucket that holds nothing else. The node does it, and
nothing of it is in an app's namespace: no pod, no secret, no schedule. So neither the app
nor its deploy key can meet a key of the store.

| | |
|---|---|
| What | The volumes of each app, all as of one moment. Databases are as after a power cut, which SQLite and Postgres repair when they start. Not the app's secrets and not its images: the next deploy brings them |
| Where | `<to>/<app>.<uid of its namespace>`, a repository for each app with a password of its own. An app that is deleted and made again under the same name begins a new one |
| How long | The last 3, one for each of 7 days and one for each of 4 weeks. 30 days after an app is deleted (`days`), its backups go too, and the old versions in the bucket when its own rule says so |
| Limits | 10 GB (holes in files and extended attributes count) and 500,000 files for each app, an hour for its backup, and three times its 10 GB in the store. An app that changes everything each day keeps only its last 3 backups |
| What is not saved | An app beyond its limit, and a subvolume of btrfs that an app made in its volume. The app gets no new backup then, and is reported |

It needs a volume directory on **btrfs** (`volumes`, k3s's local storage). What these apps
store is the work of strangers, and only a read-only snapshot is safe to read as root: in
live files an app could swap a directory for a symbolic link while the backup walks through
it. On another file system nothing is saved, and that is reported.

**Before you switch it on:**

1. Make a bucket, and an access key that may list, read, write and delete in this bucket and
   reach no other. A key that reaches more would give away your other backups with it.
   Let the bucket keep old versions for 30 days (versioning, and a rule that removes
   versions after that), and give the key no right to versions or to these settings. Whoever
   becomes root on this server can then still not erase what was there.
2. Make the main password, 32 characters or more: `openssl rand -hex 32`. **Keep a copy
   outside of this server.** Without it nobody reads the backups.
3. After the rebuild: `systemctl start push-personal-backup && push-personal-backup list`. It
   fails when the store does not answer or does not know the key.

**When one fails** the unit fails, and the next app gets its turn. Each app has an entry in
the ConfigMap `push-personal-backups` in `kube-system`, with `saved`, `problem` and `note`,
for whatever watches your cluster. `all` is about the store, and its `at` is when the
program ran last. Look at `saved` and at that `at`, too: a node that is off reports nothing.

**Put one back.** On the node, as root. All that the app stores is replaced:

```console
# push-personal-backup list                                   # the apps in the store
# push-personal-backup list p-shop.0b5c…                       # the backups of one
# kubectl -n p-shop scale deployment --all --replicas=0        # the app is away from here on
# push-personal-backup restore p-shop                          # the last one, or --at 1a2b3c4d
# kubectl -n p-shop scale deployment --all --replicas=1
```

- What was there before stays beside it as `before-<time>.<volume>` until you remove it.
- `--volume data` puts back only this volume.
- **The app was deleted:** let its owner deploy it again, and stop it. Then `restore p-shop
  --from p-shop.<old uid>`. Only the repository that the backup came from can get it. A
  repository that was deleted and made again under that name may be somebody else's: ask first.
- **The node is gone, and there is a new one** with the same bucket, key and main password:
  as for an app that was deleted. `list` shows what the old node saved. The new one does not
  know when those apps ended, so it never erases these backups.
- **There is no node:** on any machine with restic, rclone and python3, the key, and the main
  password in a file `main-password`. The password of an app is made from the main one and
  the name of its repository. `lsf` shows those names, and `snapshots` which folder is which
  volume:

```console
$ export AWS_ACCESS_KEY_ID=… AWS_SECRET_ACCESS_KEY=… AWS_DEFAULT_REGION=…
$ rclone lsf --s3-provider Other --s3-env-auth --s3-region "$AWS_DEFAULT_REGION" --s3-endpoint https://s3.example.com :s3:personal-apps
$ id=p-shop.0b5c…
$ export RESTIC_PASSWORD="$(python3 -c "import hmac, sys; print(hmac.digest(sys.stdin.read().strip().encode(), sys.argv[1].encode(), 'sha256').hex())" "$id" < main-password)"
$ restic -r "s3:https://s3.example.com/personal-apps/$id" snapshots
$ restic -r "s3:https://s3.example.com/personal-apps/$id" restore latest --target back
```

  Unpack it where nobody else gets to. It is a stranger's data, and may hold programs with
  the setuid bit.

See the [deploy component page](https://gitlab.techtailors.net/explore/catalog/slopkit/push) for all inputs.

## Deploying from Pile

Pile runs Workflows, written for [Crank](https://code.slopkit.dev/slopkit/crank).
The deploy is the same: the same `deploy.nix`, and the scripts the GitLab jobs run.
[crank/](../crank) has two steps, published as `@slopkit/push`: `deploy` for the
default branch and `preview` for Threads. In `.pile/main.ts`:

```ts
import { main } from "@slopkit/crank/pile";
import { deploy, preview } from "@slopkit/push";
import { secrets } from "./org.ts";

const domain = "example.com";
export default main({
  before: { preview: preview({ domain, kubeconfig: secrets.PREVIEW_KUBECONFIG }) },
  after: (landed) => landed.step({
    live: deploy({ url: "https://shop.example.com", domain }, { use: { kubeconfig: secrets.DEPLOY_KUBECONFIG } }),
  }),
});
```

Both take `manifest` (`deploy.nix`) and `push`, the tag or commit of Push whose
scripts run. Without it that is the one this version of the package was made with.
The scripts come from the repository `push` in the same Organisation. `deploy` takes
`from`, such as `acme/push`, to have them from another Organisation's: then everybody
has to be able to read that repository, and the packages of its Organisation.

A Thread's preview is at `https://<app>-rev-<name>.<domain>`. The name comes
from the Thread's branch, and the address is shown at the Thread. When the Thread
settles, the preview is removed as `stop_review` does it on GitLab.

When nobody looks at a preview for a while, Pile lets it sleep: its processes stop and
its database, volumes and buckets stay. It wakes with the same data. A preview that
started with a copy of the live data says when that was made, and Pile
offers a fresh one.

The preview clones Push's repository while it runs. A person who pushes needs
the right to read it. An agent's token reaches only the repositories of its
Thread, so Push's repository has to allow it, on its default branch in
`.pile/settings.toml`. The code of every Thread in `shop` can then read Push's
repository:

```toml
[checks]
threads_read_by = ["shop"]
```

**Static apps.** A Check has no way into the cluster's network, so it uploads to
`https://s3.<domain>`. When that does not answer, as from a Machine on the cluster's own
server that may not reach it (`allow_addresses` of the runner), the files go through a pod
in the app's namespace. That takes longer, does not set `404.html` as the error page, and
the removal of a preview fails.

**Cluster.** Declare the kubeconfigs in `secretspec.toml`, the one for `deploy` in
the profile `production` and the one for `preview` in `default`. Code of any
Thread can read what is in `default`, so give previews an account that may do no
more than they need.

```toml
[project]
name = "shop"
revision = "1.0"

[profiles.default]
PREVIEW_KUBECONFIG = { description = "Kubeconfig for previews" }

[profiles.production]
DEPLOY_KUBECONFIG = { description = "Kubeconfig for production" }
```

The Machine has to offer `nix-build` and `image-build`. When the cluster's API has
a private address, or runs on the Machine itself, name it with its port in the
Machine's `allow_addresses`: steps do not reach it otherwise. Nothing else in the
cluster has to be reachable.

**Previews without an account of their own.** The account in `default` has to make
and remove namespaces, which few accounts may do for one app only. The
[provisioner](#deploy-credentials-and-provisioning) does it instead, and gives the
step a key for the one preview, where a Machine can reach it:

```ts
look: preview({ domain: "example.com", provisioner: "https://provisioner.example.com", env: [secrets.PUSH_PROVISION_TOKEN] }),
```

`PUSH_PROVISION_TOKEN` is the app's token, in the profile `default`. The provisioner
itself listens on 127.0.0.1 of the cluster's host, which no step reaches. What steps
get is a port that knows previews only:

```nix
push.provision.previews.enable = true;   # 127.0.0.1:7880, see `host` and `port`
push.provision.apiServer = "https://cluster.example.com:6443";   # goes into the keys
```

Lead a name with HTTPS to it, then any Machine can put up previews. Every request
wants an app's token, and gets no further than previews of that app. The apps in
`privilegedApps` are refused there, since whoever has such a token can become root on
the host. Do not put a proxy before it that decrypts the traffic and passes it on
without HTTPS, such as Cloudflare in the mode Flexible: the answers have keys in
them. The step that copies live data waits for its answer as long as the copy takes.

A cluster that nobody outside reaches keeps the first port (7878) instead. Then the
Machine has to be the cluster's host: give that a second address that only the host
itself has, forward it to the provisioner, name it in the Machine's
`allow_addresses`, and give the Machine a word in `features` that the step asks for
in `has`.

**Apps with secrets of their own.** Name the secrets that the app reads through
`variables.NAME` in `deploy.nix` in `env`, and those of a private image as well:

```ts
live: deploy({ url, domain }, { use: { kubeconfig: secrets.DEPLOY_KUBECONFIG }, env: [secrets.SESSION_KEY, secrets.REGISTRY_PULL_USER, secrets.REGISTRY_PULL_PASSWORD] }),
```

`preview` takes `env` too, next to its other inputs. There only secrets of the
profile `default` are allowed.

- Images go to Pile's registry, below the repository. `REGISTRY_PULL_PASSWORD` is
  a Pile token that may read the repository, and `REGISTRY_PULL_USER` any name.
  Without them the cluster gets the token of the run, which ends with it: a pod
  that moves to another node later cannot pull its image.
- Pile gives secrets as values, GitLab gives some as files. Name those that the
  app's build wants as files in `files`: `files: ["CRAM_RELEASE_KEY"]`.
- `DEPLOY_HOST` and `DEPLOY_SSH_PRIVATE_KEY` work as on GitLab.
- `nixpkgs#…` in a build is the nixpkgs Push is locked to.

`ci/lib/ci-env.sh` is the only place where the deploy reads `CI_*` or `PILE_*`.

## One-VM installs

For a product other people run on their own VM. Describe the public setup in a
file next to `deploy.nix`, usually `vm.nix`: `deploy.nix` tends to hold your own
domains and tenants.

```nix
{ variables, ... }:
{
  app = {
    name = "notes";
    type = "dockerfile";
    components.notes = {
      image = "registry.example.com/notes:latest";   # must be public
      healthPath = "/healthz";
      storage.enable = true;
      env = {
        ADMIN_TOKEN = variables.ADMIN_TOKEN;
        PUBLIC_URL = "https://${variables.SLOPKIT_HOST}";
      };
    };
    vm = {
      title = "Notes";
      baseUrl = "https://notes.example.com/vm";
      secrets.ADMIN_TOKEN = { from = "generate"; description = "Admin token"; };
      nextSteps = "Open https://@HOST@ and sign in with the token.";
    };
  };
}
```

```console
$ nix run "git+https://gitlab.techtailors.net/slopkit/push#vm-files" -- vm.nix dist/vm
```

| File | Use |
|---|---|
| `apt/` | signed apt repository with the package `slopkit-<name>`, which holds the setup |
| `install.sh` | adds the repository and installs the package: `curl -fsSL <url> \| sudo sh` on any Ubuntu 24.04+ or Debian 13+ x86_64 VM |
| `cloud-init.yaml` | paste as user data: DigitalOcean, Hetzner, Scaleway, Vultr and others |
| `aws.json` | CloudFormation template. A launch link needs a copy in S3: set `vm.awsTemplateUrl` |
| `azure.json` | ARM template for the "Deploy to Azure" link |
| `gcp.sh` | creates the VM from Google Cloud Shell |
| `linode.sh` | StackScript. A launch link needs its id: set `vm.linodeStackScriptId` |
| `links.json` | the launch links and file URLs that exist for this app |

A static site on Push can publish them. Push sets `PUSH_FLAKE` for the build,
and the Azure portal reads its template from the browser, so it needs CORS:

```nix
# Before the install, so no npm package runs while the key is there.
build.command = "bash \"$PUSH_FLAKE/ci/vm-files.sh\" vm.nix public/vm && rm -f \"$CRAM_RELEASE_KEY\" && bun install && bun run build";
staticRoot = "dist";
cors.enable = true;
```

**Signing.** VMs install only what your gpg key signed. Make one, and keep a copy:
without it, every VM has to run the install line again.

```console
$ gpg --quick-generate-key "Example releases" ed25519/cert,sign,auth - never
$ gpg --export "Example releases" > vm-keyring.gpg          # commit it next to vm.nix
$ gpg --armor --export-secret-keys "Example releases"       # CI file variable CRAM_RELEASE_KEY
```

Protect the variable and scope it to the production environment. Without it the
files are signed with a throwaway key, which is fine for previews and an error on
the default branch. To change the key, add the new one to `vm-keyring.gpg`
(`cat old.gpg new.gpg`), deploy, wait until the VMs have updated, then sign with
the new one. [Cram](https://cram.slopkit.dev) can sign its apps with the same key.

**What runs.** Each component is a Podman unit (`image`) or, with
`cram = { domain, channel, args }`, a Cram binary as a sandboxed systemd
service, which must listen on `127.0.0.1` and its `port`. For an app released from
Pile, set `cram.url` to its `update_url` instead of `domain`. Only Caddy is
reachable from outside. It gets a Let's Encrypt certificate for the domain, or a
short-lived one for the bare IPv4 address.

**Updates.** `slopkit-update` runs daily, unless `vm.autoUpdate = false`. It
installs new images and Cram releases, restarts what changed, and watches it for
30 seconds. A release that crashes, hangs or fails `healthPath` is undone and
not tried again; set `healthPath`, or only a crash is noticed. Going back
restores the program, not data the new release already changed. The OS installs
its own security fixes daily and never reboots by itself. The SSH login message
shows the last check, update problems and a waiting reboot.

The setup itself (service files, Caddy config, new `env`) is a Debian package, so
it updates with the OS security fixes and restarts only what changed. When the new
setup needs an answer that nobody gave yet, the app keeps running as it is and the
login message says to run `sudo slopkit-install`.

**Secrets.** `variables.NAME` is filled on the VM, not in CI. `vm.secrets.NAME`
says how: `from = "generate"` makes a random value there; `from = "ask"` asks
the person deploying, through a template parameter, an empty field in
`cloud-init.yaml`, or the terminal. `variables.SLOPKIT_HOST` is the VM's domain
or IP and needs no entry. Values live in `/etc/slopkit/secrets/`, readable by
root only. An asked value also stays in the VM's user data, which the cloud
account can read.

**Changing it.** `sudo slopkit-install` runs the setup again and keeps secrets and
data. `sudo SLOPKIT_HOST=notes.example.com slopkit-install` moves the VM to
a domain; `SLOPKIT_TLS=internal` uses a self-signed certificate on a private
network. `sudo apt remove slopkit-<name>` stops the app and keeps its data.

**Postgres.** `app.postgres.enable = true` runs a Postgres next to the app, and
every component gets the same variables as on the cluster: `DATABASE_URL`,
`POSTGRES_DB`, `POSTGRES_USER` and `POSTGRES_PASSWORD`. The password is made on the
VM; `variables.POSTGRES_PASSWORD` puts it into other values. The database is not
reachable from outside of the VM. It starts before the app, gets the fixes of its
major version with the daily update, and its data is in the Podman volume
`slopkit-postgres`. `vm.postgresVersion` (18) is the major version. Do not change
it once people have installed the app: a VM with data refuses the new setup and
keeps running as it is. Nothing makes backups; for a copy by hand:

```console
$ sudo podman exec slopkit-postgres sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' > copy.sql
```

**Limits.** One app per VM, and no `objectStorage`, `sso`,
`replicas`, `resources`, `extraPorts` or static apps: setting one is an error.
List the Debian packages your app needs in `vm.packages`; `vm.setup` runs inside
an upgrade and cannot use apt. The templates are linted
and the install is tested in local VMs; no template has been launched on a real
cloud account yet.

`test/vm-install.sh <vm.nix> [path]` boots a stock Ubuntu 26.04 image with the
generated cloud-init in KVM and checks HTTPS, a second install and a reboot.
`test/vm-update.sh` feeds a VM good and broken releases, `test/vm-package.sh` new
versions of the package, and `test/vm-postgres.sh` checks the database.

## Local development

Requires [devenv](https://devenv.sh/) (`direnv allow`). Run end-to-end tests with `./test/e2e.sh`.

## Contribute

Merge requests welcome on [slopkit/push](https://gitlab.techtailors.net/slopkit/push).
