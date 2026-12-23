{
  app = {
    name = "panel";
    type = "dockerfile";
    domain = "panel.example.com";
    sso = {
      enable = true;
      publicPaths = [ "/public" ];
    };
    components.panel = {
      dockerfile = "Dockerfile";
      port = 80;
      prefix = [ "/" ];
    };
  };
}
