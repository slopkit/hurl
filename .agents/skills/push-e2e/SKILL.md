---
name: push-e2e
description: Use when running, changing or debugging Push's local end-to-end test (`./test/e2e.sh`), the local k3s server VM, or reaching an example app deployed on it.
---

# Push local end-to-end test

`./test/e2e.sh` builds the NixOS k3s VM when it is outdated, boots it, runs the component's deploy and wait jobs through `gitlab-ci-local`, and checks each example app over HTTP. `./test/e2e.sh --help` lists the options and environment variables.

## Run it

1. Enter devenv (`direnv allow` or `devenv shell`): `gitlab-ci-local`, `podman`, `zellij`, `kubectl` and `nix` come from `devenv.nix`, and the scripts assume them.
2. Run `./test/e2e.sh`. From a plain terminal it opens a zellij layout: e2e output on top, VM logs and k9s (inside the VM) below. Inside tmux or zellij, or with `--no-zellij`, it logs inline.
3. Set `DEPLOY_NIX=apps/<app>/deploy.nix` to deploy one example instead of all four in `test/lib/common.sh`.
4. The VM keeps running afterwards (`KEEP_VM=1`) so the next run is fast. Stop it with `--stop-vm` or `./test/e2e.sh --cleanup-only`.

Done when every app passes the HTTP check, or you have the failing job's log under `test/state/`.

`./test/e2e-new-apps.sh` then checks new apps (`POST /v1/apps`) in the same VM, and
`./test/e2e-preview-data.sh` copies of live data.

## The VM

- Ports forwarded from the host (`server-vm/server-vm-local.nix`): SSH 2222, HTTP 18080, HTTPS 18443, Kubernetes 16443, the provisioner 18787 and its port for new apps 18788. When a host port is taken, move the host side to a free port and keep every forward: the deploy and verify steps need them all.
- SSH uses the key `test/state/ssh/id_ed25519`; keep scripts on key auth.
- `kubectl` inside the VM needs `KUBECONFIG=/etc/rancher/k3s/k3s.yaml`.
- The console banner lists deployed app links in `/run/issue`.
- `test/state/` (gitignored) holds the VM image, SSH keys, logs and gitlab-ci-local files.

## Reaching an app

Use `http://<app>.127.0.0.1.nip.io:18080/`. The ingress matches on Host, so bare `127.0.0.1:18080` returns 404.

## Gotchas

- `exec format error` from a container: build for `CONTAINER_PLATFORM=linux/amd64` (the scripts' default); the VM is x86_64.
- gitlab-ci-local runs jobs with `--shell-executor-no-image`: they use the host's nix and podman, as on the real shell runner, not a container image.
