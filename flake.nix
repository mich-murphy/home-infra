{
  description = "Homelab development environment";

  inputs = {
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.2605.1005841";
  };

  outputs = {
    self,
    nixpkgs,
  }: let
    allSystems = [
      "x86_64-linux"
      "aarch64-darwin"
    ];

    forAllSystems = f:
      nixpkgs.lib.genAttrs allSystems (system:
        f {
          inherit system;
          pkgs = import nixpkgs {
            inherit system;
            config = {allowUnfree = true;};
          };
        });

    terraformFor = pkgs:
      if pkgs.stdenv.isLinux
      then
        pkgs.buildFHSEnv {
          name = "terraform";
          targetPkgs = ps: [ps.terraform];
          runScript = "terraform";
        }
      else pkgs.terraform;

    terraformCiFor = pkgs:
      pkgs.writeShellScriptBin "terraform-ci" ''
        exec ${pkgs.terraform}/bin/terraform "$@"
      '';

    ansibleToolingFor = pkgs: let
      python = pkgs.python3;
      ansiblePython = python.withPackages (ps: [
        ps.ansible-core
        ps.librouteros
      ]);
      ansibleLint = pkgs.ansible-lint.override {
        python3Packages = python.pkgs;
        ansible = python.pkgs.ansible-core;
      };
    in
      pkgs.buildEnv {
        name = "ansible-tooling";
        paths = [
          ansiblePython
          ansibleLint
        ];
      };
  in {
    packages = forAllSystems ({pkgs, ...}: {
      actionlint = pkgs.actionlint;
      ansible-lint = ansibleToolingFor pkgs;
      ast-grep = pkgs.ast-grep;
      docker-compose = pkgs.docker-compose;
      portainer-drift-tools = pkgs.yq-go;
      shellcheck = pkgs.shellcheck;
      terraform-ci = terraformCiFor pkgs;
      vale = pkgs.vale.withStyles (s: [
        (s.google.overrideAttrs {
          version = "0.7.2";
          src = pkgs.fetchFromGitHub {
            owner = "vale-cli";
            repo = "Google";
            rev = "v0.7.2";
            hash = "sha256-KYnVm9LthNrcPBRUYzIAptyBPP4FXbeAIYiajdBUB6Y=";
          };
        })
      ]);
      terraform-config-tools = pkgs.buildEnv {
        name = "terraform-config-tools";
        paths = [
          pkgs.hcl2json
          pkgs.jq
        ];
      };
    });

    devShells = forAllSystems ({
      pkgs,
      system,
    }: {
      default = pkgs.mkShell {
        packages = [
          (terraformFor pkgs)
          self.packages.${system}.terraform-ci
          self.packages.${system}.terraform-config-tools
          self.packages.${system}.ansible-lint
          self.packages.${system}.portainer-drift-tools
          pkgs.alejandra
          self.packages.${system}.actionlint
          self.packages.${system}.ast-grep
          self.packages.${system}.docker-compose
          self.packages.${system}.shellcheck
          self.packages.${system}.vale
        ];
      };
    });
  };
}
