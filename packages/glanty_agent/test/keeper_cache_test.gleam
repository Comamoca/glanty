//// The keeper keeps the conversation it read, and reads it again only when
//// the file changed behind its back.

@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/history
@target(erlang)
import glanty_agent/keeper
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/option.{None}
@target(erlang)
import simplifile

@target(erlang)
/// A jsonl store whose reads of the file, whole or hollow, are counted in a
/// mailbox.
fn counted(directory: String) -> #(history.HistoryStore, process.Subject(Nil)) {
  let _ = simplifile.delete(directory)
  let loads = process.new_subject()
  let store = history.jsonl_store(directory)
  let noted = fn(read) {
    fn() {
      process.send(loads, Nil)
      read()
    }
  }
  #(
    history.HistoryStore(
      ..store,
      load: noted(store.load),
      recent: option.map(store.recent, noted),
    ),
    loads,
  )
}

@target(erlang)
fn count(loads: process.Subject(Nil), seen: Int) -> Int {
  case process.receive(loads, 0) {
    Ok(Nil) -> count(loads, seen + 1)
    Error(Nil) -> seen
  }
}

@target(erlang)
fn turn(keeper: keeper.Keeper, text: String) -> Nil {
  let assert Ok(start) = keeper.take(keeper)
  let assert Ok(keeper.Appended) =
    keeper.finish(keeper, start, [core.UserMessage(text)], [], None)
  Nil
}

@target(erlang)
pub fn turns_reuse_what_the_keeper_read_test() {
  let #(store, loads) = counted("build/test-keeper-cache")
  let keeper = keeper.start(store)
  turn(keeper, "a")
  turn(keeper, "b")
  turn(keeper, "c")
  // One read when the keeper started, none for the turns after it.
  assert count(loads, 0) == 1
  let assert Ok(start) = keeper.take(keeper)
  assert start.session.messages
    == [core.UserMessage("a"), core.UserMessage("b"), core.UserMessage("c")]
  keeper.stop(keeper)
}

@target(erlang)
pub fn a_write_from_elsewhere_is_read_again_test() {
  let directory = "build/test-keeper-outside"
  let #(store, loads) = counted(directory)
  let keeper = keeper.start(store)
  turn(keeper, "a")
  let _ = count(loads, 0)
  // Another process appends to the same conversation.
  let assert Ok(_) =
    history.append(
      history.jsonl_store(directory),
      history.Addition(
        base: 1,
        messages: [core.UserMessage("x")],
        compactions: [],
      ),
    )
  turn(keeper, "b")
  assert count(loads, 0) >= 1
  let assert Ok(session) = history.jsonl_store(directory).load()
  assert session.messages
    == [core.UserMessage("a"), core.UserMessage("x"), core.UserMessage("b")]
  keeper.stop(keeper)
}
