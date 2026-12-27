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

## Local development

Requires [devenv](https://devenv.sh/) (`direnv allow`). Run end-to-end tests with `./test/e2e.sh`.

## Contribute

Merge requests welcome on [slopkit/push](https://gitlab.techtailors.net/slopkit/push).
