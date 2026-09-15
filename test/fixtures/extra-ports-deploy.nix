{
  app = {
    name = "extra-ports";
    type = "dockerfile";
    components = {
      collector = {
        dockerfile = "Dockerfile";
        port = 80;
        extraPorts = [ 9494 ];
        deploy.strategy = "recreate";
        prefix = [ "/v1" ];
      };
    };
  };
}
