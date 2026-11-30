//// One conversation's history, written by one process.
////
//// Turns of one conversation run side by side, so their writes have to be put
//// in an order, and that order has to be the one their inputs arrived in.
//// Every read and write of a conversation's stored history goes through its
//// keeper, which handles one request at a time. The serving loop asks the
//// keeper for a turn's starting history before it starts the turn, and a turn
//// hands back only the messages it produced, which the keeper appends with
//// `history.append`. Nothing ever saves a whole session it read earlier, so
//// no turn can erase another's work.
////
//// What the keeper remembers besides the file is a `Ledger`, and every rule
//// about it is a pure function here:
////
//// - `/new` starts a new epoch. A turn that started in an older epoch belongs
////   to a conversation that no longer exists, so what it produced is dropped
////   rather than appended to the fresh one. The user still saw its answer.
//// - `/continue` resumes the last turn that stopped with tool results the
////   model has not answered, even when other turns have appended since. It
////   starts from the history as it was right after that turn, so the model
////   picks up where it stopped, and it appends at the end like any turn.
////
//// On JavaScript the loop is serial, so a keeper is the store itself and the
//// ledger is read off the stored history each time.

import glanty/core
import glanty_agent/history.{type HistoryStore}
@target(erlang)
import glanty_agent/telemetry
import gleam/bool
@target(erlang)
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What a keeper remembers about its conversation that the file does not say.
pub type Ledger {
  Ledger(
    /// Raised by `/new`. Turns carry the epoch they started in.
    epoch: Int,
    /// How long the stored history was right after the last turn that
    /// stopped with unanswered tool results, which is what `/continue`
    /// resumes. `None` when there is nothing to resume.
    unfinished: Option(Int),
  )
}

/// The history a turn starts from, and the epoch it started in.
pub type Start {
  Start(session: core.Session, epoch: Int)
}

/// What happened to the messages a turn produced.
pub type Kept {
  /// They are at the end of the stored history.
  Appended
  /// `/new` came after the turn started; the fresh conversation does not get
  /// them.
  Dropped
}

/// The ledger of a conversation nobody has touched since it was loaded: the
/// first epoch, and resumable when the history ends in tool results, which is
/// how a turn that hit the limit before a restart is still continued.
pub fn ledger_of(stored: core.Session) -> Ledger {
  Ledger(epoch: 0, unfinished: case unfinished(stored.messages) {
    True -> Some(list.length(stored.messages))
    False -> None
  })
}

/// Whether messages end with tool results the model has not answered: a turn
/// that stopped at the turn limit, which `/continue` picks up.
pub fn unfinished(messages: List(core.Message)) -> Bool {
  case list.last(messages) {
    Ok(core.ToolResultMessage(..)) -> True
    _ -> False
  }
}

/// Where a new turn starts: everything stored.
pub fn begin(ledger: Ledger, stored: core.Session) -> Start {
  Start(session: stored, epoch: ledger.epoch)
}

/// Where `/continue` starts: the stored history up to the end of the turn it
/// resumes, with the summaries that cut inside it.
pub fn resume(ledger: Ledger, stored: core.Session) -> Result(Start, Nil) {
  case ledger.unfinished {
    Some(at) ->
      case at <= list.length(stored.messages) {
        False -> Error(Nil)
        True ->
          Ok(Start(
            session: core.Session(
              messages: list.take(stored.messages, at),
              compactions: list.filter(stored.compactions, fn(entry) {
                entry.first_kept_index < at
              }),
            ),
            epoch: ledger.epoch,
          ))
      }
    None -> Error(Nil)
  }
}

/// What to append for a turn that finished, or `Error(Nil)` when `/new` has
/// come since it started.
pub fn admit(
  ledger: Ledger,
  start: Start,
  messages: List(core.Message),
  compactions: List(core.CompactionEntry),
) -> Result(history.Addition, Nil) {
  use <- bool.guard(when: start.epoch != ledger.epoch, return: Error(Nil))
  Ok(history.Addition(
    base: list.length(start.session.messages),
    messages: messages,
    compactions: compactions,
  ))
}

/// The ledger once a turn's messages are stored and the history is `length`
/// long.
///
/// A turn that stopped unfinished becomes the one `/continue` resumes. A turn
/// that started after the unfinished one was stored, which includes the
/// continuation itself, means the user has moved on, and there is nothing
/// left to resume. A turn that ran alongside it changes nothing.
pub fn appended(
  ledger: Ledger,
  start: Start,
  messages: List(core.Message),
  length: Int,
) -> Ledger {
  case unfinished(messages), ledger.unfinished {
    True, _ -> Ledger(..ledger, unfinished: Some(length))
    False, Some(at) ->
      case list.length(start.session.messages) >= at {
        True -> Ledger(..ledger, unfinished: None)
        False -> ledger
      }
    False, None -> ledger
  }
}

