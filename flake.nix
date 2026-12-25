{
  description = "nitomoki の dotfiles（home-manager で Mac / Linux の両方に配る）";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      home-manager,
      nix-darwin,
      ...
    }:
    let
      # 名前は Makefile の MACHINE と揃える（.claude/skills_<machine>/ と
      # .config/wezterm/wezterm_<machine>.lua の選択に使う）。
      machines = {
        mac = {
          system = "aarch64-darwin";
          homeDirectory = "/Users/tomoki";
        };
        nucbox = {
          system = "x86_64-linux";
          homeDirectory = "/home/tomoki";
        };
        wsl2 = {
          system = "x86_64-linux";
          homeDirectory = "/home/tomoki";
        };
      };

      mkHome =
        machine:
        { system, homeDirectory }:
        home-manager.lib.homeManagerConfiguration {
          pkgs = nixpkgs.legacyPackages.${system};
          extraSpecialArgs = { inherit machine; };
          modules = [
            ./nix/home.nix
            {
              home.username = "tomoki";
              home.homeDirectory = homeDirectory;
            }
          ];
        };

      # Mac は nix-darwin の中で home-manager を動かす（Homebrew も nix-darwin が管理する）。
      # homeConfigurations.mac は nix-darwin へ切り替える前の状態に戻すために残している。
      darwinConfigurations.mac = nix-darwin.lib.darwinSystem {
        modules = [
          ./nix/darwin.nix
          home-manager.darwinModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.extraSpecialArgs.machine = "mac";
            home-manager.users.tomoki = ./nix/home.nix;
          }
        ];
      };

      # NixOS の NucBox。home-manager は NixOS の中で動かす（Mac の nix-darwin と同じ形）。
      # homeConfigurations.nucbox は Ubuntu の NucBox 用で、NixOS ではこちらを使う。
      nixosConfigurations.nucbox = nixpkgs.lib.nixosSystem {
        modules = [
          ./nix/nixos/nucbox/configuration.nix
          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.extraSpecialArgs.machine = "nucbox";
            home-manager.users.tomoki = ./nix/home.nix;
            # Ubuntu で使っていた standalone の home-manager が張ったファイルと重なったときの退避先。
            home-manager.backupFileExtension = "pre-nixos";
          }
        ];
      };

      systems = nixpkgs.lib.unique (nixpkgs.lib.mapAttrsToList (_: m: m.system) machines);
      forAllSystems = f: nixpkgs.lib.genAttrs systems f;
    in
    {
      inherit darwinConfigurations nixosConfigurations;
      homeConfigurations = nixpkgs.lib.mapAttrs mkHome machines;

      # 初回は home-manager コマンドが無いので `nix run .#home-manager` で呼ぶ。
      # flake.lock で固定した版を使うため、nixpkgs の home-manager は使わない。
      packages = forAllSystems (
        system:
        {
          home-manager = home-manager.packages.${system}.default;
          default = home-manager.packages.${system}.default;
        }
        # 初回は darwin-rebuild も無いので `nix run .#darwin-rebuild` で呼ぶ。
        // nixpkgs.lib.optionalAttrs (nixpkgs.lib.hasSuffix "-darwin" system) {
          darwin-rebuild = nix-darwin.packages.${system}.darwin-rebuild;
        }
      );

      # `nix flake check --all-systems` は全 system の checks を評価し、手元の system の分だけ
      # ビルドする。Mac で走らせても Linux 側の設定の評価エラーは拾える（make nix-check）。
      # --all-systems を付けないと、他の system の分は評価もされない。
      checks = forAllSystems (
        system:
        nixpkgs.lib.mapAttrs (name: hm: hm.activationPackage) (
          nixpkgs.lib.filterAttrs (name: _: machines.${name}.system == system) (
            nixpkgs.lib.mapAttrs mkHome machines
          )
        )
        // nixpkgs.lib.optionalAttrs (system == "aarch64-darwin") {
          darwin-mac = darwinConfigurations.mac.system;
        }
        // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          sudo-approve = import ./nix/nixos/nucbox/sudo-approve/vm-test.nix {
            pkgs = nixpkgs.legacyPackages.${system};
          };
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt);
    };
}
