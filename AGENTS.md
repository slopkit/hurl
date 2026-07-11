## Learned User Preferences

- Prefer minimal example apps with fewer files; static hello-world in a single `deploy.nix` over multi-file Node/dockerfile apps when testing static deploys.
- Scripts assume devenv is active (`direnv allow` or `devenv shell`). Tools like `gitlab-ci-local`, `podman`, and `zellij` come from `devenv.nix`.
- Use zellij (not tmux) for the default e2e split layout: e2e output on top; VM logs and k9s (SSH into VM) on the bottom left/right (`--no-zellij` for single-terminal mode).
- Test VM must forward HTTP, HTTPS, and Kubernetes ports; use alternate host ports when defaults conflict rather than dropping forwards.
- e2e and deploy scripts should default to SSH key auth via `test/state/ssh/id_ed25519`, not passwords.
- VM should stay running after e2e by default (`KEEP_VM=1`); use `--stop-vm` or `--cleanup-only` to tear down.
- Before pushing CI fixes or re-running pipelines, cancel all running remote GitLab CI pipelines/jobs on the project first (avoids overlapping builds on shared `nix-ci-store` PVC).

## Learned Workspace Facts

- Nix + Kubenix + k3s scaffold in `flake.nix`: (1) `cluster/` k3s server config, (2) `modules/` + `deploy.nix` app contract, (3) GitLab CI with separate deployer + server VM images; flake pinned to `nixos-26.05`.
- Apps declare `deploy.nix` with `app = { ... }`; types `dockerfile` (podman build + k3s import) and `static` (ConfigMap + pinned nginx, no image build); `app.name` must match the flake package name.
- Local server VM (e2e): `.#server-vm-local` QEMU runner, port forwards SSH 2222, HTTP 18080, HTTPS 18443, K8s 16443 (`cluster/server-vm-local.nix`); build with `nix build --impure .#server-vm-local` and `DEPLOYER_SSH_PUBLIC_KEY`.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `cluster/configuration.nix` and test/deploy scripts).
- E2e default deploys both `apps/example` (dockerfile) and `apps/example-static` (static) via `gitlab-ci-local` + podman; set `DEPLOY_NIX` to run one app only.
- Local test URLs use `127.0.0.1.nip.io` (`http://<app>.127.0.0.1.nip.io:18080/` from host); bare `127.0.0.1:18080` won't match ingress Host. VM console banner writes links to `/run/issue` (not `/etc/motd`).
- k3s core manifests via `services.k3s.manifests` (not `environment.etc`); deploy Traefik as `traefik-helm.yaml` to avoid clashing with k3s bundled addon path.
- Test runtime state lives under gitignored `test/state/` (VM build, SSH keys, logs, gitlab-ci-local artifacts).
- devenv packages kubectl, kubenix, gitlab-runner, gitlab-ci-local, podman, openssh, curl, jq, zellij, regctl, nix; gitlab-ci-local copies tracked files only, bind-mounts `test/state/ssh`, dockerfile deploys need nested podman (`--privileged`, storage volume).
- Set `CONTAINER_PLATFORM=linux/amd64` (default in deploy scripts) to avoid nginx/docker exec format errors on the x86_64 VM.
- Deployer image (podman): `.#deployer-image` → `$CI_REGISTRY_IMAGE/deployer`; lightweight container with nix/podman/kubectl/git/openssh; deploy jobs use it to push apps to a running server via `ci/deploy.sh`.
- Server VM image (cloud): `.#server-vm-image` → GitLab generic package `server-vm` (`server-vm.qcow2`); bootable k3s host from `cluster/configuration.nix` + cloud-init; independent of deployer image.
- CI Nix cache: PVC chroot store at `/mnt/nix-ci-store` (`ci/nix-ci-cache.sh`); logical store must stay `/nix/store` for substituters; substituters cache.nixos.org + install.determinate.systems.
