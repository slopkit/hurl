{ variables, ... }:
{
  app = {
    name = "example";
    type = "dockerfile";
    domain = null;

    registry = "ghcr.io/push";

    postgres.enable = false;

    storage.enable = true;
    storage.size = "1Gi";

    env = {
      APP_ENV = "production";
      HELLO = "world";
      # EXAMPLE_SECRET = variables.EXAMPLE_SECRET;
    };

    resources = {
      cpu = "100m";
      memory = "128Mi";
    };

    replicas = 1;
  };
}
