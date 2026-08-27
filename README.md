# SlopKit Push

Nix + Kubenix + k3s deployment scaffold for small web apps. Apps declare a `deploy.nix` contract; CI builds container images or uploads static files to S3 and applies Kubernetes manifests to a k3s cluster.

## Components

This project publishes reusable GitLab CI/CD components from the [CI/CD catalog](https://gitlab.techtailors.net/explore/catalog).

### deploy

Deploy an app to k3s using the omega shell runner (`tags: [nix, k8s]`). The consuming project must provide `flake.nix` (with a `push` input) and `deploy.nix`.

```yaml
include:
  - component: $CI_SERVER_FQDN/slopkit/push/deploy@latest
    inputs:
      deploy_nix: deploy.nix
      push_root_domain: example.com

deploy:
  extends: .push:deploy

deploy_review:
  extends: .push:review

stop_review:
  extends: .push:stop-review
```

Production deploys run on the default branch. Merge requests get a preview at `<app>-rev-<slug>.<rootDomain>`. Stopping the GitLab environment purges preview S3 objects, then deletes the preview resources. Production buckets stay deletion-protected.

Deploy target (pick one in the consuming project):

- **Host k3s**: readable kubeconfig on the runner (default on omega)
- **SSH**: `DEPLOY_HOST` + `DEPLOY_SSH_PRIVATE_KEY` / `DEPLOY_SSH_KEY`
- **Explicit**: `KUBECONFIG` or `DEPLOY_KUBECONFIG` CI variable

See the [deploy component page](https://gitlab.techtailors.net/explore/catalog/slopkit/push) for all inputs.

## Local development

Requires [devenv](https://devenv.sh/) (`direnv allow`). Run end-to-end tests with `./test/e2e.sh`.

## Contribute

Merge requests welcome on [slopkit/push](https://gitlab.techtailors.net/slopkit/push).
