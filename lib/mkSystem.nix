{ inputs
, overlays ? { }
, ...
}:
{
  # Minimal bootstrap system for initial installation
  # Skips all custom modules to avoid compatibility issues with older ISOs
  # Does NOT use overlays to avoid any potential conflicts
  mkNixosBootstrapSystem = system: hostname:
    inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        {
          nixpkgs.hostPlatform = system;
          nixpkgs.config.allowUnfree = true;
          _module.args = {
            inherit inputs system;
          };
        }
        inputs.disko.nixosModules.disko
        # Skip all complex modules for bootstrap - just the host config
        ../hosts/${hostname}
      ];
      specialArgs = {
        inherit inputs hostname;
      };
    };

  mkNixosSystem =
    { system
    , hostname
    , extraModules ? [ ]        # extra modules (e.g. sd-image builder)
    , extraHomeModules ? [ ]    # feature modules shared with Home Manager
      # nixpkgs for this host. Defaults to the shared pin; a host that should
      # track a newer revision than the rest (mx-edge) passes its own input.
    , nixpkgs ? inputs.nixpkgs
    }:
    let
      # Import custom library helpers for injection into modules
      mylib = import ./default.nix { inherit (nixpkgs) lib; };
    in
    nixpkgs.lib.nixosSystem {
      inherit system;
      pkgs = import nixpkgs {
        inherit system;
        overlays = builtins.attrValues overlays;
        config = {
          allowUnfree = true;
          allowUnfreePredicate = _: true;
          # WORKAROUND (2026-12-16): NixOS 26.11 marks pinchflat insecure for
          # CVEs in its Elixir dependencies. Forge runs the same 2025.9.26
          # release it ran on 25.11, behind Caddy + PocketID. Pinned to the
          # exact name-version so a new release has to be reviewed again.
          # Check: switch Forge to pkgs.pinchflat-ngx (the maintained fork
          # nixpkgs suggests) or drop pinchflat; then remove this entry.
          permittedInsecurePackages = [ "pinchflat-2025.9.26" ];
        };
      };
      modules = [
        {
          nixpkgs.hostPlatform = system;
          _module.args = {
            inherit inputs system;
          };
        }
        inputs.disko.nixosModules.disko
        inputs.home-manager.nixosModules.home-manager
        inputs.sops-nix.nixosModules.sops
        ../modules/common/sops-package.nix
        inputs.impermanence.nixosModules.impermanence
        {
          home-manager = {
            useUserPackages = true;
            useGlobalPkgs = true;
            sharedModules = [
              inputs.sops-nix.homeModules.sops
              ../modules/common/sops-package.nix
              inputs.catppuccin.homeManagerModules.catppuccin
            ] ++ extraHomeModules;
            extraSpecialArgs = {
              inherit inputs hostname system;
            };
            users.ryan = ../home/ryan;
          };
        }
        ../modules/common
        # All NixOS modules including every service module. Service modules are
        # enable-gated and default off, so importing them everywhere is free:
        # measured eval cost of all 87 vs a 2-category subset is identical
        # (within noise) — selective category loading was removed accordingly.
        ../modules/nixos
        ../hosts/${hostname}
      ] ++ extraModules;
      specialArgs = {
        inherit inputs hostname mylib;
      };
    };

  mkDarwinSystem =
    { system
    , hostname
    , extraModules ? [ ]
    , extraHomeModules ? [ ]
    }:
    inputs.nix-darwin.lib.darwinSystem {
      inherit system;
      pkgs = import inputs.nixpkgs {
        inherit system;
        overlays = builtins.attrValues overlays;
        config = {
          allowUnfree = true;
          allowUnfreePredicate = _: true;
        };
      };
      modules = [
        {
          nixpkgs.hostPlatform = system;
          _module.args = {
            inherit inputs;
          };
        }
        inputs.home-manager.darwinModules.home-manager
        {
          home-manager = {
            useUserPackages = true;
            useGlobalPkgs = true;
            backupFileExtension = "backup";
            sharedModules = [
              inputs.sops-nix.homeModules.sops
              ../modules/common/sops-package.nix
              inputs.nixvim.homeModules.nixvim
              inputs.catppuccin.homeManagerModules.catppuccin
            ] ++ extraHomeModules;
            extraSpecialArgs = {
              inherit inputs hostname system;
            };
            users.ryan = ../home/ryan;
          };
        }
        ../modules/common
        ../modules/darwin
      ] ++ extraModules ++ [
        ../hosts/${hostname}
      ];
      specialArgs = {
        inherit inputs hostname;
      };
    };
}