/// The ledger after `/new`.
pub fn reset(ledger: Ledger) -> Ledger {
  Ledger(epoch: ledger.epoch + 1, unfinished: None)
}

/// `stored` with every message before the latest cut emptied of its text: the
/// part of the conversation the keeper holds and hands to turns. See
/// `history.hollow`, which a store's `recent` reads directly.
pub fn hollow(stored: core.Session) -> core.Session {
  history.hollow(stored)
}

// ---------------------------------------------------------------------------
// The keeper
// ---------------------------------------------------------------------------

@target(erlang)
pub opaque type Keeper {
  Keeper(subject: Subject(Request))
}

@target(javascript)
pub opaque type Keeper {
  Keeper(store: HistoryStore)
}

@target(erlang)
type Request {
  Begin(reply: Subject(Result(Start, String)))
  Resume(reply: Subject(Result(Result(Start, Nil), String)))
  Journal(reply: Subject(Option(history.Journal)))
  Finish(
    start: Start,
    messages: List(core.Message),
    compactions: List(core.CompactionEntry),
    journal: Option(history.Journal),
    reply: Subject(Result(Kept, String)),
  )
  Reset(reply: Subject(Result(Nil, String)))
  Overhear(text: String, reply: Subject(Result(Nil, String)))
  Stop
}

@target(erlang)
/// Start the keeper of the conversation `store` holds, linked to the caller:
/// it goes when the serving loop does.
pub fn start(store: HistoryStore) -> Keeper {
  start_named(store, "")
}

@target(erlang)
/// `start`, with the keeper named `keeper <name>` in `/metrics` and the
/// `vm_stats` log, so a keeper holding a long conversation can be told apart
/// from the others.
pub fn start_named(store: HistoryStore, name: String) -> Keeper {
  start_with(store, name, process.spawn)
}

@target(erlang)
/// Start a keeper linked to nobody, for a caller that keeps it across runs
/// (`glanty_agent/task_server`): it outlives the run that started it, and a
/// run that is killed does not take it along.
pub fn start_detached(store: HistoryStore, name: String) -> Keeper {
  start_with(store, name, process.spawn_unlinked)
}

@target(erlang)
/// The keeper's process.
pub fn pid(keeper: Keeper) -> process.Pid {
  let assert Ok(pid) = process.subject_owner(keeper.subject)
  pid
}

@target(erlang)
/// Whether the keeper's process is still running.
pub fn alive(keeper: Keeper) -> Bool {
  case process.subject_owner(keeper.subject) {
    Ok(pid) -> process.is_alive(pid)
    Error(Nil) -> False
  }
}

@target(erlang)
fn start_with(
  store: HistoryStore,
  name: String,
  spawn: fn(fn() -> Nil) -> process.Pid,
) -> Keeper {
  let ready = process.new_subject()
  spawn(fn() {
    telemetry.set_label(case name {
      "" -> "keeper"
      _ -> "keeper " <> name
    })
    let subject = process.new_subject()
    process.send(ready, subject)
    let #(loaded, cache) = current(store, None)
    let ledger =
      loaded
      |> result.map(ledger_of)
      |> result.unwrap(Ledger(epoch: 0, unfinished: None))
    keep(store, subject, ledger, cache)
  })
  let assert Ok(subject) = process.receive(ready, 5000)
    as "the history keeper did not start"
  Keeper(subject)
}

@target(javascript)
pub fn start(store: HistoryStore) -> Keeper {
  Keeper(store)
}

@target(javascript)
pub fn start_named(store: HistoryStore, _name: String) -> Keeper {
  Keeper(store)
}

@target(erlang)
pub fn stop(keeper: Keeper) -> Nil {
  process.send(keeper.subject, Stop)
}

@target(javascript)
pub fn stop(_keeper: Keeper) -> Nil {
  Nil
}

@target(erlang)
/// The history a new turn starts from.
pub fn take(keeper: Keeper) -> Result(Start, String) {
  process.call_forever(keeper.subject, Begin)
}

@target(javascript)
pub fn take(keeper: Keeper) -> Result(Start, String) {
  case keeper.store.load() {
    Ok(stored) -> Ok(begin(ledger_of(stored), stored))
    Error(reason) -> Error(reason)
  }
}

@target(erlang)
/// The history `/continue` starts from, or `Ok(Error(Nil))` when no turn is
/// waiting to be continued.
pub fn take_unfinished(keeper: Keeper) -> Result(Result(Start, Nil), String) {
  process.call_forever(keeper.subject, Resume)
}

