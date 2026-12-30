# Hurl

[![AI:X, written by AI](https://img.shields.io/badge/AI-EXECUTE-grey?style=flat&logoSize=auto&labelColor=13171f)](https://wito.dev/blog/my-ai-philosophy)

Hurl deploys a web app to a k3s cluster from one `deploy.nix` file and a GitLab CI/CD component.

[![Hurl: hurl the slop at production](https://hurl.slopkit.dev/og-image.png)](https://hurl.slopkit.dev/)

An app declares what it is in `deploy.nix`: a Dockerfile app, or a static site uploaded to S3. CI builds the image or uploads the files, renders Kubernetes manifests with Nix and Kubenix, and applies them. Merge requests get preview environments. Dockerfile apps can ask for a Postgres database and a private bucket.

The source lives at [slopkit/push](https://gitlab.techtailors.net/slopkit/push) on GitLab, where the component is published.

## Deploy a static site

`deploy.nix` at the root of the project:

```nix
{
  app = {
    name = "my-site";
    type = "static";
    domain = "my-site.example.com";
    staticPaths = [ "index.html" ];
  };
}
```

`.gitlab-ci.yml`:

```yaml
include:
  - component: $CI_SERVER_FQDN/slopkit/push/deploy@main
    inputs:
      deploy_nix: deploy.nix
      push_root_domain: example.com
```

Pushes to the default branch deploy to production; merge requests deploy a preview at `<app>-rev-<slug>.<rootDomain>`. The runner needs the `nix` and `k8s` tags. Deploy jobs hold only an app-scoped credential: provision the app once on the cluster host, store its kubeconfig as `PUSH_DEPLOY_KUBECONFIG_<APP>` (or `PUSH_DEPLOY_KUBECONFIG`) and a provisioning token as `PUSH_PROVISION_TOKEN_<APP>`, and point `PUSH_PROVISION_URL` at the provisioner service. See [deploy credentials and provisioning](docs/guide.md#deploy-credentials-and-provisioning). A job without the scoped credential fails before writing anything.

[apps/](apps/) holds example Dockerfile, static and data apps.

## Give people a one-VM install

The same app format can describe a product that others run themselves. Hurl generates an install script, a cloud-init file and cloud console templates from it: [One-VM installs](docs/guide.md#one-vm-installs).

## Develop

Requires [devenv](https://devenv.sh/). `./test/e2e.sh` runs the end-to-end tests.

## Documentation

- [docs/guide.md](docs/guide.md): the jobs the component creates, built static sites, Postgres and object storage, and deploy targets.
- [Deploy component](https://gitlab.techtailors.net/explore/catalog/slopkit/push): every input.
- [CHANGELOG.md](CHANGELOG.md): user-visible changes.

## Status

Pre-alpha.

## License

[EUPL-1.2](LICENSE)
