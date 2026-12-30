# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `app.previewData = "copy"` for dockerfile apps: a preview starts with a copy of the live Postgres database and volumes and keeps it until it is removed. `PUSH_FRESH_DATA=1`, or "Fresh copy" in Pile, puts a new copy in its place. The provisioner makes the copies (`POST /v1/preview/data`), and only for apps whose live deploy allows it. On btrfs and XFS they share their blocks with the original.
- Previews in Pile keep their data while they sleep: the shared Check `preview` has a `sleep` command, which stops the processes only. It needs a Pile that knows it.
- Deploys from Pile: the shared Checks `deploy` and `preview` (`.pile/shared/`) and `ci/run-pile.sh` run the GitLab jobs' scripts, with a preview for every Thread that goes when the Thread settles. `ci/lib/ci-env.sh` is now the only place where the deploy reads `CI_*` or `PILE_*`. Nothing changes for projects on GitLab.
- `preview` for Pile takes `provision_url`: the provisioner then makes the previews and gives the Check a key for one of them, and the project needs no account that may make namespaces.
- `app.postgres.enable` for one-VM deploys: a Postgres next to the app, with the variables apps get on the cluster. `app.vm.postgresVersion` picks the major version.
- `cram.url` for one-VM deploys: the update address of a Cram app without a domain, such as one released from Pile.
- One-VM deploys: `ci/vm-files.sh <vm.nix> <directory>` (also `nix run <push>#vm-files`) turns an app description into a Debian package in a signed apt repository, an install script, a cloud-init file, and templates for AWS, Azure, Google Cloud and Linode. The VM runs public images as Podman units or Cram binaries as systemd services, behind Caddy with a Let's Encrypt certificate for its domain or its bare IP, and updates daily: `unattended-upgrades` installs new versions of the package, and `slopkit-update` new images and Cram releases. It goes back to the previous release when the new one crashes, hangs or fails its health check, and reports problems and waiting reboots at SSH login. `CRAM_RELEASE_KEY` is the gpg key that signs the repository. `app.vm` says how the VM fills each secret, which Debian packages the app needs and what to show after the install; options the VM backend does not support are refused.
- `app.sso.publicPaths` for dockerfile apps: path prefixes that bypass SSO, served through a second Ingress without the SSO middleware that shares the main one's certificate.
- `static` apps are served compressed (gzip, Brotli or Zstandard) by a Traefik `compress` Middleware. The bucket sent files as they are, so only a CDN in front compressed them.
- `app.cors` for static apps: a Traefik `headers` Middleware on the primary host's ingress sends CORS headers (default: any origin, `GET`/`HEAD`/`OPTIONS`) and answers preflights before SSO.
- `app.staticUpload = false` for static apps whose bucket another tool fills: the deploy owns the bucket, key and ingress but uploads nothing.

### Security

- Deploy, wait and stop-preview jobs now authenticate with a ServiceAccount whose RoleBindings cover only the app namespace (`<app>`) and its preview namespaces (`<app>-rev-*`) instead of the runner's kubeconfig. They cannot create or delete namespaces, write RBAC or cluster-scoped objects, or write in another app's namespace or in `garage`. App and preview namespaces with their RBAC are provisioned by a privileged provisioner service; static app routes moved into the app namespace, and image import, the static-nginx image pull and the VM welcome refresh go through the provisioner. On the server VM the deploy SSH user no longer has sudo or read access to the admin kubeconfig. App and preview namespaces enforce the Pod Security level `baseline`; apps with privileged components are listed in `push.provision.privilegedApps`.
- `deploy.nix` evaluation now rejects any top-level attribute other than `app`, such as `imports` or `kubernetes`, and requires `app.name` to be an RFC 1123 DNS label that is not a system namespace, so a deploy branch cannot emit cluster objects outside the app schema.
- `ci/deploy.sh` refuses a production deploy unless `CI_COMMIT_BRANCH` equals `CI_DEFAULT_BRANCH`, before it evaluates `deploy.nix`, logs in to a registry, builds or calls the cluster. Job `rules:` are no longer the only guard, so a feature branch that widens them still cannot deploy production. Previews (`PUSH_PREVIEW=1` or a `review/*` environment) still run on merge request branches; a local run off the default branch sets `PUSH_ALLOW_NON_DEFAULT_BRANCH=1`. A tag pipeline has no branch and is refused.
- `static-nginx` apps now run `docker.io/library/nginx:latest` with `imagePullPolicy: Always`, so a redeploy or pod restart picks up upstream nginx HTTP/2 fixes instead of the image cached on the node.

