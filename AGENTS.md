## Learned User Preferences

- Prefer minimal example apps with fewer files; static hello-world in a single `deploy.nix` over multi-file Node/dockerfile apps when testing static deploys.
- Scripts assume devenv is active (`direnv allow` or `devenv shell`). Tools like `gitlab-ci-local`, `podman`, and `zellij` come from `devenv.nix`.
- Use zellij (not tmux) for the default e2e split layout: e2e output on top; VM logs and k9s (SSH into VM) on the bottom left/right (`--no-zellij` for single-terminal mode).
- Test VM must forward HTTP, HTTPS, and Kubernetes ports; use alternate host ports when defaults conflict rather than dropping forwards.
- e2e and deploy scripts should default to SSH key auth via `test/state/ssh/id_ed25519`, not passwords.
- VM should stay running after e2e by default (`KEEP_VM=1`); use `--stop-vm` or `--cleanup-only` to tear down.

## Learned Workspace Facts

- Nix + Kubenix + k3s deployment scaffold branded "Web Agency" in `flake.nix`, organized as: (1) `cluster/` VM/k3s bootstrap, (2) `modules/` + `deploy.nix` app contract, (3) GitLab CI (`build-ci-image` → `deployer-ci` image, `ci/deploy.sh` deploy); flake pinned to `nixos-26.05`.
- Apps declare `deploy.nix` with `app = { ... }`; types `dockerfile` (podman build + k3s import) and `static` (ConfigMap + pinned nginx, no image build); `app.name` must match the flake package name.
- Test QEMU VM: port forwards SSH 2222, HTTP 18080, HTTPS 18443, K8s 16443 (`cluster/vm-test.nix`); key-only SSH via `test/state/ssh/id_ed25519`; build at `test/state/vm-result` with `nix build --impure` for `DEPLOYER_SSH_PUBLIC_KEY`.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `cluster/configuration.nix` and test/deploy scripts).
- E2e default deploys both `apps/example` (dockerfile) and `apps/example-static` (static) via `gitlab-ci-local` + podman; set `DEPLOY_NIX` to run one app only.
- Local test URLs use `127.0.0.1.nip.io` (`http://<app>.127.0.0.1.nip.io:18080/` from host); bare `127.0.0.1:18080` won't match ingress Host. VM console banner writes links to `/run/issue` (not `/etc/motd`).
- k3s core manifests via `services.k3s.manifests` (not `environment.etc`); deploy Traefik as `traefik-helm.yaml` to avoid clashing with k3s bundled addon path.
- Test runtime state lives under gitignored `test/state/` (VM build, SSH keys, logs, gitlab-ci-local artifacts).
- devenv packages kubectl, kubenix, gitlab-runner, gitlab-ci-local, podman, openssh, curl, jq, zellij, regctl, nix; gitlab-ci-local copies tracked files only, bind-mounts `test/state/ssh`, dockerfile deploys need nested podman (`--privileged`, storage volume).
- Set `CONTAINER_PLATFORM=linux/amd64` (default in deploy scripts) to avoid nginx/docker exec format errors on the x86_64 VM.
- GitLab CI images: `determinate-nix-image:latest` builder runs `nix build .#deployer-ci-image` (lightweight `buildEnv` + `buildLayeredImage` with nix/podman/kubectl/git/openssh; real `/etc/passwd`/`group` for containerd 2.2+); deploy jobs run `deployer-ci`.
- CI Nix cache: PVC chroot store at `/mnt/nix-ci-store` (`ci/nix-ci-cache.sh`); substituters cache.nixos.org + install.determinate.systems. Warm-cache builds ~5min.
