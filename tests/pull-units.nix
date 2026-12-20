# Dump the image-pull related generated unit configuration for one image value,
# so the caller can assert it is invariant across image bumps and wired to the
# intent file, timer, and startup.
{ image }:
let
  mod = import ../nixos/module.nix;
  ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      mod
      {
        services.halogenFlash = {
          enable = true;
          pull.enable = true;
          modelsBaseDir = "/var/lib/halogen/models";
          inherit image;
        };
      }
    ];
  };

  dumpSection =
    prefix: sect:
    builtins.concatStringsSep "\n" (
      map (k: "${prefix}_${k}=${builtins.toString (builtins.getAttr k sect)}") (
        builtins.sort builtins.lessThan (builtins.attrNames sect)
      )
    );

  dumpUnit =
    kind: name:
    let
      u = ev.config.systemd.${kind}.${name} or { };
      p = builtins.replaceStrings [ "-" ] [ "_" ] name;
      cfg =
        if kind == "services" then
          (u.serviceConfig or { })
        else if kind == "paths" then
          (u.pathConfig or { })
        else
          (u.timerConfig or { });
    in
    ''
      ### ${kind} ${name}
      ${p}_description=${u.description or ""}
      ${p}_after=${builtins.toString (u.after or [ ])}
      ${p}_before=${builtins.toString (u.before or [ ])}
      ${p}_requires=${builtins.toString (u.requires or [ ])}
      ${p}_wants=${builtins.toString (u.wants or [ ])}
      ${p}_wantedBy=${builtins.toString (u.wantedBy or [ ])}
      ${p}_partOf=${builtins.toString (u.partOf or [ ])}
      ${dumpSection "${p}_UNIT" (u.unitConfig or { })}
      ${dumpSection "${p}_CFG" cfg}
    '';

  roleUnitNames =
    if ev.config.services.halogenFlash.mode == "split" then
      [
        "halogen-flash-engine"
        "halogen-flash-api"
      ]
    else
      [ "halogen-flash" ];
in
''
  EXISTS_SERVICE=${if ev.config.systemd.services ? "halogen-flash-pull" then "1" else "0"}
  EXISTS_PATH=${if ev.config.systemd.paths ? "halogen-flash-image" then "1" else "0"}
  EXISTS_TIMER=${if ev.config.systemd.timers ? "halogen-flash-pull" then "1" else "0"}
  ${dumpUnit "services" "halogen-flash-pull"}
  ${dumpUnit "paths" "halogen-flash-image"}
  ${dumpUnit "timers" "halogen-flash-pull"}
  ### ROLE
  ${builtins.concatStringsSep "\n" (
    map (n: dumpUnit "services" n) roleUnitNames
  )}
  ### ETC
  ETC_DESIRED=${
    builtins.replaceStrings [ "\n" ] [ "\\n" ] (
      ev.config.environment.etc."halogen-flash/desired-image".text or "<none>"
    )
  }
''
