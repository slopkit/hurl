## Learned User Preferences

- Prefer minimal example apps with fewer files; static hello-world in a single `deploy.nix` over multi-file Node/dockerfile apps when testing static deploys.
- Scripts assume devenv is active (`direnv allow` or `devenv shell`). Tools like `gitlab-ci-local`, `podman`, and `zellij` come from `devenv.nix`.
- Use zellij (not tmux) for the default e2e split layout: e2e output on top; VM logs and k9s (SSH into VM) on the bottom left/right (`--no-zellij` for single-terminal mode).
- Test VM must forward HTTP, HTTPS, and Kubernetes ports; use alternate host ports when defaults conflict rather than dropping forwards.
- e2e and deploy scripts should default to SSH key auth via `test/state/ssh/id_ed25519`, not passwords.
- VM should stay running after e2e by default (`KEEP_VM=1`); use `--stop-vm` or `--cleanup-only` to tear down.
- Before pushing CI fixes or re-running pipelines, cancel all running remote GitLab CI pipelines/jobs on the project first (avoids overlapping builds on the shared `omega-nix` shell runner).
- Keep `.idea/` tracked in git; project-level `.idea/.gitignore` handles IDE-local files.

## Learned Workspace Facts

- SlopKit Push: Nix + Kubenix + k3s scaffold in `flake.nix` — `server-vm/` flake (k3s host image), `modules/` + `deploy.nix` app contract, GitLab CI (`build-server-vm-image`, tag `create-release` publishes catalog); GitLab project `slopkit/push`; flake pinned to `nixos-26.05`.
- Apps declare `deploy.nix` with `app = { ... }`; types `dockerfile` (podman build + k3s import) and `static` (ConfigMap + pinned nginx, no image build); `app.name` must match the flake package name.
- `app.env` is an attrset stored entirely in a Kubernetes Secret. `deploy.nix` may be a plain attrset or `{ variables, ... }:`; use `variables.NAME` for GitLab CI/CD values (Push discovers names from references).
- App repos deploy via the CI/CD catalog component `$CI_SERVER_FQDN/slopkit/push/deploy@<version>` (e.g. `@1.0.5`), extending `.push:deploy`. Component clones `slopkit/push` at `component.version` into `.push`; `ci/deploy.sh` loads that flake for manifests. Inbound job-token allowlist on slopkit/push.
- Local server VM (e2e): `server-vm#server-vm-local` QEMU runner, port forwards SSH 2222, HTTP 18080, HTTPS 18443, K8s 16443 (`server-vm/server-vm-local.nix`); build with `nix build --impure ./server-vm#server-vm-local` and `PUSH_SSH_PUBLIC_KEY`.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `server-vm/configuration.nix` and test/deploy scripts).
- E2e default deploys both `apps/example` (dockerfile) and `apps/example-static` (static) via `gitlab-ci-local` shell executor; set `DEPLOY_NIX` to run one app only.
- Local test URLs use `127.0.0.1.nip.io` (`http://<app>.127.0.0.1.nip.io:18080/` from host); bare `127.0.0.1:18080` won't match ingress Host. VM console banner writes links to `/run/issue` (not `/etc/motd`).
- k3s core manifests via `services.k3s.manifests` (not `environment.etc`); deploy Traefik as `traefik-helm.yaml` to avoid clashing with k3s bundled addon path. Ingress TLS uses ClusterIssuer `default` on omega k3s and server-vm (not `letsencrypt-prod`); Traefik router entrypoint is always `web` (Cloudflare hits port 80).
- Test runtime state lives under gitignored `test/state/` (VM build, SSH keys, logs, gitlab-ci-local artifacts).
- devenv packages kubectl, kubenix, gitlab-ci-local, podman, openssh, curl, jq, zellij, regctl, nix; gitlab-ci-local runs deploy jobs with `--shell-executor-no-image` (host nix/podman, same as CI). Set `CONTAINER_PLATFORM=linux/amd64` (default in deploy scripts) to avoid nginx/docker exec format errors on the x86_64 VM.
- GitLab CI uses the omega shell runner (`omega-nix-shell`, tag `nix`) for all jobs — Nix builds and deploy. Configured in `nix-configs` (`hosts/omega/modules/gitlab-runner.nix`); jobs set `tags: [nix]` and `resource_group: omega-nix`. Deploy runs `ci/deploy.sh` directly on the host (no `PUSH_IMAGE` container). Host k3s on omega is detected via `/etc/rancher/k3s/k3s.yaml`; shell runner uses a readable copy at `$HOME/.kube/config` (see `nix-configs` `gitlab-runner-kubeconfig`); otherwise SSH/kubeconfig CI variables.
- `.#push-image` remains in the flake for manual/local container use (`devenv` `build-push-image` script) but is not built in GitLab CI or e2e anymore. Server VM image (cloud): `server-vm#server-vm-image` → GitLab generic package `server-vm` (`server-vm.qcow2`); bootable k3s host from `server-vm/configuration.nix` + cloud-init; independent SlopKit Push server-vm flake.
