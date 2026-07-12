{ variables, ... }:
{
  app = {
    name = "good";
    type = "dockerfile";
    env = {
      SECRET = variables.MY_SECRET;
    };
  };
}
