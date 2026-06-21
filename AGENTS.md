## Learned User Preferences

- Prefer minimal example apps with fewer files; static hello-world in a single `deploy.nix` over multi-file Node/dockerfile apps for tests.
- Run e2e tests via `nix develop -c ./test/e2e.sh` because tools like `gitlab-runner` are provided by the dev shell, not the host PATH.
- Use zellij (not tmux) for the default e2e split layout: test output on top, VM logs on bottom (`--no-zellij` for single-terminal mode).
- Test VM must forward HTTP, HTTPS, and Kubernetes ports; use alternate host ports when defaults conflict rather than dropping forwards.
- e2e and deploy scripts should default to SSH key auth via `test/state/ssh/id_ed25519`, not passwords.

## Learned Workspace Facts

- Nix + Kubenix + k3s deployment scaffold branded "Web Agency" in `flake.nix`, organized as: (1) `cluster/` VM/k3s bootstrap, (2) `modules/` + `deploy.nix` app contract, (3) `ci/deploy.sh` + `.gitlab-ci.yml` for GitLab CI deploy.
- Apps declare `deploy.nix` with `app = { ... }`; supported types are `dockerfile` and `static`; `app.name` must match the flake package name.
- Test QEMU VM port forwards: SSH 2222, HTTP 18080, HTTPS 18443, Kubernetes 16443 (`cluster/vm-test.nix`).
- VM SSH is key-only; test key at `test/state/ssh/id_ed25519`; VM build output at `test/state/vm-result`; VM build must use `nix build --impure` so `DEPLOYER_SSH_PUBLIC_KEY` is embedded.
- Remote `kubectl` on the VM requires `KUBECONFIG=/etc/rancher/k3s/k3s.yaml` (set in `cluster/configuration.nix` and test/deploy scripts).
- E2e test deploys `apps/example-static` via gitlab-runner shell executor and verifies "Hello World" over HTTP inside the pod.
- devShell packages: kubectl, kubenix, gitlab-runner, docker, openssh, curl, jq, zellij.
