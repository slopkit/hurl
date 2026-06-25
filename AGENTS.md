## Learned User Preferences

- Prefer minimal example apps with fewer files; static hello-world in a single `deploy.nix` over multi-file Node/dockerfile apps when testing static deploys.
- Run e2e tests via `nix develop -c ./test/e2e.sh` because tools like `gitlab-ci-local`, `podman`, and `zellij` are provided by the dev shell, not the host PATH.
- Use zellij (not tmux) for the default e2e split layout: e2e output on top; VM logs and k9s (SSH into VM) on the bottom left/right (`--no-zellij` for single-terminal mode).
- Test VM must forward HTTP, HTTPS, and Kubernetes ports; use alternate host ports when defaults conflict rather than dropping forwards.
- e2e and deploy scripts should default to SSH key auth via `test/state/ssh/id_ed25519`, not passwords.
- VM should stay running after e2e by default (`KEEP_VM=1`); use `--stop-vm` or `--cleanup-only` to tear down.

## Learned Workspace Facts

- Nix + Kubenix + k3s deployment scaffold branded "Web Agency" in `flake.nix`, organized as: (1) `cluster/` VM/k3s bootstrap, (2) `modules/` + `deploy.nix` app contract, (3) `ci/deploy.sh` + `.gitlab-ci.yml` for GitLab CI deploy.
- Apps declare `deploy.nix` with `app = { ... }`; supported types are `dockerfile` and `static`; `app.name` must match the flake package name.
- Test QEMU VM port forwards: SSH 2222, HTTP 18080, HTTPS 18443, Kubernetes 16443 (`cluster/vm-test.nix`).
- VM SSH is key-only; test key at `test/state/ssh/id_ed25519`; VM build output at `test/state/vm-result`; VM build must use `nix build --impure` so `DEPLOYER_SSH_PUBLIC_KEY` is embedded.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `cluster/configuration.nix` and test/deploy scripts).
- E2e default deploys both `apps/example` (dockerfile) and `apps/example-static` (static) via `gitlab-ci-local` + podman; set `DEPLOY_NIX` to run one app only.
- Test runtime state lives under gitignored `test/state/` (VM build, SSH keys, logs, gitlab-ci-local artifacts).
- devShell packages: kubectl, kubenix, gitlab-runner, gitlab-ci-local, podman, openssh, curl, jq, zellij.
- gitlab-ci-local bind-mounts `test/state/ssh` into the CI container (gitignored, not copied into gcl volume); dockerfile deploys need nested podman (`--privileged`, storage volume).
- Set `CONTAINER_PLATFORM=linux/amd64` (default in deploy scripts) to avoid nginx/docker exec format errors on the x86_64 VM.