@target(javascript)
pub fn take_unfinished(keeper: Keeper) -> Result(Result(Start, Nil), String) {
  case keeper.store.load() {
    Ok(stored) -> Ok(resume(ledger_of(stored), stored))
    Error(reason) -> Error(reason)
  }
}

@target(erlang)
/// Open the journal a turn keeps what it has produced in until it finishes,
/// or `None` when the store has no place for one or it cannot be opened.
pub fn journal(keeper: Keeper) -> Option(history.Journal) {
  process.call_forever(keeper.subject, Journal)
}

@target(javascript)
pub fn journal(keeper: Keeper) -> Option(history.Journal) {
  opened(keeper.store)
}

fn opened(store: HistoryStore) -> Option(history.Journal) {
  case store.journal {
    Some(open) -> option.from_result(open())
    None -> None
  }
}

@target(erlang)
/// Hand over what a turn produced.
pub fn finish(
  keeper: Keeper,
  start: Start,
  messages: List(core.Message),
  compactions: List(core.CompactionEntry),
  journal: Option(history.Journal),
) -> Result(Kept, String) {
  process.call_forever(keeper.subject, Finish(
    start,
    messages,
    compactions,
    journal,
    _,
  ))
}

@target(javascript)
pub fn finish(
  keeper: Keeper,
  start: Start,
  messages: List(core.Message),
  compactions: List(core.CompactionEntry),
  journal: Option(history.Journal),
) -> Result(Kept, String) {
  let outcome = case
    admit(Ledger(start.epoch, None), start, messages, compactions)
  {
    Error(Nil) -> Ok(Dropped)
    Ok(addition) ->
      case history.append_turn(keeper.store, addition, turn_of(journal)) {
        Ok(_) -> Ok(Appended)
        Error(reason) -> Error(reason)
      }
  }
  discard(journal)
  outcome
}

@target(erlang)
/// Empty the conversation and start a new epoch.
pub fn clear(keeper: Keeper) -> Result(Nil, String) {
  process.call_forever(keeper.subject, Reset)
}

@target(javascript)
pub fn clear(keeper: Keeper) -> Result(Nil, String) {
  keeper.store.save(core.Session([], []))
}

@target(erlang)
/// Append a line overheard in a group, which belongs to whatever conversation
/// is current.
pub fn overhear(keeper: Keeper, text: String) -> Result(Nil, String) {
  process.call_forever(keeper.subject, Overhear(text, _))
}

@target(javascript)
pub fn overhear(keeper: Keeper, text: String) -> Result(Nil, String) {
  overheard(keeper.store, text)
}

@target(javascript)
fn overheard(store: HistoryStore, text: String) -> Result(Nil, String) {
  history.append(store, overheard_line(text))
  |> result.replace(Nil)
}

fn overheard_line(text: String) -> history.Addition {
  history.Addition(base: 0, messages: [core.UserMessage(text)], compactions: [])
}

@target(erlang)
fn keep(
  store: HistoryStore,
  subject: Subject(Request),
  ledger: Ledger,
  cache: Cache,
) -> Nil {
  case process.receive(subject, idle_before_hibernating) {
    Ok(request) -> handle(store, subject, ledger, cache, request)
    Error(Nil) ->
      hibernate(fn() {
        handle(store, subject, ledger, cache, process.receive_forever(subject))
      })
  }
}

@target(erlang)
fn handle(
  store: HistoryStore,
  subject: Subject(Request),
  ledger: Ledger,
  cache: Cache,
  request: Request,
) -> Nil {
  case request {
    Stop -> Nil
    Begin(reply) -> {
      let #(loaded, cache) = current(store, cache)
      process.send(reply, result.map(loaded, begin(ledger, _)))
      keep(store, subject, ledger, cache)
    }
    Resume(reply) -> {
      let #(loaded, cache) = current(store, cache)
      process.send(reply, result.map(loaded, resume(ledger, _)))
      keep(store, subject, ledger, cache)
    }
    Journal(reply) -> {
      process.send(reply, opened(store))
      keep(store, subject, ledger, cache)
    }
    Finish(start, messages, compactions, journal, reply) ->
      case admit(ledger, start, messages, compactions) {
        Error(Nil) -> {
          discard(journal)
          process.send(reply, Ok(Dropped))
          keep(store, subject, ledger, cache)
        }
        Ok(addition) -> {
          let #(written, cache) =
            appending(store, cache, addition, turn_of(journal))
          case written {
            Error(reason) -> {
              process.send(reply, Error(reason))
              keep(store, subject, ledger, cache)
            }
            Ok(stored) -> {
              discard(journal)
              process.send(reply, Ok(Appended))
              keep(
                store,
                subject,
                appended(ledger, start, messages, list.length(stored.messages)),
                cache,
              )
            }
          }
        }
      }
    Reset(reply) -> {
      let outcome = store.save(core.Session([], []))
      process.send(reply, outcome)
      let next = result.map(outcome, fn(_saved) { reset(ledger) })
      keep(store, subject, result.unwrap(next, ledger), None)
    }
    Overhear(text, reply) -> {
      let #(written, cache) =
        appending(store, cache, overheard_line(text), None)
      process.send(reply, result.replace(written, Nil))
      keep(store, subject, ledger, cache)
    }
  }
}

