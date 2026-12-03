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

      # Build on the host and only ship the closure to orangepi5.
      # hostname resolves as a Host entry in ~/.ssh/config.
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
          # Swapping the profile alone leaves the running glanty-telegram on the old binary,
          # so restart it on activate (coma can run sudo -n).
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
            # test/ needs dev dependencies (gleeunit), and build/ is not needed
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
            # Reading gleam.nix from the filtered store path makes path dependencies
            # (../glanty etc.) point at the filtered src as well
            gleamNix = import "${monorepoSrc}/glanty_agent/gleam.nix";
            # Pin the erl the wrapper uses so it matches the telegram wrapper below
            erlang = pkgs.beamPackages.erlang;
            gleam = pkgs.gleam.bin.latest;
            # Telegram frontend. The glanty-agent wrapper is fixed to the CLI main, so this gets its own.
            # If main returns (config error etc.) it exits non-zero so systemd sees a restart/failure.
            # glanty_agent/bot starts Telegram plus a task server that runs scheduled tasks in the same VM.
            #
            # +MMmcs 0: return freed large segments (e.g. heap grown while loading history) to the
            # OS right away instead of caching them for reuse. By default, reading a 26MB history
            # once left about 60MB stuck in RSS. A few extra mmaps don't matter for a resident process.
            #
            # When GLANTY_TASK is set and the task server socket exists, glanty-agent hands the run
            # over to it (glanty-task-client.py). If the handoff fails (exit code 75), or in any
            # other case, it starts its own VM as before (.glanty-agent-cold).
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