### Changed

- `static` apps upload Astro's content-hashed `/_astro/` files first and with `Cache-Control: public, max-age=31536000, immutable`, so returning visitors no longer check unchanged files again. All other files are uploaded as before.
- Preview (review) deploys no longer request their own Let's Encrypt certificate: their Ingresses carry no `cert-manager.io/cluster-issuer` annotation and no `tls` block, and Traefik serves its default certificate on `websecure`. Each preview branch used to issue a new certificate, and previews alone used up Let's Encrypt's 50 new certificates per registered domain per week. The cluster's default TLSStore should hold a `*.<rootDomain>` wildcard; production and custom-domain deploys still request their own certificate.
- `static-nginx` apps moved from the pinned `nginx:1.27.4-alpine` image to `docker.io/library/nginx:latest`, which the deploy job pulls for the target platform (`CONTAINER_PLATFORM`) before applying manifests.
- The `apps/example-web` frontend Dockerfile builds from `nginx:latest` instead of `nginx:1.27-alpine`.

### Fixed

- Removing a preview whose namespace is already gone still removes what the provisioner keeps for it.
- Two `dockerfile` deploys on one runner no longer use each other's registry login. All jobs of a shell runner are one user and shared podman's login file, so the later login replaced the earlier one, whose push failed with `requested access to the resource is denied`. Each deploy now logs in to a file of its own (`REGISTRY_AUTH_FILE`, or `DOCKER_CONFIG` for docker) and deletes it at the end. The logins that were there, for Docker Hub or a private base image, are copied into it.
- Static sites upload within seconds from a runner that does not reach the cluster's inner network: through a port-forward of the cluster's API. The upload used to try for minutes before a pod in the cluster took over, and removing a preview could not empty its bucket at all.
- Deploy jobs no longer write `~/.config/nix/nix.conf` on the runner. The file was shared by every job on the host and named `https://cache.nixos.org` as the only cache, so later jobs of any project compiled what `cache.slopkit.dev` already had. The settings and the job token now live in a file of the job (`NIX_USER_CONF_FILES`), the caches are the host's unless `NIX_CI_SUBSTITUTERS` is set, and a file left by an earlier Push job is deleted.
- A pipeline that outlives its merge request no longer deploys a preview when the source branch was kept: `deploy_review` skips and `wait_review` removes the preview once the target branch contains the commit. Before, only a deleted source branch counted.
- `stop_review` retries a failed script, up to twice. A GitLab 503 during its `git fetch` failed the job for good and left the preview running.
- Stopping a static preview also deletes its `cors` Middleware, which used to stay in the `garage` namespace.
- Fixed preview pods stuck in `ImagePullBackOff` when `REGISTRY_PULL_USER` is not available to the pipeline. The deploy job wrote the pull secret from its own CI job token, which GitLab revokes when that job ends, so a pod that pulled later got 401. The wait job now rewrites the secret from its own token and restarts pods stuck pulling.
- `dockerfile` apps deploy each image by digest (`registry/app/component:<commit>@sha256:...`). The tag is the commit SHA, so rebuilding the same commit, for example after a new upstream binary release, overwrote the tag in the registry while nodes that had cached it kept the old image under `imagePullPolicy: IfNotPresent`. A push that falls back to importing the image into the cluster still deploys by tag.

[Unreleased]: https://gitlab.techtailors.net/slopkit/push/-/compare/1.2.3...main
