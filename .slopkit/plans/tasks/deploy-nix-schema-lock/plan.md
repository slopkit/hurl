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

**Outcome:** a deploy.nix contributes only `app` options. Any other top-level module key, including `imports`, `kubernetes` and `modules`, fails evaluation before images build or manifests apply, and `app.name` must be an RFC 1123 DNS label that is not a system namespace.

**Epic:** [Stop giving every Push deploy job cluster-admin](../../epics/deploy-privilege-split/plan.md)

## Problem and evidence

`lib/normalize-deploy.nix` (`callDeploy`) imports deploy.nix and hands the returned value to the kubenix module list in `flake.nix` (`mkAppEval`), next to kubenix's schema and `./modules`. Nothing separates what the app contributes from what Push contributes. A deploy.nix can set top-level `kubernetes.resources` or `imports = [ ./other.nix ]` and emit any object kubenix can render, from a ClusterRoleBinding to a Secret in another namespace. `app.name` is copied into the namespace and resource names without a check, so an app can target `kube-system` or a value Kubernetes rejects.

The RBAC task limits what the deploy credential may write. This task limits what a branch's Nix can ask Push to write at all.

## In scope

- Accepted deploy.nix shapes are a plain attrset with `app`, or a function taking `variables` that returns such an attrset.
- A result that is not an attrset, or an attrset with any top-level key other than `app` such as `imports`, `kubernetes`, `modules`, `options` or `config`, fails evaluation. The error names the key, the deploy.nix path, and the value where it helps.
- `app.name` must be an RFC 1123 DNS label of at most 63 characters and must not be `kube-system`, `kube-public`, `kube-node-lease`, `garage` or `default`. A missing, empty, non-string or merge-wrapped `app.name` is rejected the same way.
- The check runs where deploy.nix becomes a module contribution, so manifest generation, deploy validation, CI deploy and the flake packages all hit it. Validation fails before any container image build, static build or manifest apply.
- Valid deploy.nix files produce the same manifests as today.

## Out of scope

- Restricting values inside `app.*` apart from `app.name`, beyond what already fails manifest generation.
- Kubernetes admission policy. This is the Nix-side boundary.
- Arbitrary Nix evaluation itself, such as reading repo files or environment lookups through `variables`. The credential task limits what applied objects can do.
- Changing variable reference discovery in `listVariableRefs` or the preview name derivation.

## Risks and unknowns

- Module merge wrappers can hide a name from a naive check. `app.name = lib.mkForce "kube-system"` or `app = lib.mkForce { ... }` is an attrset at inspection time, not a string. The check must reject non-string names and non-attrset `app` values with an error naming the deploy.nix, otherwise the wrapper bypasses the rule or fails with an unrelated module error. Check: rejection cases for a merge-wrapped name and a merge-wrapped `app`.
- Push adds its own modules beside the deploy contribution, including `./modules` and the image and preview overrides in `mkDeployNixWithImage` and `mkDeployNixWithRootDomain`. Validating the deploy contribution before merging leaves those untouched. Check: evaluate every example and existing test fixture and diff manifests before and after, including the preview fixture.
- Top-level keys are not the only thing a module can carry. `options` and `config` are also module keys and must be rejected with the rest. Check: rejection cases for both.
- A deploy.nix can still place arbitrary strings in `app.env`, `app.domain` and component data. That is existing app configuration, handled by manifest generation and cluster admission. Record the boundary so review does not expect Nix to sanitize every field.

## Dependencies

None. Independent of the branch guard and the namespaced credential task. Consumers use `@main`, so the check reaches them when this merges.

## Approach

Validate the deploy contribution in `lib/normalize-deploy.nix` at `callDeploy`, the point every caller evaluates deploy.nix. `mkAppEval` and `listDeployApp` both flow through it, and `listDeployApp` is what deploy validation calls before building. Rejected: filtering rendered manifests in `ci/apply-manifests.sh` after Nix evaluation, which still lets a branch build arbitrary objects and turns every kubenix kind into a new allowlist entry. Rejected: validating only in `mkAppEval`, because deploy validation would pass a deploy.nix that fails later, after builds.

The check accepts the two documented shapes, inspects the returned attrset's keys, and validates `app.name` directly. Errors name the offending key or value and the deploy.nix so the cause shows in job logs.

## Acceptance criteria

- Given a deploy.nix with top-level `kubernetes.resources` or `imports = [ ... ]`, when Push evaluates it for manifest generation or deploy validation, then evaluation fails naming the key and the deploy.nix, and no build or apply starts.
- Given a deploy.nix with a top-level key such as `modules`, `options` or `config`, then evaluation fails naming the key.
- Given a deploy.nix returning a non-attrset, or an attrset without `app`, then evaluation fails naming the deploy.nix.
- Given `app.name` set to an empty string, an uppercase or underscore value, a value starting or ending with `-`, a label over 63 characters, or a merge-wrapped non-string, then evaluation fails naming the value.
- Given `app.name` of `kube-system`, `kube-public`, `kube-node-lease`, `garage` or `default`, then evaluation fails naming the value.
- Given a plain attrset deploy.nix and a `{ variables, ... }:` deploy.nix with only `app`, evaluation succeeds and produces the same manifests as before, including preview overrides.
- `listVariableRefs` still returns the referenced names for valid deploy.nix files.

## Proof

- New unit tests with fixture deploy.nix files for each rejection and both valid shapes, wired into the existing cluster-free unit suite. Assert a non-zero evaluation whose error contains the offending key, value or deploy.nix path, and assert the valid fixtures still evaluate.
- The existing manifest and variable-ref suites pass unchanged.
- Manifest JSON for every example app and existing fixture is identical before and after, including one preview evaluation from the existing suite.
- An ordering check against the deploy validation entry point with a rejected fixture shows it exits before the build step, with no image or static output produced.
