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

    ansiblePythonFor = pkgs:
      pkgs.python3.withPackages (ps: [
        ps.ansible-core
        ps.librouteros
        ps.tree-sitter-language-pack
      ]);

    ansibleToolingFor = pkgs: let
      python = pkgs.python3;
      ansibleLint = pkgs.ansible-lint.override {
        python3Packages = python.pkgs;
        ansible = python.pkgs.ansible-core;
      };
    in
      pkgs.buildEnv {
        name = "ansible-tooling";
        paths = [
          (ansiblePythonFor pkgs)
          ansibleLint
        ];
      };

    kubernetesSchemasFor = pkgs:
      pkgs.linkFarm "kubernetes-schemas" {
        core = pkgs.fetchFromGitHub {
          owner = "yannh";
          repo = "kubernetes-json-schema";
          rev = "d1c4696e4196b30341bd6831f1eaead0585ce936";
          sparseCheckout = ["v1.36.0-standalone-strict"];
          hash = "sha256-j7T2md4KI8IeA99jfFAHSdPWCofmk83te2iLZ8zZXRc=";
        };
        crds = pkgs.fetchFromGitHub {
          owner = "datreeio";
          repo = "CRDs-catalog";
          rev = "949aa8790a8382b195262b7b0655f7c91989fb62";
          hash = "sha256-tS6Pj+2Uz3CyOxmDKvoHYychULFZE89gCdd1jdIfmzo=";
        };
      };

    checkFluxKustomizationsFor = pkgs:
      pkgs.buildGoModule {
        pname = "check-flux-kustomizations";
        version = "0.1.0";
        src = ./tools/check-flux-kustomizations;
        vendorHash = "sha256-oP+5FIGDQkHidc0E4cihwaFDxS21JB1AK2EHWHT2Y7w=";
        nativeBuildInputs = [pkgs.makeWrapper];
        postInstall = ''
          wrapProgram $out/bin/check-flux-kustomizations \
            --suffix PATH : ${pkgs.lib.makeBinPath [pkgs.kustomize]}
        '';
      };
  in {
    packages = forAllSystems ({
      pkgs,
      system,
    }: {
      actionlint = pkgs.actionlint;
      ansible-lint = ansibleToolingFor pkgs;
      ast-grep = pkgs.ast-grep;
      comment-tools = pkgs.python3.withPackages (ps: [ps.tree-sitter-language-pack]);
      docker-compose = pkgs.docker-compose;
      kubernetes-schemas = kubernetesSchemasFor pkgs;
      kubernetes-tools = pkgs.buildEnv {
        name = "kubernetes-tools";
        paths = [
          (checkFluxKustomizationsFor pkgs)
          pkgs.kubeconform
          pkgs.kubernetes-helm
          pkgs.kustomize
          pkgs.prometheus.cli
          pkgs.yq-go
        ];
      };
      opentofu = pkgs.opentofu;
      property-tools = pkgs.buildEnv {
        name = "property-tools";
        paths = [
          (ansiblePythonFor pkgs)
          pkgs.bash
          pkgs.nodejs_24
          pkgs.yq-go
        ];
      };
      storage-lab = pkgs.lima;
      portainer-drift-tools = pkgs.yq-go;
      shellcheck = pkgs.shellcheck;
      terraform-ci = terraformCiFor pkgs;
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
          pkgs.nodejs_24
          pkgs.alejandra
          self.packages.${system}.actionlint
          self.packages.${system}.ast-grep
          self.packages.${system}.docker-compose
          self.packages.${system}.kubernetes-tools
          self.packages.${system}.opentofu
          self.packages.${system}.shellcheck
        ];
      };
    });
  };
}
