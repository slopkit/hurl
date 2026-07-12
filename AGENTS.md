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
- Apps declare `deploy.nix` with `app = { ... }`; types `dockerfile` (podman build + k3s import) and `static` (ConfigMap + pinned nginx, no image build); `app.name` must match the flake package name. Optional `app.extraDomains` adds TLS hosts and ingress rules alongside `app.domain` (e.g. `clown.slopkit.dev` alias for UI at `ui.slopkit.dev`).
- `app.env` is an attrset stored entirely in a Kubernetes Secret. `deploy.nix` may be a plain attrset or `{ variables, ... }:`; use `variables.NAME` for GitLab CI/CD values (Push discovers names from references).
- App repos deploy via the CI/CD catalog component `$CI_SERVER_FQDN/slopkit/push/deploy@<version>` (e.g. `@1.0.0`), extending `.push:deploy`. Component clones `slopkit/push` at `component.version` into `.push`; `ci/deploy.sh` loads that flake for manifests. Inbound job-token allowlist on slopkit/push. Legacy project include removed. Example consumer: `slopkit/roast` (local clone `/home/wito/Projects/viber-review`).
- Local server VM (e2e): `server-vm#server-vm-local` QEMU runner, port forwards SSH 2222, HTTP 18080, HTTPS 18443, K8s 16443 (`server-vm/server-vm-local.nix`); build with `nix build --impure ./server-vm#server-vm-local` and `PUSH_SSH_PUBLIC_KEY`.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `server-vm/configuration.nix` and test/deploy scripts).
- E2e default deploys both `apps/example` (dockerfile) and `apps/example-static` (static) via `gitlab-ci-local` shell executor; set `DEPLOY_NIX` to run one app only.
- Local test URLs use `127.0.0.1.nip.io` (`http://<app>.127.0.0.1.nip.io:18080/` from host); bare `127.0.0.1:18080` won't match ingress Host. VM console banner writes links to `/run/issue` (not `/etc/motd`).
- k3s core manifests via `services.k3s.manifests` (not `environment.etc`); deploy Traefik as `traefik-helm.yaml` to avoid clashing with k3s bundled addon path. Ingress TLS uses ClusterIssuer `default` on omega k3s and server-vm (not `letsencrypt-prod`). Local nip.io dev pins Traefik entrypoint `web`; production TLS ingresses must not pin `websecure`-only or Traefik won't register routes until cert-manager issues the cert.
- Test runtime state lives under gitignored `test/state/` (VM build, SSH keys, logs, gitlab-ci-local artifacts).
- devenv packages kubectl, kubenix, gitlab-ci-local, podman, openssh, curl, jq, zellij, regctl, nix; gitlab-ci-local runs deploy jobs with `--shell-executor-no-image` (host nix/podman, same as CI). Set `CONTAINER_PLATFORM=linux/amd64` (default in deploy scripts) to avoid nginx/docker exec format errors on the x86_64 VM.
- GitLab CI uses the omega shell runner (`omega-nix-shell`, tag `nix`) for all jobs — Nix builds and deploy. Configured in `nix-configs` (`hosts/omega/modules/gitlab-runner.nix`); jobs set `tags: [nix]`. `build-server-vm-image`, `deploy:example`, and `deploy:example-static` run in parallel in the `deploy` stage (`resource_group` removed). VM image job runs on default branch or manual web pipeline only (main→`latest`, branches→`CI_COMMIT_SHORT_SHA`). Deploy runs `ci/deploy.sh` on the host (no `PUSH_IMAGE` container; `.#push-image` is manual/devenv only). Host k3s on omega is detected via `/etc/rancher/k3s/k3s.yaml`; shell runner uses a readable copy at `$HOME/.kube/config` (see `nix-configs` `gitlab-runner-kubeconfig`); otherwise SSH/kubeconfig CI variables. Server VM image: `server-vm#server-vm-image` → GitLab generic package `server-vm` (`server-vm.qcow2`).
- Public product names (sites only, not repo/k8s names): **Clown** (`clown.slopkit.dev`, legacy `ui.slopkit.dev`, repo `slopkit/ui`), **Roast** (`roast.slopkit.dev`), **Hurl** (`hurl.slopkit.dev`, repo `slopkit/hurl`). Hub at `slopkit.dev` (`slopkit/site`).
