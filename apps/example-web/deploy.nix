{
  app = {
    name = "example-web";
    type = "dockerfile";

    components = {
      frontend = {
        dockerfile = "frontend/Dockerfile";
        port = 80;
        prefix = [ "/" ];
      };
      backend = {
        dockerfile = "backend/Dockerfile";
        port = 8080;
        prefix = [ "/api" ];
      };
    };

    resources = {
      cpu = "100m";
      memory = "128Mi";
    };
  };
}
