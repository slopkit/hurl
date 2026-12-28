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

After apply, `wait` blocks until the rollout finishes (`kubectl rollout status`,
or S3Bucket ready for static apps). It needs `deploy` optionally, and treats a
Deployment that is already `Available` at its current generation as success, so
a stale "progress deadline exceeded" verdict from an earlier rollout does not
fail the job. Set `PUSH_ROLLOUT_TIMEOUT` (default `180s`) to change the timeout.

Production deploys run on the default branch. Merge requests get a preview at `<app>-rev-<slug>.<rootDomain>`. Stopping the GitLab environment empties preview S3 buckets (static sites and `objectStorage`), then deletes the preview resources, which drops a preview's database. The s3-operator then deletes the empty Garage bucket and its key. Production buckets and databases stay deletion-protected.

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
the main Ingress's certificate. dockerfile apps only.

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

Deploy target (pick one in the consuming project):

- **Host k3s**: readable kubeconfig on the runner (default on omega)
- **SSH**: `DEPLOY_HOST` + `DEPLOY_SSH_PRIVATE_KEY` / `DEPLOY_SSH_KEY`
- **Explicit**: `KUBECONFIG` or `DEPLOY_KUBECONFIG` CI variable

See the [deploy component page](https://gitlab.techtailors.net/explore/catalog/slopkit/push) for all inputs.

## Deploying from Pile

Pile runs Checks instead of CI jobs. The deploy is the same: the same
`deploy.nix`, and the scripts the GitLab jobs run. Push shares two Checks,
`deploy` for the default branch and `preview` for Threads. In `.pile/checks.toml`:

```toml
[use.live]
from = "push"
version = "1.3.0"            # a tag or commit of push
file = "deploy"
with = { version = "1.3.0", root_domain = "example.com", url = "https://shop.example.com" }

[use.push]
from = "push"
version = "1.3.0"
file = "preview"
with = { version = "1.3.0", root_domain = "example.com" }
```

The version stands there twice because a shared Check cannot see which version
of itself it is. Further inputs: `deploy_nix`, `environment`, `kubeconfig`,
`after` (a Check that has to pass first) and `push` (the path of Push's
repository).

A Thread's preview is at `https://<app>-rev-<name>.<root_domain>`. The name comes
from the Thread's branch, and the address is shown at the Thread. When the Thread
settles, the preview is removed as `stop_review` does it on GitLab.

**Cluster.** Declare `DEPLOY_KUBECONFIG` in `secretspec.toml`: in the profile
`production` for `deploy`, and in `default` for `preview`. Code of any Thread can
read what is in `default`, so give previews an account that may do no more than
they need.

```toml
[project]
name = "shop"
revision = "1.0"

[profiles.default]
DEPLOY_KUBECONFIG = { description = "Kubeconfig for previews" }

[profiles.production]
DEPLOY_KUBECONFIG = { description = "Kubeconfig for production" }
```

The Machine has to offer `nix-build` and `image-build`. When the cluster's API has
a private address, name it in the Machine's `allow_networks`: Checks do not reach
inner networks otherwise. Nothing else in the cluster has to be reachable.

**Apps with secrets of their own.** A shared Check cannot take a list of secrets.
An app that uses `variables.NAME` in `deploy.nix`, or whose image is private, has
the Check in its own file:

```toml
[check.live]
when = ["main"]
shell = { nix = ["kubectl", "jq", "curl", "openssh", "buildah", "rclone"] }
machine = { features = ["nix-build", "image-build"] }
secrets = ["DEPLOY_KUBECONFIG", "SESSION_KEY", "REGISTRY_PULL_USER", "REGISTRY_PULL_PASSWORD"]
secret_profile = "production"
reads = ["push"]
environment = { name = "production", url = "https://shop.example.com" }
env = { PUSH_ROOT_DOMAIN = "example.com" }
run = '''
git clone --quiet --depth 1 --branch 1.3.0 "$PILE_URL/$PILE_ORG/push.git" /tmp/push
bash /tmp/push/ci/run-pile.sh deploy
'''
```

For a preview, use `when = ["thread"]`, leave `secret_profile` out, and set
`environment = { name = "review/{branch}", stop = "…" }`, where `stop` has the
same lines with `run-pile.sh stop`. The name has to begin with `review/`: that
makes it a preview. A deploy that is not one runs on the default branch only.

- Images go to Pile's registry, below the repository. `REGISTRY_PULL_PASSWORD` is
  a Pile token that may read the repository, and `REGISTRY_PULL_USER` any name.
  Without them the cluster gets the token of the run, which ends with it: a pod
  that moves to another node later cannot pull its image.
- Pile gives secrets as values, GitLab gives some as files. Name those that the
  app's build wants as files in `env`: `PUSH_SECRET_FILES = "CRAM_RELEASE_KEY"`.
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
