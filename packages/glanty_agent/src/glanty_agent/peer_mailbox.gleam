//// How envelopes travel between agents running in one Erlang VM, and what an
//// agent remembers about the requests it has made.
////
//// Each agent is an Erlang process with a name. `send` addresses an envelope
//// to a name, so the sender needs no pid and survives the receiver being
//// restarted: a process that takes over the name receives what is sent next.
//// This is the one implementation of "a way to deliver an envelope to an
//// agent". Nothing outside this module touches Erlang's messaging, so a mailbox
//// that crosses machines replaces this file and not its callers.
////
//// Delivery is at most once. An envelope sent to an agent that is not running
//// is refused at once, and one that arrives just before the agent dies is
//// lost; the sender finds out when its timeout fires. That is deliberate, and
//// the alternative — a queue that outlives the agent — would answer questions
//// nobody is waiting for any more.
////
//// Erlang only, because processes are.

@target(erlang)
import glanty_agent/peer.{type Envelope, type Pending}

@target(erlang)
import gleam/erlang/process.{type Name, type Subject}

@target(erlang)
import gleam/list

@target(erlang)
import gleam/option.{type Option, None, Some}

@target(erlang)
import gleam/result

@target(erlang)
/// The mailbox of every agent in a room, by agent name.
///
/// Built once, before any agent starts, and handed to all of them: a name is an
/// Erlang atom, and atoms are never freed, so they are made up front and not
/// per message.
pub type Directory {
  Directory(entries: List(#(String, Name(Envelope))))
}

@target(erlang)
/// A directory with a mailbox for each name.
pub fn directory(names: List(String)) -> Directory {
  Directory(
    list.map(names, fn(name) {
      #(name, process.new_name("glanty_peer_" <> name))
    }),
  )
}

@target(erlang)
/// Every agent in the room.
pub fn names(directory: Directory) -> List(String) {
  list.map(directory.entries, fn(entry) { entry.0 })
}

@target(erlang)
/// Take the name `agent` for the calling process, so that envelopes sent to it
/// arrive here.
///
/// Fails if another process holds the name, which is a previous incarnation
/// that has not finished dying; the caller should wait and try again.
pub fn register(directory: Directory, agent: String) -> Result(Nil, String) {
  use name <- result.try(lookup(directory, agent))
  process.register(process.self(), name)
  |> result.replace_error("the name " <> agent <> " is already in use")
}

@target(erlang)
/// The subject an agent receives its envelopes on. Only the process that
/// registered the name can receive from it.
pub fn inbox(
  directory: Directory,
  agent: String,
) -> Result(Subject(Envelope), String) {
  lookup(directory, agent) |> result.map(process.named_subject)
}

@target(erlang)
/// Deliver an envelope to the agent it names.
///
/// Fails when that agent is not in the room or is not running right now. It
/// does not wait for the agent to read it.
pub fn send(directory: Directory, envelope: Envelope) -> Result(Nil, String) {
  use name <- result.try(
    lookup(directory, envelope.to)
    |> result.replace_error("there is no agent called " <> envelope.to),
  )
  case process.named(name) {
    Ok(_) -> {
      process.send(process.named_subject(name), envelope)
      Ok(Nil)
    }
    Error(Nil) -> Error(envelope.to <> " is not running")
  }
}

@target(erlang)
fn lookup(
  directory: Directory,
  agent: String,
) -> Result(Name(Envelope), String) {
  list.key_find(directory.entries, agent)
  |> result.replace_error("there is no agent called " <> agent)
}

// ---------------------------------------------------------------------------
// What an agent remembers
// ---------------------------------------------------------------------------

@target(erlang)
type Table(value)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_new")
fn table_new() -> Table(value)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_put")
fn table_put(table: Table(value), key: String, value: value) -> Nil

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_get")
fn table_get(table: Table(value), key: String) -> Result(value, Nil)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_take")
fn table_take(table: Table(value), key: String) -> Result(value, Nil)

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_values")
fn table_values(table: Table(value)) -> List(value)

@target(erlang)
/// Milliseconds on a clock that never goes backwards. Only differences between
/// two readings mean anything.
@external(erlang, "glanty_agent_ffi", "now_ms")
pub fn now() -> Int

@target(erlang)
/// A string no other call has returned, for naming requests and chains.
@external(erlang, "glanty_agent_ffi", "unique_id")
pub fn unique() -> String

@target(erlang)
/// One agent's open requests and blocked chains.
///
/// It lives and dies with the process that made it, and it is safe to use from
/// any process: a tool may run somewhere else than the agent that owns it.
pub opaque type Ledger {
  Ledger(open: Table(Pending), blocked: Table(Int))
}

@target(erlang)
pub fn new_ledger() -> Ledger {
  Ledger(open: table_new(), blocked: table_new())
}

@target(erlang)
/// Record a request that was sent and is waiting for an answer.
pub fn expect(ledger: Ledger, pending: Pending) -> Nil {
  table_put(ledger.open, pending.id, pending)
}

@target(erlang)
/// Forget a request, returning it. The first caller gets it and every later
/// one gets `Error(Nil)`, which is how a duplicate answer, or an answer that
/// came after the timeout, is told from the real one.
pub fn settle(ledger: Ledger, id: String) -> Result(Pending, Nil) {
  table_take(ledger.open, id)
}

@target(erlang)
/// Take one request whose deadline has passed, if there is one.
pub fn next_expired(ledger: Ledger, now: Int) -> Option(Pending) {
  table_values(ledger.open)
  |> list.filter(fn(pending) { pending.deadline <= now })
  |> list.find_map(fn(pending) { settle(ledger, pending.id) })
  |> option.from_result
}

@target(erlang)
/// Whether a request that came from `ask` is still open, so that the answer to
/// `ask` should wait for it.
pub fn holding(ledger: Ledger, ask: String) -> Bool {
  table_values(ledger.open)
  |> list.any(fn(pending) {
    case pending.origin {
      peer.Answering(id, ..) -> id == ask
      _ -> False
    }
  })
}

@target(erlang)
/// Block a chain until `until`.
pub fn block(ledger: Ledger, chain: String, until: Int) -> Nil {
  table_put(ledger.blocked, chain, until)
}

@target(erlang)
/// When a chain's cooldown ends, or `None` if it has none running.
pub fn blocked_until(ledger: Ledger, chain: String, now: Int) -> Option(Int) {
  case table_get(ledger.blocked, chain) {
    Ok(until) if until > now -> Some(until)
    _ -> None
  }
}
