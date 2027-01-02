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

    platformFor = system:
      {
        x86_64-linux = "linux-amd64";
        aarch64-darwin = "darwin-arm64";
      }
      .${system};

    helmFor = pkgs: system: let
      version = "4.3.3";
      platform = platformFor system;
      archive = pkgs.fetchurl {
        url = "https://get.helm.sh/helm-v${version}-${platform}.tar.gz";
        hash =
          {
            linux-amd64 = "sha256-bN955o2jNeZ/YVyJyf8JD/RzPb/vXuj9X5P/vddGBlY=";
            darwin-arm64 = "sha256-+RWa/KiVLiXn/U+bdLB8tAKxGmw4xTZvkwz9LvJ/VGI=";
          }
          .${platform};
      };
    in
      pkgs.runCommand "helm-${version}" {} ''
        tar -xzf ${archive} ${platform}/helm
        install -Dm755 ${platform}/helm $out/bin/helm
      '';

    talosctlFor = pkgs: system: let
      version = "1.15.0";
      platform = platformFor system;
      binary = pkgs.fetchurl {
        url = "https://github.com/siderolabs/talos/releases/download/v${version}/talosctl-${platform}";
        hash =
          {
            linux-amd64 = "sha256-YJ3jTQSE34bt1wx1tnGOXecmDxHKe1XNaLxinY/M2No=";
            darwin-arm64 = "sha256-CRKKvcAiEa1G/0Bh/ds15nf4mbActNJ+uIApoKn+iOY=";
          }
          .${platform};
      };
    in
      pkgs.runCommand "talosctl-${version}" {} ''
        install -Dm755 ${binary} $out/bin/talosctl
      '';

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
        vendorHash = "sha256-6lSFiTc8fvLu6hBRytds50UCSfi2OrHNAH/oLMxvpLA=";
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
      ansible-lint = pkgs.buildEnv {
        name = "ansible-tooling";
        paths = [
          (pkgs.python3.withPackages (ps: [ps.ansible-core ps.librouteros]))
          pkgs.ansible-lint
        ];
      };
      ast-grep = pkgs.ast-grep;
      kubernetes-schemas = kubernetesSchemasFor pkgs;
      kubernetes-tools = pkgs.buildEnv {
        name = "kubernetes-tools";
        paths = [
          (checkFluxKustomizationsFor pkgs)
          pkgs.kubeconform
          (helmFor pkgs system)
          (talosctlFor pkgs system)
          pkgs.jq
          pkgs.kustomize
          pkgs.prometheus.cli
          pkgs.yq-go
        ];
      };
      opentofu = pkgs.opentofu;
      shellcheck = pkgs.shellcheck;
    });

    devShells = forAllSystems ({
      pkgs,
      system,
    }: {
      default = pkgs.mkShell {
        packages = [
          self.packages.${system}.ansible-lint
          pkgs.alejandra
          self.packages.${system}.actionlint
          self.packages.${system}.ast-grep
          self.packages.${system}.kubernetes-tools
          self.packages.${system}.opentofu
          self.packages.${system}.shellcheck
        ];
      };
    });
  };
}
