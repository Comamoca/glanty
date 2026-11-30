//// The terminal frontend: stdin in, stdout out, streamed.
////
//// This is the reference implementation of `glanty_agent/frontend`, and the
//// shortest one — the terminal is the platform the agent was written against,
//// so nothing here has to work around a missing capability.
////
//// Two frontends live here because a terminal has two modes: `interactive`
//// reads until the user leaves, and `once` answers a single question given on
//// the command line and closes. They differ only in `receive`, which is the
//// point of putting input behind a type.

import glanty_agent/frontend.{
  type Conversation, type Frontend, type Poll, Closed, Conversation, Frontend,
  Note, Problem, Received, Streamed, Waiting,
}
import glanty_llm/host
import gleam/io
import gleam/string

/// The terminal is one conversation, so its id is fixed and its history is the
/// same file the CLI has always used.
pub const conversation =
  Conversation(id: "main", label: "cli", thread: 0, reply_to: 0, route: "")

/// Read lines until the user types `/exit` or closes stdin.
pub fn interactive() -> Frontend(Nil) {
  Frontend(
    name: "cli",
    receive: fn(state) { #(state, read()) },
    reply: streamed(),
    notify: notify,
  )
}

/// Ask one question and close. The state is the queue of inputs still to hand
/// over, which is `[question]` at the start.
pub fn once() -> Frontend(List(String)) {
  Frontend(
    name: "cli",
    receive: fn(queue) {
      case queue {
        [] -> #([], Closed)
        [question, ..rest] -> {
          // Echo it: in one-shot mode the question is on the command line, not
          // on the screen above the answer.
          io.println("> " <> question)
          #(
            rest,
            Received(frontend.incoming(conversation, frontend.body_of(question))),
          )
        }
      }
    },
    reply: streamed(),
    notify: notify,
  )
}

fn read() -> Poll {
  io.print("you> ")
  case string.trim(host.read_line()) {
    // The FFI reports end of input as a NUL, which is not a line a user can
    // type.
    "\u{0}" -> Closed
    "/exit" | "/quit" -> Closed
    // A blank line is not input; ask again rather than sending it to a model.
    "" -> Waiting
    line -> Received(frontend.incoming(conversation, frontend.body_of(line)))
  }
}

fn streamed() -> frontend.Reply {
  Streamed(
    open: fn(_conversation) { io.print("agent> ") },
    delta: fn(_conversation, piece) { io.print(piece) },
    close: fn(_conversation) { io.println("") },
  )
}

fn notify(_conversation: Conversation, notice: frontend.Notice) -> Nil {
  case notice {
    Problem(reason) -> io.println("error> " <> reason)
    Note(text) -> io.println(text)
  }
}
