# Boots a VM with the module and drives it: the timer is installed, a run
# prints its answer to the journal, keeps its history in its own directory, and
# a failing run reaches a (fake) Telegram through the OnFailure hook.
#
# The agent is a stand-in script. It checks what the module hands to the real
# one (environment, working directory, prompt); the real agent is exercised by
# the Gleam tests and the fake-LLM run described in packages/glanty_agent/README.md.
{ pkgs, module }:
let
  agent = pkgs.writeShellScriptBin "glanty-agent" ''
    echo "task=$GLANTY_TASK ephemeral=$GLANTY_EPHEMERAL notify=$GLANTY_NOTIFY cwd=$PWD key=$OPENAI_API_KEY"
    echo "prompt: $GLANTY_PROMPT"
    case "$GLANTY_PROMPT" in
      *FAIL*) echo "boom" >&2; exit 1 ;;
    esac
    mkdir -p "$GLANTY_HISTORY_DIR"
    echo seen >> "$GLANTY_HISTORY_DIR/ran"
  '';

  telegram = pkgs.writeText "fake-telegram.py" ''
    import http.server

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            with open("/tmp/telegram.log", "ab") as log:
                log.write(self.path.encode() + b" " + body + b"\n")
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"ok":true}')

    http.server.HTTPServer(("127.0.0.1", 8081), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "glanty-tasks";

  nodes.machine =
    { ... }:
    {
      imports = [ module ];

      users.users.glanty = {
        isSystemUser = true;
        group = "glanty";
      };
      users.groups.glanty = { };

      environment.etc."glanty.env".text = ''
        OPENAI_API_KEY=secret-from-file
        GLANTY_TELEGRAM_TOKEN=123:abc
        GLANTY_TELEGRAM_ALLOWED_USERS=4242,7
        GLANTY_TELEGRAM_API_BASE=http://127.0.0.1:8081
      '';

      systemd.services.fake-telegram = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python ${telegram}";
      };

      services.glanty = {
        package = agent;
        user = "glanty";
        group = "glanty";
        environmentFiles = [ "/etc/glanty.env" ];
        timezone = "Asia/Tokyo";
        tasks = {
          brief = {
            at = "08:00";
            prompt = ''say "hi" 100% $HOME'';
            keepHistory = true;
          };
          broken = {
            at = "*-*-* 09:30";
            prompt = "FAIL on purpose";
            notify = "failure";
          };
        };
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("fake-telegram.service")

    with subtest("timers are installed, persistent, in the task time zone"):
        timer = machine.succeed("systemctl cat glanty-task-brief.timer")
        assert "OnCalendar=08:00 Asia/Tokyo" in timer, timer
        assert "Persistent=true" in timer, timer
        machine.succeed("systemctl list-timers --all | grep glanty-task-brief")
        machine.succeed("systemctl list-timers --all | grep glanty-task-broken")

    with subtest("a run prints its answer to the journal with the secrets and the prompt intact"):
        machine.succeed("systemctl start glanty-task-brief.service")
        out = machine.succeed("journalctl -u glanty-task-brief.service -o cat --no-pager")
        assert "task=brief ephemeral=0 notify=off cwd=/var/lib/glanty/brief key=secret-from-file" in out, out
        assert 'prompt: say "hi" 100% $HOME' in out, out
        machine.succeed("test -f /var/lib/glanty/brief/history/ran")
        machine.succeed("stat -c %U /var/lib/glanty/brief | grep glanty")

    with subtest("a failing run fails the unit and the hook tells telegram"):
        machine.fail("systemctl start glanty-task-broken.service")
        machine.wait_until_succeeds("grep -q 'failed' /tmp/telegram.log")
        sent = machine.succeed("cat /tmp/telegram.log")
        assert "/bot123:abc/sendMessage" in sent, sent
        assert "chat_id=4242" in sent, sent
        assert "glanty+task+broken+failed" in sent, sent
        assert "boom" in sent, sent
  '';
}
