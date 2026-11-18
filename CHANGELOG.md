# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- `static-nginx` apps now run `docker.io/library/nginx:latest` with `imagePullPolicy: Always`, so a redeploy or pod restart picks up upstream nginx HTTP/2 fixes instead of the image cached on the node.

### Changed

- `static-nginx` apps moved from the `nginx:alpine` base image to `docker.io/library/nginx:latest`; the deploy job removes the old image from the node and pulls the new one for the target platform before applying manifests.

[Unreleased]: https://gitlab.techtailors.net/slopkit/push/-/compare/1.2.3...main
