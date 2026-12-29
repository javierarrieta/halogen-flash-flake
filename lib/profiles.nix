# Pure model-profile resolution shared by the NixOS module, the Home Manager
# module, and the launcher package.
rec {
  defaultModelProfile = "qwen38-flash-next";

  load = path: builtins.fromJSON (builtins.readFile path);

  merge =
    { lib, builtInProfiles, overrides }:
    lib.recursiveUpdate builtInProfiles overrides;

  resolve =
    { lib, cfg, builtInProfiles }:
    let
      allProfiles = merge {
        inherit lib builtInProfiles;
        overrides = cfg.profiles or { };
      };
      modelProfile = cfg.modelProfile or defaultModelProfile;
      unknownProfileMessage =
        "services.halogenFlash.modelProfile: unknown profile `${modelProfile}`; available: ${
          lib.concatStringsSep ", " (builtins.attrNames allProfiles)
        }.";
      activeProfile =
        if allProfiles ? ${modelProfile} then allProfiles.${modelProfile} else throw unknownProfileMessage;
      normalizeBase =
        s:
        if s == "" || s == "/" then
          ""
        else if lib.hasSuffix "/" s then
          normalizeBase (lib.removeSuffix "/" s)
        else
          s;
      modelsBaseDir = normalizeBase (cfg.modelsBaseDir or "");
      modelsDir = "${modelsBaseDir}/${modelProfile}";
      download = cfg.download or { };
      versionedActive = (download.enable or false) && (download.toVersionedDir or true);
      versionsDir = "${modelsDir}/versions";
      currentLink = "${modelsDir}/current";
      targetRevision =
        if (download.revision or "") != "" then download.revision else activeProfile.revision;
      mountSource = if versionedActive then currentLink else modelsDir;
      roleUnitNames =
        if (cfg.mode or "all") == "all" then
          [ "halogen-flash" ]
        else
          [
            "halogen-flash-engine"
            "halogen-flash-api"
          ];
    in
    {
      inherit
        allProfiles
        activeProfile
        modelsBaseDir
        modelsDir
        versionedActive
        versionsDir
        currentLink
        targetRevision
        mountSource
        roleUnitNames
        ;
      effectiveEnvironment = (activeProfile.environment or { }) // (cfg.environment or { });
    };

  launcherTable =
    { lib, builtInProfiles }:
    lib.mapAttrsToList (name: profile: {
      inherit name;
      repo = profile.repo;
      environment = profile.environment or { };
    }) builtInProfiles;
}
