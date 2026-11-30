# Hand a scheduled run to the task server in the resident glanty VM and relay
# what it writes. See packages/glanty_agent/src/glanty_agent/task_server.gleam.
#
# Exit 75 means the server did not take the run (it was not there, or it
# refused): the launcher then runs the task itself. Any other status is the
# run's own. The connection stays open for the whole run; when this process is
# killed (systemd's timeout), the server sees it close and kills the run.
import json
import os
import socket
import sys

REFUSED = 75


def main():
    path = sys.argv[1]
    request = {"env": dict(os.environ), "cwd": os.getcwd(), "args": []}
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        connection.connect(path)
        connection.sendall((json.dumps(request) + "\n").encode())
    except OSError:
        return REFUSED
    for raw in connection.makefile("rb"):
        message = json.loads(raw)
        if "o" in message:
            sys.stdout.write(message["o"] + "\n")
            sys.stdout.flush()
        elif "e" in message:
            sys.stderr.write(message["e"] + "\n")
            sys.stderr.flush()
        elif "x" in message:
            return int(message["x"])
    sys.stderr.write("glanty: the task server closed the connection mid-run\n")
    return 1


sys.exit(main())
