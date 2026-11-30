# Scheduled glanty runs as systemd timers.
#
#   services.glanty.tasks.morning-brief = {
#     at = "08:00";
#     prompt = "Check today's schedule and deadlines and summarize them briefly.";
#   };
#
# Each task becomes `glanty-task-<name>.service` (oneshot) and a timer with the
# same name. A run is `glanty-agent` started with GLANTY_TASK set, so it prints
# only the answer on stdout (journald keeps it), exits non-zero on failure, and
# leaves the interactive `main` conversation alone. See
# packages/glanty_agent/README.md for the decisions behind the defaults.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    mkOption
    mkIf
    types
    mapAttrs'
    nameValuePair
    filterAttrs
    optional
    optionalString
    ;

  cfg = config.services.glanty;

  nameType = types.strMatching "[a-zA-Z0-9_-]+";

  taskModule =
    { name, config, ... }:
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Whether this task is scheduled.";
        };

        at = mkOption {
          type = types.str;
          example = "Sun 20:00";
          description = ''
            A systemd calendar expression (see `systemd.time(7)`), such as
            `08:00`, `Sun 20:00` or `*-*-01 09:00`. It is read in the task's
            `timezone`, or in the host's time zone when that is null.
          '';
        };

        timezone = mkOption {
          type = types.nullOr types.str;
          default = cfg.timezone;
          defaultText = lib.literalExpression "config.services.glanty.timezone";
          example = "Asia/Tokyo";
          description = ''
            An IANA time zone appended to `at`. Null leaves `at` in the time
            zone of the machine.
          '';
        };

        prompt = mkOption {
          type = types.lines;
          description = "What to ask the agent. It reaches the agent as GLANTY_PROMPT.";
        };

        keepHistory = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Keep one conversation for this task across runs, in
            `/var/lib/glanty/<name>/history`. When false every run starts from
            an empty conversation and nothing is stored.
          '';
        };

        notify = mkOption {
          type = types.enum [
            "never"
            "failure"
            "always"
          ];
          default = cfg.notify;
          defaultText = lib.literalExpression "config.services.glanty.notify";
          description = ''
            Telegram notification. `failure` sends a message when the unit
            fails for any reason (including a crash or a timeout), `always`
            also sends the answer of a run that succeeded. Needs
            GLANTY_TELEGRAM_TOKEN and GLANTY_TELEGRAM_ALLOWED_USERS in the
            environment file.
          '';
        };

        timeout = mkOption {
          type = types.str;
          default = cfg.timeout;
          defaultText = lib.literalExpression "config.services.glanty.timeout";
          example = "10min";
          description = ''
            `TimeoutStartSec` of the run. A run that outlives it is killed and
            counts as failed, so a hung model call cannot hold back the next
            scheduled run.
          '';
        };

        environment = mkOption {
          type = types.attrsOf types.str;
          default = { };
          example = {
            GLANTY_MODEL = "opencode-go/deepseek-v4.1-flash";
          };
          description = "Extra environment variables for the run. Not for secrets.";
        };

        environmentFiles = mkOption {
          type = types.listOf types.path;
          default = [ ];
          description = "Extra environment files for this task, read after the shared one.";
        };

        path = mkOption {
          type = types.listOf types.package;
          default = [ ];
          description = "Packages on PATH for the tools the agent runs, in addition to the shared ones.";
        };
      };
    };

  unitName = name: "glanty-task-${name}";

  stateDirectory = name: "/var/lib/glanty/${name}";

  tasks = filterAttrs (_: task: task.enable) cfg.tasks;

  scheduleOf = task: task.at + optionalString (task.timezone != null) " ${task.timezone}";

  # The prompt goes through a file instead of `Environment=`, where quoting and
  # `%` specifiers would mangle it.
  runnerOf =
    name: task:
    pkgs.writeShellScript "${unitName name}-run" ''
      GLANTY_PROMPT="$(cat ${pkgs.writeText "${unitName name}-prompt" task.prompt})"
      export GLANTY_PROMPT
      exec ${cfg.package}/bin/glanty-agent
    '';

  serviceOf =
    name: task:
    nameValuePair (unitName name) {
      description = "glanty task ${name}";
      path = cfg.path ++ task.path;
      environment = {
        GLANTY_TASK = name;
        GLANTY_EPHEMERAL = if task.keepHistory then "0" else "1";
        GLANTY_HISTORY_DIR = "${stateDirectory name}/history";
        # A failure is reported by the OnFailure hook below, which also covers
        # crashes and timeouts the agent cannot report itself, so the agent
        # only has to send the answer.
        GLANTY_NOTIFY = if task.notify == "always" then "result" else "off";
      }
      // task.environment;
      unitConfig = {
        OnFailure = optional (task.notify != "never") "glanty-task-failed@${name}.service";
      };
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        EnvironmentFile = cfg.environmentFiles ++ task.environmentFiles;
        StateDirectory = "glanty/${name}";
        WorkingDirectory = stateDirectory name;
        TimeoutStartSec = task.timeout;
        ExecStart = runnerOf name task;
      }
      // lib.optionalAttrs (cfg.group != null) { Group = cfg.group; };
    };

  timerOf =
    name: task:
    nameValuePair (unitName name) {
      description = "glanty task ${name}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = scheduleOf task;
        # A run missed while the machine was off happens once at boot.
        Persistent = true;
      };
    };

  failureNotifier = pkgs.writeShellScript "glanty-task-failed" ''
    set -u
    name="$1"
    chat="''${GLANTY_NOTIFY_CHAT:-''${GLANTY_TELEGRAM_ALLOWED_USERS:-}}"
    chat="''${chat%%,*}"
    if [ -z "''${GLANTY_TELEGRAM_TOKEN:-}" ] || [ -z "$chat" ]; then
      echo "glanty task $name failed, but GLANTY_TELEGRAM_TOKEN or the chat is not set" >&2
      exit 0
    fi
    tail="$(${pkgs.systemd}/bin/journalctl -u "${unitName "$name"}.service" -n 6 --no-pager -o cat 2>/dev/null | tail -c 1500)"
    text="glanty task $name failed (''${MONITOR_SERVICE_RESULT:-unknown}, status ''${MONITOR_EXIT_STATUS:-?})
    $tail"
    ${pkgs.curl}/bin/curl -fsS --max-time 20 \
      "''${GLANTY_TELEGRAM_API_BASE:-https://api.telegram.org}/bot$GLANTY_TELEGRAM_TOKEN/sendMessage" \
      --data-urlencode "chat_id=$chat" \
      --data-urlencode "text=$text" >/dev/null
  '';
