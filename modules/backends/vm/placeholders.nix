# `variables.NAME` in a VM file has no value when the files are generated: it
# evaluates to a marker, and the install script fills it in on the VM.
{ lib }:

let
  pattern = "@@push-variable:([A-Za-z_][A-Za-z0-9_]*)@@";
in
rec {
  # The address people reach the VM at: its domain or its public IPv4.
  hostVariable = "SLOPKIT_HOST";

  # Made on the VM for `app.postgres.enable`.
  postgresPassword = "POSTGRES_PASSWORD";

  mark = name: "@@push-variable:${name}@@";

  # [ "literal" { variable = "NAME"; } ... ]
  parts =
    value:
    lib.filter (p: p != "") (
      map (p: if lib.isList p then { variable = lib.head p; } else p) (builtins.split pattern value)
    );

  names = value: map (p: p.variable) (lib.filter lib.isAttrs (parts value));
}
