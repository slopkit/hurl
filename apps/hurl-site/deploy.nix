{
  app = {
    name = "hurl-site";
    type = "static";
    domain = "hurl.slopkit.dev";

    resources = {
      cpu = "100m";
      memory = "128Mi";
    };

    replicas = 1;

    staticFiles = {
      "index.html" = builtins.readFile ./index.html;
    };
  };
}
