{
  description = "A basic flake to with Gleam language";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs?ref=nixpkgs-unstable";
    treefmt-nix.url = "github:numtide/treefmt-nix";
    flake-parts.url = "github:hercules-ci/flake-parts";
    systems.url = "github:nix-systems/default";
    git-hooks-nix.url = "github:cachix/git-hooks.nix";
    devenv.url = "github:cachix/devenv";
    gleam-overlay.url = "github:Comamoca/gleam-overlay";
    gleam2nix.url = "git+https://git.isincredibly.gay/srxl/gleam2nix";
    gleam2nix.inputs.nixpkgs.follows = "nixpkgs";
    fenix.url = "github:nix-community/fenix";
    fenix.inputs.nixpkgs.follows = "nixpkgs";
    process-compose-flake.url = "github:Platonic-Systems/process-compose-flake";
    services-flake.url = "github:juspay/services-flake";
    deploy-rs.url = "github:serokell/deploy-rs";
    deploy-rs.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    inputs@{
      self,
      systems,
      nixpkgs,
      flake-parts,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        inputs.treefmt-nix.flakeModule
        inputs.git-hooks-nix.flakeModule
        inputs.devenv.flakeModule
        inputs.process-compose-flake.flakeModule
      ];
      systems = import inputs.systems;

      # ビルドは host で行い、orangepi5 には closure を配るだけ。
      # hostname は ~/.ssh/config の Host 名として解決する。
      flake.deploy.nodes.orangepi5 = {
        hostname = "orangepi5-cf";
        sshUser = "coma";
        sshOpts = [
          "-o"
          "IdentitiesOnly=yes"
          "-i"
          "~/.ssh/id_ed25519"
        ];
        profiles.glanty = {
          user = "coma";
          # profile を差し替えただけでは常駐中の glanty-telegram が古いバイナリのままなので、
          # activate で再起動する (coma は sudo -n が通る)。
          path = inputs.deploy-rs.lib.aarch64-linux.activate.custom self.packages.aarch64-linux.default "sudo -n systemctl restart glanty-telegram";
        };
      };

      # services.glanty.tasks.<name> = { at = "08:00"; prompt = "..."; }: one
      # oneshot service and one timer per task. See nix/glanty-tasks.nix.
      flake.nixosModules.glanty-tasks =
        { lib, pkgs, ... }:
        {
          imports = [ ./nix/glanty-tasks.nix ];
          services.glanty.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.default;
        };

      perSystem =
        {
          config,
          pkgs,
          system,
          ...
        }:
        let
          stdenv = pkgs.stdenv;

          monorepoSrc = pkgs.lib.cleanSourceWith {
            name = "packages";
            src = ./packages;
            # test/ は dev 依存 (gleeunit) を要求し、build/ は不要
            filter =
              path: _type:
              !(builtins.elem (baseNameOf path) [
                "test"
                "build"
              ]);
          };

          app = pkgs.buildGleamApplication {
            pname = "glanty-agent";
            version = "1.0.0";
            src = monorepoSrc;
            sourceRoot = "packages/glanty_agent";
            # フィルタ済みの store 内の gleam.nix を読むことで、path 依存 (../glanty など) も
            # フィルタ済みの src を指す
            gleamNix = import "${monorepoSrc}/glanty_agent/gleam.nix";
            # wrapper が使う erl を明示して、下の telegram wrapper と揃える
            erlang = pkgs.beamPackages.erlang;
            gleam = pkgs.gleam.bin.latest;
            # Telegram フロントエンド。glanty-agent の wrapper は CLI の main 固定なので別に用意する。
            # main が戻ったら (設定エラーなど) 非 0 で終わり、systemd に再起動/失敗を見せる。
            # glanty_agent/bot は Telegram と、定期タスクを同じ VM で動かすタスクサーバーを起動する。
            #
            # +MMmcs 0: 解放した大きなセグメント (履歴の読み込みで膨らんだヒープなど) を
            # 再利用のために取っておかず、すぐ OS に返す。既定では 26MB の履歴を一度読むと
            # 約 60MB が RSS に残り続けていた。常駐プロセスで mmap の回数が多少増えても困らない。
            #
            # glanty-agent は、GLANTY_TASK が立っていてタスクサーバーのソケットがあれば、
            # 実行をそこへ渡す (glanty-task-client.py)。渡せなかったとき (終了コード 75) と
            # それ以外の起動は、従来どおり自分で VM を立てる (.glanty-agent-cold)。
            postInstall = ''
              makeWrapper ${pkgs.beamPackages.erlang}/bin/erl $out/bin/glanty-telegram --add-flags \
                "+MMmcs 0 -pa $out/lib/*/ebin -noshell -eval \"application:ensure_all_started(glanty_agent), glanty_agent@bot:main(), halt(1).\""
              mv $out/bin/glanty-agent $out/bin/.glanty-agent-cold
              cat > $out/bin/glanty-agent <<EOF
              #!${pkgs.bash}/bin/bash
              if [ -n "\''${GLANTY_TASK:-}" ] && [ -z "\''${GLANTY_WATCH:-}" ] && [ \$# -eq 0 ]; then
                socket=\''${GLANTY_TASK_SOCKET:-\''${XDG_RUNTIME_DIR:-/run/user/\$(${pkgs.coreutils}/bin/id -u)}/glanty-tasks.sock}
                if [ -S "\$socket" ]; then
                  ${pkgs.python3Minimal}/bin/python3 -I ${./nix/glanty-task-client.py} "\$socket"
                  status=\$?
                  [ \$status -ne 75 ] && exit \$status
                fi
              fi
              exec $out/bin/.glanty-agent-cold "\$@"
              EOF
              chmod +x $out/bin/glanty-agent
            '';
          };

          erlangPackages = with pkgs.beamMinimal28Packages; [
            erlang
            rebar3

            # elixir_1_19
          ];

          gleamPackages = with pkgs; [
            gleam2nix
            gleam.bin.latest
          ];
        in
        {
          _module.args.pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [
              inputs.gleam-overlay.overlays.default
              inputs.gleam2nix.overlays.default
              inputs.fenix.overlays.default
            ];
            config = { };
          };

          treefmt = {
            projectRootFile = "flake.nix";
            programs = {
              nixfmt.enable = true;
            };

            settings.formatter = { };
          };

          pre-commit = {
            check.enable = true;
            settings = {
              hooks = {
                treefmt.enable = true;
                gitleaks = {
                  enable = true;
                  entry = "${pkgs.gitleaks}/bin/gitleaks protect --staged";
                  language = "system";
                };
                gitlint.enable = true;
              };
            };
          };

          process-compose."default-service" = {
            imports = [
              inputs.services-flake.processComposeModules.default
            ];

            services = {
              # redis."r1" = {
              #   enable = true;
              # };
            };
          };

          devShells.default = pkgs.mkShell {
            # To start the service, please run: nix run .#default-service
            inputsFrom = [
              config.process-compose."default-service".services.outputs.devShell
            ];

            packages =
              with pkgs;
              [
                nixd
                adrs
              ]
              ++ erlangPackages
              ++ gleamPackages;
          };

          packages.default = app;

          # Boots a VM, so it only exists where one can run.
          checks = pkgs.lib.optionalAttrs (system == "x86_64-linux") {
            glanty-tasks = import ./nix/tests/glanty-tasks.nix {
              inherit pkgs;
              module = self.nixosModules.glanty-tasks;
            };
          };
        };
    };
}
