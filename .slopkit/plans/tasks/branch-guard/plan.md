---
title: Refuse production deploys off the default branch
status: "status::draft"
kind: task
parent: deploy-privilege-split
spec: deploy-privilege-split
source_mr_iid: 1
split_from_mr_iid: 1
mr_iid: 22
---
# A production deploy off the default branch exits before touching the cluster

**Outcome:** a non-preview deploy run exits non-zero unless it is on the default branch, before it evaluates the app, logs in to a registry, builds an image, uploads files, generates manifests, or calls the cluster, so widening `rules:` in a consumer project no longer deploys to production from a feature branch.
**Epic:** [deploy-privilege-split](../../epics/deploy-privilege-split/plan.md), task 1.

## Problem and evidence

The branch gate lives only in [`templates/deploy/template.yml`](../../../../templates/deploy/template.yml): `.push:production-rules` limits the concrete `deploy` and `wait` jobs to `$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH` and manual web pipelines. The same file explains that a consuming project declaring a job of the same name gets it merged over the component job, so the consumer's `rules:` apply while the script, variables and tags stay. Extending `.push:deploy` directly works the same way. An MR pipeline in a consumer project can therefore run the production script on a feature branch.

[`ci/deploy.sh`](../../../../ci/deploy.sh) has no branch check of its own. It goes straight to evaluating `deploy.nix`, logging in to the registry, building or uploading, and applying manifests with the job's credentials. The decision that should keep production safe sits in configuration the MR author controls.

## In scope

- A non-preview run of the deploy script refuses to continue unless `CI_COMMIT_BRANCH` equals `CI_DEFAULT_BRANCH`.
- An empty or missing `CI_COMMIT_BRANCH` or `CI_DEFAULT_BRANCH` is refused. It is not treated as a match and not defaulted to `main`.
- The refusal goes to stderr, names the branch seen and the default branch required, and exits non-zero.
- The refusal happens before app evaluation, registry login, manifest generation, image build, static upload, or any cluster call.
- Preview runs stay allowed on feature branches, using the preview classification that deploy and stop-preview already share (`PUSH_PREVIEW=1`/`true` or a `review/*` environment).
- Default-branch deploys and manual web pipelines on the default branch deploy as before.
- A documented opt-in, `PUSH_ALLOW_NON_DEFAULT_BRANCH=1`, lets direct local runs and the e2e deploy harness run from any checkout.
- The deploy documentation says job YAML `rules:` are a convenience, not the security boundary, and names the opt-in for local runs.

## Out of scope

- Changing `.push:production-rules` or any job template rule.
- Cluster credentials, RBAC, and what a preview can write. The scoped-credentials task owns those.
- Stopping a consumer job that deliberately sets `PUSH_PREVIEW`, `CI_DEFAULT_BRANCH`, or the opt-in to get past the guard. Those values come from the same YAML that can already drop the guard; this task stops a non-preview deploy off the default branch, including a consumer that widened its rules, and leaves the hard boundary to credential scoping.
- Guarding `wait`, `stop_review`, or other jobs that do not deploy.
- Limiting or stopping preview jobs.

## Risks and unknowns

- `CI_COMMIT_BRANCH` is empty on tag pipelines and some pipeline sources. Refusing an empty value is the safe reading, but a job that previously deployed from a tag now fails; the message has to say which variable was missing so the cause is obvious.
- `gitlab-ci-local` sets `CI_COMMIT_BRANCH` from the local checkout branch, so the e2e deploy jobs start failing on a feature checkout once the guard lands. Check: run the e2e deploy harness from a non-default branch. Fallback: the harness passes the opt-in through `--variable`.
- Direct local runs of `ci/deploy.sh` and the local e2e see no `CI_DEFAULT_BRANCH` or a non-default branch. Check: the usage example in the script header. Fallback: the same documented opt-in.
- Do not key the opt-in off `GITLAB_CI=false`. A consumer job sets variables in its own YAML, so that condition is a one-line bypass.
- Some preview callers may set only `CI_ENVIRONMENT_NAME=review/*`, without `PUSH_PREVIEW`. A guard that checks `PUSH_PREVIEW` directly would refuse them. Check: the preview-detection cases in `test/preview.sh`. Reuse the existing preview helper as the single definition.

## Dependencies

None. Can start immediately. The scoped-credentials task assumes this guard exists, but neither blocks the other.

## Approach

Put the guard in the deploy script that every job executes, not in job YAML a consumer can override. Reuse the preview helper from `ci/preview.sh` so preview means one thing across deploy and stop-preview. Run the check before the script evaluates the app, logs in to a registry, or reaches a build or apply step. The CI entrypoint chooses the deploy target and kubeconfig before calling the deploy script; that is acceptable because it makes no build, upload, or cluster call, and the refusal still lands before anything visible to the cluster.

The check needs only the two branch variables, preview mode, and `PUSH_ALLOW_NON_DEFAULT_BRANCH`. Both branch variables must be non-empty and equal. A refusal prints the seen branch and the required default branch to stderr, marking a missing value as unset, and mentions the opt-in so someone running locally sees the documented way through.

Rejected: a `before_script` in the job templates, because a consumer job merged over the component can drop it. Rejected: keying the override off `GITLAB_CI=false`, because CI variables are under the consumer's control.

## Acceptance criteria

- Given `PUSH_PREVIEW` unset, `CI_COMMIT_BRANCH=feature-x`, `CI_DEFAULT_BRANCH=main`, and no opt-in, when the deploy script runs, then it exits non-zero, prints both branch names, and no app evaluation, registry login, manifest generation, build, upload, or cluster call happens.
- Given an empty or unset `CI_COMMIT_BRANCH` or `CI_DEFAULT_BRANCH`, with no preview and no opt-in, when the deploy script runs, then it is refused and the message names the missing variable.
- Given preview mode on `feature-x`, when the deploy script runs, then the guard passes and the run proceeds as a preview.
- Given `CI_COMMIT_BRANCH=main` and `CI_DEFAULT_BRANCH=main` with no preview, when the deploy script runs, then it proceeds as today.
- Given `PUSH_ALLOW_NON_DEFAULT_BRANCH=1`, when a non-preview deploy runs from `feature-x`, then the guard passes and the deploy proceeds.
- The e2e deploy jobs and a direct local deploy still reach the cluster.

## Proof

- A unit test under `test/`, wired into `test/run-unit.sh`, with the existing unit tests passing. It runs the deploy script with stub `nix`, `podman`, `kubectl` and `ssh` on `PATH` that record calls, and covers off-branch refusal, missing-variable refusal, preview pass, default-branch pass, and opt-in pass. For each refusal it asserts both branch names appear in the message and the stub logs are empty.
- An e2e deploy of the example apps against the local VM from a non-default checkout passes.
- The deploy section of the guide states that the script enforces the branch, that YAML rules are not the boundary, and how to set the local opt-in.

## Open decisions

None.
