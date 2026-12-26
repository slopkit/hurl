{
  app = {
    name = "assets";
    type = "static";
    domain = "assets.example.com";
    staticPaths = [ "index.html" ];
    sso.enable = true;
    cors = {
      enable = true;
      allowOrigins = [ "https://app.example.com" ];
      allowHeaders = [ "Range" ];
      maxAge = 600;
    };
  };
}
