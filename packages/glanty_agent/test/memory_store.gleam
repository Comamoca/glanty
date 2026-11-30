//// A history store for tests that any process can use.
////
//// Turns run in processes of their own and the keeper reads and writes the
//// store from another, so a store built on the test process's mailbox would
//// fail there. This one is a process holding the session, and it remembers
//// every session it was asked to save, in order.

@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/history
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/list

@target(erlang)
pub opaque type Memory {
  Memory(subject: Subject(Request))
}

@target(erlang)
type Request {
  Load(reply: Subject(core.Session))
  Save(session: core.Session, reply: Subject(Nil))
  Saves(reply: Subject(List(core.Session)))
}

@target(erlang)
/// A store holding `session`.
pub fn holding(session: core.Session) -> Memory {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    serve(subject, session, [])
  })
  let assert Ok(subject) = process.receive(ready, 1000)
  Memory(subject)
}

@target(erlang)
pub fn new() -> Memory {
  holding(core.Session([], []))
}

@target(erlang)
pub fn store(memory: Memory) -> history.HistoryStore {
  history.whole(
    load: fn() { Ok(process.call(memory.subject, 1000, Load)) },
    save: fn(session) {
      process.call(memory.subject, 1000, Save(session, _))
      Ok(Nil)
    },
  )
}

@target(erlang)
/// What is stored now.
pub fn current(memory: Memory) -> core.Session {
  process.call(memory.subject, 1000, Load)
}

@target(erlang)
/// Every session saved, oldest first.
pub fn saves(memory: Memory) -> List(core.Session) {
  process.call(memory.subject, 1000, Saves)
}

@target(erlang)
fn serve(
  subject: Subject(Request),
  session: core.Session,
  saved: List(core.Session),
) -> Nil {
  case process.receive_forever(subject) {
    Load(reply) -> {
      process.send(reply, session)
      serve(subject, session, saved)
    }
    Save(session, reply) -> {
      process.send(reply, Nil)
      serve(subject, session, [session, ..saved])
    }
    Saves(reply) -> {
      process.send(reply, list.reverse(saved))
      serve(subject, session, saved)
    }
  }
}
