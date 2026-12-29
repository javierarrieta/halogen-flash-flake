{
  description = "NixOS deployment of peonist-ai/halogen-flash-server (AMD Strix Halo)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs = { nixpkgs, ... }: let
    pkgs = import nixpkgs { system = "x86_64-linux"; };
    # A NixOS module: exported as-is and evaluated inside the HOST's module
    # system, so podman and huggingface-hub come from the host's own nixpkgs.
    module = import ./nixos/module.nix;
    # Package/app outputs use this flake's pinned nixpkgs.
    launcher = import ./launcher.nix { inherit pkgs; };
  in {
    nixosModules.default = module;

    packages.x86_64-linux.default = launcher;
    packages.x86_64-linux.halogen-flash-server = launcher;

    apps.x86_64-linux.default = { program = "${launcher}/bin/halogen-flash-server"; };
    apps.x86_64-linux.halogen-flash-server = { program = "${launcher}/bin/halogen-flash-server"; };
  };
}
