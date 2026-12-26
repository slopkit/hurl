# Push: agent rules

Consumer-facing usage (deploy.nix fields, the catalog component, ingress, the production cluster) lives in the `slopkit-push` skill from `slopkit/skills`; `modules/app.nix` is the source of truth when they disagree.

## Deploy contract

- Consumers include `$CI_SERVER_FQDN/slopkit/push/deploy@main`. Write `@main` in every doc and example; list or pin no other version.
- Read `deploy.nix` fields through the flake's `listDeployApp` / `callDeploy`: `deploy.nix` may be a function of `{ variables, ... }`, so a grep sees the wrong text.
- Production ingresses keep both Traefik entrypoints: an ingress pinned to `websecure` alone gets no route until cert-manager issues its certificate. Only nip.io hosts pin `web`.
- Previews request no certificate and use Traefik's default wildcard: one certificate per preview branch hits the Let's Encrypt limit of 50 per domain per week.

## Repo conventions

- Keep example apps minimal: the fewest files that exercise the feature (a static hello-world needs one `deploy.nix` and one `index.html`).
- `server-vm/core-manifests/s3-crds-*.yaml` are copies of `slopkit/s3-operator`'s `deploy/crds/`: copy them again when the operator's CRDs change.
- Keep `.idea/` tracked; `.idea/.gitignore` excludes the IDE-local files.

## CI

- Before pushing a CI fix or re-running a pipeline, cancel the project's running pipelines: the jobs share one nix shell runner, and overlapping builds slow or break each other.
- Run `./test/run-unit.sh` for the fast checks (no VM); the local end-to-end run is the `push-e2e` skill.
