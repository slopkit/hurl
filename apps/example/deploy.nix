{
  app = {
    name = "example";
    type = "dockerfile";
    domain = null;

    registry = "ghcr.io/web-agency";

    postgres.enable = false;

    storage.enable = true;
    storage.size = "1Gi";

    env = {
      APP_ENV = "production";
      HELLO = "world";
    };

    resources = {
      cpu = "100m";
      memory = "128Mi";
    };

    replicas = 1;
  };
}
