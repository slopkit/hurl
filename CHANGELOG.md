# Changelog

All notable changes to this project are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- Fixed exposure to upstream nginx HTTP/2 vulnerabilities for `static-nginx` apps: the container now tracks the `nginx:latest` image with `imagePullPolicy: Always`, so a redeploy or pod restart picks up the patched nginx instead of the image cached on the node.

[Unreleased]: https://gitlab.techtailors.net/slopkit/push/-/commits/main
