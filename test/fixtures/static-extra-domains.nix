{
  app = {
    name = "site";
    type = "static";
    domain = "prod.example.com";
    extraDomains = [ "alias.example.com" ];
    staticPaths = [ "index.html" ];
  };
}
