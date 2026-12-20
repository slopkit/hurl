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
# A production deploy job off the default branch exits before touching the cluster

**Outcome:** a deploy job that is not a preview exits non-zero unless `CI_COMMIT_BRANCH` equals `CI_DEFAULT_BRANCH`, so widening the YAML `rules:` in a consumer project cannot deploy to production from a feature branch.

## Problem and evidence

`templates/deploy/template.yml` is the only thing keeping production deploys on the default branch. `.push:production-rules` limits the concrete `deploy` and `wait` jobs to `$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH` and manual web pipelines, but the file's own comment says a consumer can declare a job of the same name and GitLab merges it over the component job. A consumer can therefore widen the rules (or extend `.push:deploy` directly), and `ci/deploy.sh` will run on a feature branch with the deploy credentials and apply manifests. `ci/deploy.sh` itself checks nothing about the branch.

The branch decision currently lives in configuration the consumer controls. A merge request pipeline with the right YAML can reach production.

## In scope

- A non-preview run of `ci/deploy.sh` refuses to continue unless it is on the default branch.
- The refusal happens before any image build, registry push, manifest generation, or cluster call.
- The message says which branch was seen and which branch is required.
- Preview runs (`PUSH_PREVIEW` set) stay allowed on merge request branches.
- Default-branch deploys, manual web pipelines on the default branch, and the local e2e path still deploy.
- Docs tell consumers that YAML `rules:` are a convenience, not the security boundary.

## Out of scope

- Changing `.push:production-rules` or any job template rule.
- Cluster credentials and RBAC, which the scoped-credentials task covers.
- Limiting previews or stopping preview jobs.

## Risks and unknowns

`CI_COMMIT_BRANCH` is empty on tag pipelines and on some pipeline sources. Treating an empty branch as non-default is the safe reading, but `test/e2e.sh`, `test/run-ci-job.sh` and direct local runs call the deploy script with no GitLab CI variables and would start failing. Check those entry points; the fix needs a documented local opt-in, not a silent bypass when `GITLAB_CI=false`, because GitLab CI variables are also what an attacker would unset in a customised job. Fallback: an explicit `PUSH_ALLOW_NON_DEFAULT_BRANCH=1` style override that the docs and test harness set.

## Dependencies

None.

## Approach

Put the guard inside the deploy entry point, before credential setup and before the build step, not in job YAML. Consumers can override or omit YAML rules; they cannot skip a line in the script the job runs. Rejected: a `before_script` on the job templates, since an overriding job can drop it.

## Acceptance criteria

- Given `PUSH_PREVIEW` unset, `CI_COMMIT_BRANCH=feature-x`, and `CI_DEFAULT_BRANCH=main`, when the deploy script runs, then it exits non-zero and prints both branch names and no image build or cluster write occurs.
- Given `PUSH_PREVIEW=1` on `feature-x`, when the deploy script runs, then it proceeds as a preview.
- Given `CI_COMMIT_BRANCH=main` and `PUSH_PREVIEW` unset, when the deploy script runs, then deployment proceeds as it does today.
- Given an empty `CI_COMMIT_BRANCH`, when a non-preview deploy runs, then it is refused.
- Local runs and e2e use the documented opt-in and still deploy.

## Proof

- Unit test covering refusal (and that the refusal happens before any build or kubectl call), wired into `test/run-unit.sh`, with the existing unit tests passing.
- E2e example deploy and preview still succeed against the local VM.
- The README section on deploy rules says the script enforces the branch.
