#!/usr/bin/env bash
# Exit 0 when the server VM image for this pipeline's tag is already in the
# project's generic package registry, 1 when it must be built.
#
# The tag is `latest` on the default branch and the short SHA elsewhere.
# FORCE_VM_BUILD=1, or a run outside GitLab CI, always answers "build".
set -euo pipefail

if [ -n "${FORCE_VM_BUILD:-}" ] || [ -z "${CI_API_V4_URL:-}" ] || [ -z "${CI_PROJECT_ID:-}" ] || [ -z "${CI_JOB_TOKEN:-}" ]; then
  exit 1
fi

tag="latest"
if [ "${CI_COMMIT_BRANCH:-}" != "${CI_DEFAULT_BRANCH:-main}" ]; then
  tag="${CI_COMMIT_SHORT_SHA:-latest}"
fi

api="${CI_API_V4_URL}/projects/${CI_PROJECT_ID}/packages"
if curl --silent --fail --head --header "JOB-TOKEN: ${CI_JOB_TOKEN}" \
  "${api}/generic/server-vm/${tag}/server-vm.qcow2" >/dev/null 2>&1; then
  echo "Server VM image ${tag} already exists, skipping build (set FORCE_VM_BUILD=1 to force)"
  exit 0
fi
if curl --silent --fail --header "JOB-TOKEN: ${CI_JOB_TOKEN}" \
  "${api}?package_name=server-vm&package_version=${tag}" 2>/dev/null | grep -q "\"version\":\"${tag}\""; then
  echo "Server VM package ${tag} already exists, skipping build"
  exit 0
fi
exit 1
