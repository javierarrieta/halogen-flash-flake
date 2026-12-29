{
  description = "NixOS deployment of peonist-ai/halogen-flash-server (AMD Strix Halo)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, ... }: let
    pkgs = import nixpkgs { system = "x86_64-linux"; };
    # A NixOS module: exported as-is and evaluated inside the HOST's module
    # system, so podman and huggingface-hub come from the host's own nixpkgs.
    homeModule = import ./home/module.nix;
    nixosModule = import ./nixos/module.nix;
    # Package/app outputs use this flake's pinned nixpkgs.
    launcher = import ./launcher.nix { inherit pkgs; };
    flakeChecks = import ./tests/checks.nix { inherit pkgs self; };
  in {
    homeModules.default = homeModule;
    homeModules.halogenFlash = homeModule;

    nixosModules.default = nixosModule;
    nixosModules.halogenFlash = nixosModule;

    packages.x86_64-linux.default = launcher;
    packages.x86_64-linux.halogen-flash-server = launcher;

    apps.x86_64-linux.default = {
      type = "app";
      program = "${launcher}/bin/halogen-flash-server";
    };
    apps.x86_64-linux.halogen-flash-server = {
      type = "app";
      program = "${launcher}/bin/halogen-flash-server";
    };

    checks.x86_64-linux = flakeChecks;
  };
}
