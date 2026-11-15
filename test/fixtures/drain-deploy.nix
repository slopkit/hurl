{ variables, ... }:
{
  app = {
    name = "drained";
    type = "dockerfile";
    env.SECRET = variables.MY_SECRET;
    replicas = 1;
    components.relay = {
      dockerfile = "Dockerfile";
      port = 80;
      healthPath = "/healthz";
      storage.enable = true;
      storage.size = "20Gi";
      storage.path = "/data";
      # No `deploy.strategy`: a single-replica storage app must derive Recreate.
      deploy.terminationGracePeriodSeconds = 120;
    };
  };
}
