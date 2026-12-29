# The `nix run` launcher: a foreground podman wrapper around the pinned
# upstream container. Profile defaults, the image pin, and the container
# contract come from lib/ so they stay one source of truth with the NixOS and
# Home Manager modules. Runtime values (profile selection, paths, port,
# download repo, pass-through arguments) are resolved in the shell.
{
  pkgs,
  podman ? pkgs.podman,
}:
let
  lib = pkgs.lib;
  profiles = import ./lib/profiles.nix;
  options = import ./lib/options.nix;
  container = import ./lib/container.nix;

  builtInProfiles = profiles.load ./nixos/profiles.json;
  profileTable = profiles.launcherTable {
    inherit lib builtInProfiles;
  };
  profileNames = map (profile: profile.name) profileTable;

  # The launcher has no module system to resolve profiles at run time, so the
  # built-in table is embedded as a shell case statement.
  shellSingleQuote = value: "'${lib.replaceStrings [ "'" ] [ "'\\''" ] value}'";
  shellDoubleQuote =
    value:
    "\"${
      lib.replaceStrings [ "\\" "\"" "$" "`" ] [ "\\\\" "\\\"" "\\$" "\\`" ] value
    }\"";
  profileCase =
    profile:
    let
      envEntries = lib.mapAttrsToList (name: value: "${name}=${value}") profile.environment;
      envArray =
        if envEntries == [ ] then
          "profile_env=( )"
        else
          "profile_env=( ${lib.concatMapStringsSep " " shellDoubleQuote envEntries} )";
    in
    ''
      ${profile.name})
        selected_profile_repo=${shellSingleQuote profile.repo}
        ${envArray}
        ;;
    '';

  launcherArgs = [
    "--name"
    "halogen-flash-run"
    "--rm"
    "--replace"
  ]
  ++ container.contractArgs;
in
pkgs.writeShellApplication {
  name = "halogen-flash-server";
  runtimeInputs = [ podman ];
  text = ''
    default_image=${lib.escapeShellArg options.imageDefault}

    profile="''${HALOGEN_MODEL_PROFILE:-${profiles.defaultModelProfile}}"
    image="''${HALOGEN_IMAGE:-$default_image}"
    models_dir="''${HALOGEN_MODELS_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/halogen-flash/$profile/models}"
    port="''${HALOGEN_PORT:-8731}"

    case "$profile" in
    ${lib.concatMapStrings profileCase profileTable}  *)
        printf 'unknown HALOGEN_MODEL_PROFILE: %s\n' "$profile" >&2
        printf 'available profiles: %s\n' ${lib.escapeShellArg (lib.concatStringsSep ", " profileNames)} >&2
        exit 2
        ;;
    esac

    if [ "''${HALOGEN_DOWNLOAD+x}" = x ]; then
      download_repo="$HALOGEN_DOWNLOAD"
    else
      download_repo="$selected_profile_repo"
    fi

    if [ -n "$download_repo" ]; then
      mount_mode=rw
    else
      mount_mode=ro
    fi

    args=(${lib.escapeShellArgs launcherArgs})
    args+=(-v "$models_dir:/models:$mount_mode")
    args+=(-v "$models_dir/tokenizer:/tokenizer:ro")
    args+=(--network=host)
    for entry in "''${profile_env[@]}"; do
      args+=(-e "$entry")
    done
    args+=(-e HALOGEN_API_PORT="$port")
    if [ -n "$download_repo" ]; then
      args+=(-e HALOGEN_DOWNLOAD="$download_repo")
    fi
    args+=("$@")
    args+=("$image" all)

    exec podman run "''${args[@]}"
  '';
}
