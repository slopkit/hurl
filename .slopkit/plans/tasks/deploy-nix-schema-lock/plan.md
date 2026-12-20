---
title: Constrain deploy.nix to the app option schema
status: "status::draft"
kind: task
parent: deploy-privilege-split
spec: deploy-privilege-split
source_mr_iid: 1
split_from_mr_iid: 1
---
# deploy.nix cannot emit arbitrary cluster objects

**Outcome:** a deploy.nix is evaluated only through the `app` option tree. Top-level `imports`, `kubernetes` or other module keys make evaluation fail before manifests are generated, and an `app.name` that is not a DNS label or names a system namespace is rejected.

## Problem and evidence

`lib/normalize-deploy.nix` (`callDeploy`) imports `deploy.nix` and returns it as a module value, and `flake.nix` (`mkAppEval`) puts that value in the module list next to kubenix and `./modules`. A deploy.nix is therefore a full NixOS module contribution: `kubernetes.resources` set at top level, or `imports = [ ./anything.nix ]`, adds objects to `kubernetes.result` that Push then applies. A merge request branch with an edited deploy.nix can emit a ClusterRoleBinding, a Secret in another namespace, or anything else the kubenix schema allows. `app.name` becomes the namespace name unchecked, so a deploy.nix can also target an existing system namespace.

The RBAC task limits what the deploy credential can write. This task closes the other half: what a branch's Nix can ask Push to write in the first place.

## In scope

- Evaluation accepts the documented deploy.nix shapes only: a plain attrset with `app`, or a function taking `variables` that returns an attrset with `app`.
- Any top-level attribute other than `app` (including `imports`, `kubernetes`, `modules`) fails evaluation with an error naming the attribute and the deploy.nix.
- `app.name` must be a valid RFC 1123 DNS label and must not be `kube-system`, `kube-public`, `kube-node-lease`, `garage` or `default`.
- The check runs wherever Push evaluates deploy.nix (validation before build, flake packages, CI deploy), and existing example apps evaluate to the same manifests.

## Out of scope

- Restricting the values inside `app.*` beyond what breaks manifest generation.
- Kubernetes admission policies; this is the Nix-side boundary.
- Variable reference discovery in `listVariableRefs`, except that it must keep working for valid deploy.nix files.

## Risks and unknowns

Push itself adds modules to the kubenix evaluation alongside the deploy contribution (`mkDeployNixWithImage`, `mkDeployNixWithRootDomain`, the preview module). The filter must remove only what the deploy.nix contributes, not Push's own modules. Check: evaluate every example app (dockerfile, static, static-nginx, components, postgres/objectStorage) and diff the manifests before and after. Also check whether any example or fixture deploy.nix currently uses `imports`; if one does, decide whether that is a documented shape or should break. Fallback: if a valid app needs composition, expose an explicit Push option instead of allowing arbitrary imports.

## Dependencies

None. Independent of the branch guard and the credential task.

## Approach

Enforce the shape in `lib/normalize-deploy.nix` where deploy.nix becomes a module contribution, so every caller goes through one check. Validate the returned attrset's attribute names and `app.name` there. Rejected: validating only the rendered YAML in `ci/apply-manifests.sh`, which leaves the Nix evaluation free to build arbitrary objects and only catches what its allowlist predicts.

## Acceptance criteria

- Given a deploy.nix that sets `kubernetes.resources` at top level, when Push evaluates it, then evaluation fails with an error naming `kubernetes`, and validation stops before any build or apply.
- Given a deploy.nix with `imports = [ ./other.nix ]`, then evaluation fails naming `imports`.
- Given a deploy.nix whose `app.name` is not a DNS label or names a system namespace (`kube-system`, `garage`, `default`), then evaluation fails naming the value.
- Given a plain attrset deploy.nix and a `{ variables, ... }:` deploy.nix with only `app`, evaluation succeeds and produces the same manifests as before.
- All existing example apps produce identical manifests.

## Proof

- Unit tests with fixture deploy.nix files for each rejection and for the valid shapes, wired into `test/run-unit.sh` alongside `test/eval-manifests.sh`, and the existing unit tests pass.
- Manifest output of the example apps is byte-identical before and after.
