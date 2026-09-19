---
title: Stop giving every Push deploy job cluster-admin
status: status::draft
kind: epic
---

# Stop giving every Push deploy job cluster-admin

**What to build:** A merge-request pipeline that includes `slopkit/push/deploy` cannot apply manifests to production namespaces or to `kube-system`. Production deploy is refused unless the job is on the default branch, even if a consumer overrides YAML `rules:`. Preview still works in `<app>-rev-*` namespaces with a scoped ServiceAccount.

**Blocked by:** None. Can start immediately.

**Source:** 2026-09-19 security review. Finding C4. Repo: `slopkit/push`. Consumers include `slopkit/agency` and `slopkit/roast`.

## Delivery shape

- Size: medium
- Shape: epic + tasks (at most 3)
- Rationale: branch guard and RBAC are two slices; schema lock can ride with RBAC.

## Suggested tasks

1. **Hard branch guard in `ci/deploy.sh`.** If `PUSH_PREVIEW` is not set, exit unless `CI_COMMIT_BRANCH == CI_DEFAULT_BRANCH`. Tests for the refusal. Document that consumer YAML rules are not enough.
2. **Namespaced kube credentials.** Replace the host `/etc/rancher/k3s/k3s.yaml` cluster-admin kubeconfig with a per-project or per-app ServiceAccount that can only mutate `<app>` and `<app>-rev-*`. Deny cluster-scoped writes and foreign namespaces.
3. **Constrain `deploy.nix`.** Evaluate only the `app` option subtree (or reject `imports` / extra module graphs) so an MR cannot emit arbitrary cluster objects via Nix.

## Out of scope

- Moving previews to a second cluster (note as follow-up).
- Pinning every consumer off `@main` in this epic (recommend a tagged release in the plan notes).
- Agency relay or Rig session isolation.

## Files (starting points)

- `ci/deploy.sh`, `ci/setup-deploy-ci.sh`, `ci/gitlab-deploy.yml`
- `templates/deploy/template.yml` — `.push:deploy` rules
- `lib/normalize-deploy.nix`
- `modules/backends/kubernetes/*`

## Acceptance

- [ ] A non-preview deploy job on a non-default branch exits before `kubectl apply`.
- [ ] Preview jobs cannot `kubectl apply` in a production app namespace.
- [ ] Deploy credentials cannot create resources in `kube-system`.
- [ ] Tests cover the branch guard. Document the RBAC Role in the README.
- [ ] No exploit PoCs.

## Verify

- Existing push test scripts under `test/` plus a new deploy.sh branch-guard test.
- Manual: MR pipeline on a consumer still gets a preview; default-branch deploy still works.