# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- `deploy.nix` evaluation now rejects any top-level attribute other than `app`, such as `imports` or `kubernetes`, and requires `app.name` to be an RFC 1123 DNS label that is not a system namespace, so a deploy branch cannot emit cluster objects outside the app schema.
- `static-nginx` apps now run `docker.io/library/nginx:latest` with `imagePullPolicy: Always`, so a redeploy or pod restart picks up upstream nginx HTTP/2 fixes instead of the image cached on the node.

### Changed

- `static-nginx` apps moved from the pinned `nginx:1.27.4-alpine` image to `docker.io/library/nginx:latest`, which the deploy job pulls for the target platform (`CONTAINER_PLATFORM`) before applying manifests.
- The `apps/example-web` frontend Dockerfile builds from `nginx:latest` instead of `nginx:1.27-alpine`.

### Fixed

- Fixed preview pods stuck in `ImagePullBackOff` when `REGISTRY_PULL_USER` is not available to the pipeline. The deploy job wrote the pull secret from its own CI job token, which GitLab revokes when that job ends, so a pod that pulled later got 401. The wait job now rewrites the secret from its own token and restarts pods stuck pulling.
- `dockerfile` apps deploy each image by digest (`registry/app/component:<commit>@sha256:...`). The tag is the commit SHA, so rebuilding the same commit, for example after a new upstream binary release, overwrote the tag in the registry while nodes that had cached it kept the old image under `imagePullPolicy: IfNotPresent`. A push that falls back to importing the image into the cluster still deploys by tag.

[Unreleased]: https://gitlab.techtailors.net/slopkit/push/-/compare/1.2.3...main
