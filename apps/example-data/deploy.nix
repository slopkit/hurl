{
  app = {
    name = "example-data";
    type = "dockerfile";
    postgres.enable = true;
    storage.enable = true;
    previewData = "copy";
    objectStorage.enable = true;
  };
}
