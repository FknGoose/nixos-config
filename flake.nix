{
  description = "NixOS configuration";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?ref=nixos-unstable";
    nixos-hardware.url = "github:NixOS/nixos-hardware/master";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    opencode = {
      url = "github:anomalyco/opencode";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # No `follows`: mcp-nixos needs fastmcp 4, while our nixpkgs ships an
    # incompatible fastmcp 3 / mcp 2 pair.
    mcp-nixos.url = "github:utensils/mcp-nixos";
    microvm = {
      url = "github:astro/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zen-browser.url = "github:0xc000022070/zen-browser-flake";
    nixpak = {
      url = "github:nixpak/nixpak";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    yukigram.url = "github:yukigram/yukigram/release";
    stylix = {
      url = "github:nix-community/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixvim = {
      url = "github:nix-community/nixvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      nixos-hardware,
      home-manager,
      ...
    }:
    {
      formatter.x86_64-linux = nixpkgs.legacyPackages.x86_64-linux.nixfmt-tree; 
      packages.x86_64-linux = (import ./pkgs { pkgs = nixpkgs.legacyPackages.x86_64-linux; }) // {
        opencode-vm = nixpkgs.legacyPackages.x86_64-linux.callPackage ./pkgs/opencode-vm {
          runner = self.nixosConfigurations.opencode-vm.config.microvm.declaredRunner;
        };
      };
      nixosConfigurations.opencode-vm = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs; };
        modules = [
          inputs.microvm.nixosModules.microvm
          ./hosts/opencode-vm
        ];
      };
      nixosConfigurations.nixos-x390 = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs self; };
        modules = [
          ./hosts/nixos-x390
          nixos-hardware.nixosModules.lenovo-thinkpad-x390
          inputs.agenix.nixosModules.default
          home-manager.nixosModules.home-manager
          {
            home-manager = {
              backupFileExtension = "bak";
              overwriteBackup = true;
              useGlobalPkgs = true;
              useUserPackages = true;
              extraSpecialArgs = { inherit inputs self; };
              users.fkngoose = ./modules/home;
            };
          }
        ];
      };

    };
}

