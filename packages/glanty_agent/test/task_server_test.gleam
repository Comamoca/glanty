import glanty_agent/task_server.{Request}
import gleam/dict

fn request(environment: List(#(String, String))) -> task_server.Request {
  Request(
    environment: dict.from_list(environment),
    directory: "/work",
    arguments: [],
  )
}

fn own(name: String) -> String {
  case name {
    "GLANTY_SHELL_WRAPPER" -> "/bin/sandbox-sh"
    "HOME" -> "/home/me"
    _ -> ""
  }
}

pub fn a_request_line_parses_test() {
  let assert Ok(parsed) =
    task_server.parse(
      "{\"env\":{\"GLANTY_TASK\":\"t\"},\"cwd\":\"/work\",\"args\":[]}",
    )
  assert parsed == request([#("GLANTY_TASK", "t")])
  assert task_server.lookup(parsed)("GLANTY_TASK") == "t"
  assert task_server.lookup(parsed)("UNSET") == ""
}

pub fn a_line_that_is_not_a_request_is_an_error_test() {
  let assert Error(_) = task_server.parse("{\"env\":[]}")
}

pub fn a_run_that_agrees_with_this_vm_is_admitted_test() {
  let agreeing =
    request([
      #("GLANTY_SHELL_WRAPPER", "/bin/sandbox-sh"),
      #("HOME", "/home/me"),
      // Variables read from the request itself may differ freely.
      #("OPENAI_MODEL", "another-model"),
      #("PATH", "/somewhere/else"),
    ])
  assert task_server.admissible(agreeing, "/work", own) == Ok(Nil)
}

pub fn a_variable_read_from_the_vm_must_agree_test() {
  let differing =
    request([#("GLANTY_SHELL_WRAPPER", "/bin/other"), #("HOME", "/home/me")])
  let assert Error(reason) = task_server.admissible(differing, "/work", own)
  assert reason == "these differ: GLANTY_SHELL_WRAPPER"
}

pub fn a_run_elsewhere_or_with_arguments_or_a_watch_is_refused_test() {
  let agreeing =
    request([
      #("GLANTY_SHELL_WRAPPER", "/bin/sandbox-sh"),
      #("HOME", "/home/me"),
    ])
  let assert Error(_) = task_server.admissible(agreeing, "/elsewhere", own)
  let assert Error(_) =
    task_server.admissible(
      Request(..agreeing, arguments: ["a prompt"]),
      "/work",
      own,
    )
  let watching =
    request([
      #("GLANTY_SHELL_WRAPPER", "/bin/sandbox-sh"),
      #("HOME", "/home/me"),
      #("GLANTY_WATCH", "1"),
    ])
  let assert Error(_) = task_server.admissible(watching, "/work", own)
}

pub fn the_socket_is_where_the_launcher_looks_test() {
  let none = fn(_name) { "" }
  assert task_server.socket_path(none, "1000")
    == "/run/user/1000/glanty-tasks.sock"
  let runtime = fn(name) {
    case name {
      "XDG_RUNTIME_DIR" -> "/run/user/7"
      _ -> ""
    }
  }
  assert task_server.socket_path(runtime, "1000")
    == "/run/user/7/glanty-tasks.sock"
  let given = fn(name) {
    case name {
      "GLANTY_TASK_SOCKET" -> "/tmp/s"
      _ -> "/x"
    }
  }
  assert task_server.socket_path(given, "1000") == "/tmp/s"
}
