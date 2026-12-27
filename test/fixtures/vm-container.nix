{ variables, ... }:
{
  app = {
    name = "notes";
    type = "dockerfile";
    env.PUBLIC_URL = "https://${variables.SLOPKIT_HOST}";
    components = {
      web = {
        image = "docker.io/library/nginx:alpine";
        healthPath = "/";
      };
      api = {
        image = "docker.io/traefik/whoami:v1.11";
        prefix = [ "/api" ];
        env = {
          TOKEN = variables.API_TOKEN;
          SMTP = "smtp://notes:${variables.SMTP_PASSWORD}@mail.example.com";
          QUOTE = "it's";
        };
        storage.enable = true;
        privileged = true;
        deploy.terminationGracePeriodSeconds = 120;
      };
    };
    vm = {
      title = "Notes";
      baseUrl = "https://notes.example.com/vm";
      secrets = {
        API_TOKEN = {
          from = "generate";
          description = "API token";
        };
        SMTP_PASSWORD = {
          from = "ask";
          description = "Password of the mail account";
        };
      };
      nextSteps = "Open https://@HOST@/api";
    };
  };
}
