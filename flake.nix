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
    let
      # anomalyco/opencode#66375 (node_modules hashes) is merged, so the
      # upstream flake's nix/hashes.json is authoritative and the locally
      # pinned hash override is no longer needed.
      mkOpencode =
        system:
        let
          npkgs = nixpkgs.legacyPackages.${system};
          pkg = inputs.opencode.packages.${system}.opencode;
        in
        pkg.overrideAttrs (old: {
          # The release embeds a prebuilt glibc `opencode-pty` helper in the
          # single-file binary and extracts it at runtime. It hardcodes
          # /lib64/ld-linux-x86-64.so.2, which does not exist on NixOS, so the
          # persistent PTY daemon never starts and every shell command falls
          # back to a throwaway process. Patch a copy of the helper and let the
          # build embed it instead.
          nativeBuildInputs =
            (old.nativeBuildInputs or [ ])
            ++ npkgs.lib.optionals npkgs.stdenv.hostPlatform.isLinux [ npkgs.patchelf ];
          preBuild = (old.preBuild or "") + "\n" + npkgs.lib.optionalString npkgs.stdenv.hostPlatform.isLinux (
            let
              platform = npkgs.stdenv.hostPlatform;
              cpu = if platform.isAarch64 then "arm64" else "x64";
              libc = if platform.isMusl then "musl" else "gnu";
              ptyPkg = "pty-linux-${cpu}-${libc}";
              ptyOut = "$TMPDIR/opencode-pty-patched";
            in
            ''
              grep -Rqs 'OPENCODE_PTY_BIN' packages/cli/script || {
                echo "opencode-pty: packages/cli/script no longer honors OPENCODE_PTY_BIN" >&2
                exit 1
              }
              pty=$(find -L . -path "*/@opencode/${ptyPkg}/bin/opencode-pty" -type f -print -quit 2>/dev/null || true)
              test -n "$pty"
              install -m 755 "$pty" "${ptyOut}"
              if patchelf --print-interpreter "${ptyOut}" >/dev/null 2>&1; then
                # RUNPATH needs the interpreter and all of the helper's NEEDED
                # libraries; for the shipped helper those are glibc only.
                patchelf \
                  --set-interpreter ${npkgs.stdenv.cc.bintools.dynamicLinker} \
                  --set-rpath ${npkgs.stdenv.cc.libc}/lib \
                  "${ptyOut}"
              else
                echo "opencode-pty is statically linked; skipping patchelf"
              fi
              # Fail the build instead of silently falling back at runtime.
              "${ptyOut}" --version
              export OPENCODE_PTY_BIN="${ptyOut}"
            ''
          );
          # Guard against upstream dropping `runHook preBuild` or the
          # OPENCODE_PTY_BIN embedding path, which would silently embed an
          # unpatched helper.
          postInstall = (old.postInstall or "") + "\n" + npkgs.lib.optionalString npkgs.stdenv.hostPlatform.isLinux ''
            test -x "''${OPENCODE_PTY_BIN:-/nonexistent}" || {
              echo "opencode-pty patch did not run: upstream build no longer calls runHook preBuild" >&2
              exit 1
            }
          '';
        });
    in
    {
      formatter.x86_64-linux = nixpkgs.legacyPackages.x86_64-linux.nixfmt-tree; 
      packages.x86_64-linux = (import ./pkgs { pkgs = nixpkgs.legacyPackages.x86_64-linux; }) // {
        opencode = mkOpencode "x86_64-linux";
      };
      nixosConfigurations.opencode-vm = nixpkgs.lib.nixosSystem {
        specialArgs = { inherit inputs self; };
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