@target(erlang)
/// The stored conversation as last read or written, with the store's revision
/// at that moment. Parsing a long conversation takes about a second on a small
/// machine, and a turn used to do it three times. Every write goes through the
/// keeper, so it can keep what it read and check only the revision.
type Cache =
  Option(#(String, core.Session))

@target(erlang)
/// What is stored, from the cache while the store's revision has not moved,
/// and the cache to keep next.
fn current(
  store: HistoryStore,
  cache: Cache,
) -> #(Result(core.Session, String), Cache) {
  let revision = revision_of(store)
  case cache, revision {
    Some(#(kept, session)), Some(now) if kept == now -> {
      telemetry.count("glanty_history_reads_total", [#("from", "cache")])
      #(Ok(session), cache)
    }
    _, _ -> {
      telemetry.count("glanty_history_reads_total", [#("from", "file")])
      // A store that can read the hollow conversation directly does, since
      // what is kept is hollowed anyway and reading it whole first takes
      // several times the file's size for a moment.
      let #(loaded, _took) =
        telemetry.timed(
          "glanty_history_load",
          [],
          option.unwrap(store.recent, store.load),
        )
      case loaded {
        Ok(session) -> {
          // Hand out what is kept, not what was read, so the first turn after
          // a load is not sent the whole file either.
          let cache = remember(store, revision, session)
          case cache {
            Some(#(_, kept)) -> #(Ok(kept), cache)
            None -> #(Ok(session), cache)
          }
        }
        Error(reason) -> #(Error(reason), None)
      }
    }
  }
}

@target(erlang)
/// `history.append_turn` on the cached conversation, and the cache after it.
fn appending(
  store: HistoryStore,
  cache: Cache,
  addition: history.Addition,
  turn: Option(String),
) -> #(Result(core.Session, String), Cache) {
  let #(loaded, cache) = current(store, cache)
  case loaded {
    Error(reason) -> #(Error(reason), cache)
    Ok(stored) ->
      case history.append_onto(store, stored, addition, turn) {
        Ok(merged) -> #(Ok(merged), remember(store, revision_of(store), merged))
        Error(reason) -> #(Error(reason), None)
      }
  }
}

@target(erlang)
fn revision_of(store: HistoryStore) -> Option(String) {
  case store.revision {
    Some(read) -> option.from_result(read())
    None -> None
  }
}

@target(erlang)
/// What to keep of `session` until the store's revision moves.
///
/// A store that can extend never needs the whole conversation back, so the
/// keeper keeps it hollowed and cut loose from the file it was read from. A
/// store that can only save whole gets the conversation as it is, because
/// `history.append_onto` saves the cached session.
fn remember(
  store: HistoryStore,
  revision: Option(String),
  session: core.Session,
) -> Cache {
  option.map(revision, fn(revision) {
    case store.extend {
      Some(_) -> #(revision, unshare(hollow(session)))
      None -> #(revision, session)
    }
  })
}

@target(erlang)
@external(erlang, "glanty_agent_keeper_ffi", "unshare")
fn unshare(session: core.Session) -> core.Session

@target(erlang)
@external(erlang, "glanty_agent_keeper_ffi", "hibernate")
fn hibernate(then: fn() -> Nil) -> Nil

@target(erlang)
/// How long a keeper waits for its next request before it hibernates. A
/// keeper outlives every turn of its conversation, and its heap keeps the
/// high-water mark of the last one until it is collected.
const idle_before_hibernating = 30_000

fn turn_of(journal: Option(history.Journal)) -> Option(String) {
  option.map(journal, fn(journal) { journal.id })
}

/// Throw a turn's journal away: its messages are in the conversation, or the
/// turn's work was dropped.
fn discard(journal: Option(history.Journal)) -> Nil {
  case journal {
    Some(journal) -> journal.discard()
    None -> Nil
  }
}
