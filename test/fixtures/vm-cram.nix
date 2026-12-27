{ variables, ... }:
{
  app = {
    name = "reports";
    type = "dockerfile";
    components.reports = {
      cram = {
        domain = "reports.example.com";
        args = [
          "serve"
          "--title"
          "100% of $HOME"
        ];
      };
      port = 7430;
      storage.enable = true;
      env.TOKENS = "main=${variables.REPORTS_TOKEN}";
    };
    vm = {
      title = "Reports";
      baseUrl = "https://reports.example.com/vm";
      packages = [ "fonts-dejavu-core" ];
      secrets.REPORTS_TOKEN = {
        from = "generate";
        description = "Write token";
      };
    };
  };
}
