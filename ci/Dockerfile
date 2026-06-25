# CI image for the deploy job (container executor on GitLab, gitlab-ci-local in e2e).
ARG NIX_IMAGE=nixos/nix:2.24.9
FROM ${NIX_IMAGE}

RUN nix-env -iA \
  nixpkgs.openssh \
  nixpkgs.podman \
  nixpkgs.git \
  nixpkgs.cacert \
  nixpkgs.bash \
  nixpkgs.coreutils

RUN mkdir -p /etc/containers && printf '%s\n' \
  'unqualified-search-registries = ["docker.io"]' \
  > /etc/containers/registries.conf && \
  printf '%s\n' \
  '{' \
  '    "default": [{"type": "insecureAcceptAnything"}]' \
  '}' \
  > /etc/containers/policy.json

ENV SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt
ENV CONTAINER_RUNTIME=podman
ENV CONTAINERS_REGISTRIES_CONF=/etc/containers/registries.conf
ENV NIX_CONFIG="experimental-features = nix-command flakes"
