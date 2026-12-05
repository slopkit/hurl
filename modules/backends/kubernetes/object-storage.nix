{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app ? name && config.app.objectStorage.enable) (
    let
      app = config.app;
      os = app.objectStorage;
      # Credentials reach a process only through dockerfile envFrom; static
      # sites have nothing to read them.
      guard = value:
        if app.type != "dockerfile"
        then throw "app.objectStorage.enable requires app.type = \"dockerfile\" (got \"${app.type}\")"
        else value;
    in {
      # Private (non-website) bucket from the s3-operator. The operator always
      # adds AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY to the Secret; the
      # templates add the S3_* names plus AWS_ENDPOINT_URL / AWS_DEFAULT_REGION
      # so AWS SDKs work without configuration.
      kubernetes.resources.s3buckets."${app.name}-objects" = guard {
        metadata.namespace = app.name;
        spec = {
          instance = os.instance;
          bucket = if os.bucket != null then os.bucket else app.name;
          secretName = "${app.name}-objects";
          deletionProtected = !app.preview;
          credentialTemplates = [
            { name = "S3_ENDPOINT"; template = "{{ .Endpoint }}"; }
            { name = "S3_BUCKET"; template = "{{ .Bucket }}"; }
            { name = "S3_ACCESS_KEY_ID"; template = "{{ .AccessKeyId }}"; secret = true; }
            { name = "S3_SECRET_ACCESS_KEY"; template = "{{ .SecretAccessKey }}"; secret = true; }
            { name = "S3_REGION"; template = "{{ .Region }}"; }
            { name = "AWS_ENDPOINT_URL"; template = "{{ .Endpoint }}"; }
            { name = "AWS_DEFAULT_REGION"; template = "{{ .Region }}"; }
          ];
        };
      };
    }
  );
}
