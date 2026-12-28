{ variables, ... }:
{
  app = {
    name = "my-data";
    type = "dockerfile";
    postgres.enable = true;
    components.api = {
      # Serves the database over HTTP, and answers only when it is connected.
      image = "docker.io/postgrest/postgrest:latest";
      port = 3000;
      healthPath = "/";
      env = {
        PGRST_DB_URI = "postgres://my_data:${variables.POSTGRES_PASSWORD}@postgres:5432/my_data";
        PGRST_DB_ANON_ROLE = "my_data";
      };
    };
    vm = {
      title = "My data";
      baseUrl = "https://data.example.com/vm";
    };
  };
}
