# End-to-end Scenarios

This directory is a [SlopKit Hunt](https://gitlab.techtailors.net/slopkit/hunt) suite: Gherkin Scenarios that check what a person or a client of this project sees, run against a real environment.

| Piece | Where |
|---|---|
| Features and Scenarios | `features/*.feature` |
| Step definitions (`@slopkit/hunt`) | `steps/**/*.ts` |
| Hunt configuration | `hunt.toml` |

The suite starts empty. The agency tester adds the Scenario for each change a person or client can observe, on that change's merge request; people add them the same way.

## The environment under test

Push is a library and CI component, so there is no URL. Steps evaluate the `deploy.nix` files in this checkout with `nix eval`, through the flake's `listDeployApp` (deploy validation) and `mkAppEval` (manifest generation). The Step resolves the flake's `nixpkgs` input and points `NIX_PATH` at it, so the checkout does not need a channel; `HUNT_BASE_URL` is unused.

Push is a deploy toolchain, not a web app: there is no `HUNT_BASE_URL`. The Scenarios run `ci/deploy.sh` from this checkout against the fixture `test/fixtures/static-deploy.nix`, with stub `nix`, `podman`, `kubectl` and `ssh` on `PATH` that only record their calls. No cluster, registry or network is touched.

When Steps need anything else (a token, a seeded account, an agent the environment must have), name the variable here and say where it comes from, for example a job artifact of the preview deploy. Never commit a secret.

## Run it

```console
$ npm ci                      # or: mkdir -p node_modules/@slopkit && ln -s "$HUNT_SDK" node_modules/@slopkit/hunt
$ HUNT_BASE_URL=https://… hunt run
```

`hunt explore "Given …"` tries a Step before you write a Scenario. `hunt run` writes screenshots and other run artifacts under `.hunt/runs/`, which is not committed; `__snapshots__/*.snap` files are, once you have read them.
