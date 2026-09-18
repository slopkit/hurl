{
  app = {
    name = "remote-image";
    type = "dockerfile";
    components.panel = {
      image = "registry.example.com/app/panel:latest";
      imagePullPolicy = "Always";
      port = 80;
      prefix = [ "/" ];
    };
  };
}