in
{
  options.services.glanty = {
    package = mkOption {
      type = types.package;
      description = "The glanty-agent package.";
    };

    user = mkOption {
      type = types.str;
      description = ''
        The user the agent runs as. The agent runs shell commands, so this is
        the account whose files and credentials it can reach.
      '';
    };

    group = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The group the agent runs as. Null is the user's primary group.";
    };

    environmentFiles = mkOption {
      type = types.listOf types.path;
      default = [ ];
      example = [ "/run/secrets/glanty-env" ];
      description = ''
        Files of `NAME=value` lines read by every task and by the failure
        notifier: OPENAI_API_KEY, GLANTY_TELEGRAM_TOKEN and
        GLANTY_TELEGRAM_ALLOWED_USERS. Give them as strings so they are not
        copied into the Nix store. How they get there (sops-nix, agenix, a
        file you put there) is up to you.
      '';
    };

    timezone = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "Asia/Tokyo";
      description = "The default time zone of `at`. Null is the time zone of the machine.";
    };

    notify = mkOption {
      type = types.enum [
        "never"
        "failure"
        "always"
      ];
      default = "never";
      description = "The default of each task's `notify`.";
    };

    timeout = mkOption {
      type = types.str;
      default = "30min";
      description = "The default of each task's `timeout`.";
    };

    path = mkOption {
      type = types.listOf types.package;
      default = [ ];
      description = "Packages on PATH for every task.";
    };

    tasks = mkOption {
      type = types.attrsOf (types.submodule taskModule);
      default = { };
      description = "Scheduled runs, by name.";
      example = lib.literalExpression ''
        {
          morning-brief = {
            at = "08:00";
            prompt = "Check today's schedule and deadlines and summarize them briefly.";
            notify = "always";
          };
        }
      '';
    };
  };

  config = mkIf (cfg.tasks != { }) {
    assertions = lib.mapAttrsToList (name: _: {
      assertion = builtins.match "[a-zA-Z0-9_-]+" name != null;
      message = "services.glanty.tasks.${name}: a task name may contain only letters, digits, - and _";
    }) cfg.tasks;

    systemd.services = lib.mapAttrs' serviceOf tasks // {
      "glanty-task-failed@" = {
        description = "Tell Telegram that glanty task %i failed";
        serviceConfig = {
          Type = "oneshot";
          EnvironmentFile = map (file: "-" + toString file) cfg.environmentFiles;
          ExecStart = "${failureNotifier} %i";
        };
      };
    };

    systemd.timers = mapAttrs' timerOf tasks;
  };
}
