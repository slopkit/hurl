{
  app = {
    name = "storage-class";
    type = "dockerfile";
    storage = {
      enable = true;
      size = "2Gi";
      class = "custom-ssd";
    };
  };
}
