@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/history
@target(erlang)
import gleam/list
import gleam/option.{Some}
import gleam/string
@target(erlang)
import simplifile

@target(erlang)
fn fresh(name: String) -> #(String, String) {
  let directory = "build/test-history-" <> name
  let _ = simplifile.delete(directory)
  #(directory, directory <> "/data/conversations/main.jsonl")
}

@target(erlang)
fn addition(base: Int, messages: List(core.Message)) -> history.Addition {
  history.Addition(base: base, messages: messages, compactions: [])
}

@target(erlang)
pub fn appending_after_a_half_written_line_does_not_glue_to_it_test() {
  let #(directory, path) = fresh("glue")
  let store = history.jsonl_store(directory)
  let assert Ok(_) = history.append(store, addition(0, [core.UserMessage("a")]))
  let assert Ok(Nil) =
    simplifile.append(path, "{\"kind\":\"message\",\"message\":{\"role\":\"us")
  let assert Ok(_) = history.append(store, addition(1, [core.UserMessage("b")]))
  let assert Ok(session) = store.load()
  assert session.messages == [core.UserMessage("a"), core.UserMessage("b")]
}

@target(erlang)
pub fn summaries_are_stored_as_lines_too_test() {
  let #(directory, _) = fresh("summary")
  let store = history.jsonl_store(directory)
  let entry = core.CompactionEntry("s", 1, 10)
  let assert Ok(_) =
    history.append(
      store,
      history.Addition(
        base: 0,
        messages: [core.UserMessage("a"), core.UserMessage("b")],
        compactions: [],
      ),
    )
  let assert Ok(_) =
    history.append(
      store,
      history.Addition(base: 2, messages: [core.UserMessage("c")], compactions: [
        entry,
      ]),
    )
  let assert Ok(session) = store.load()
  assert session.compactions == [entry]
  assert session.messages
    == [core.UserMessage("a"), core.UserMessage("b"), core.UserMessage("c")]
}

@target(erlang)
fn journal_files(directory: String) -> List(String) {
  let assert Ok(files) =
    simplifile.read_directory(directory <> "/data/conversations")
  list.filter(files, fn(file) { string.contains(file, ".turn-") })
}

@target(erlang)
pub fn two_journals_do_not_share_a_file_test() {
  let #(directory, _) = fresh("journals")
  let store = history.jsonl_store(directory)
  let assert Some(open) = store.journal
  let assert Ok(first) = open()
  let assert Ok(second) = open()
  let assert Ok(Nil) = first.save([core.UserMessage("a")])
  let assert Ok(Nil) = second.save([core.UserMessage("b")])
  assert list.length(journal_files(directory)) == 2
  assert first.id != second.id
}

@target(erlang)
pub fn a_stored_turn_leaves_its_id_in_the_conversation_test() {
  let #(directory, path) = fresh("marker")
  let store = history.jsonl_store(directory)
  let assert Ok(_) =
    history.append_turn(
      store,
      addition(0, [core.UserMessage("a")]),
      Some("abc"),
    )
  let assert Ok(text) = simplifile.read(path)
  assert string.contains(text, "{\"kind\":\"turn\",\"id\":\"abc\"}")
  // The line is no message, and costs the conversation nothing.
  let assert Ok(session) = store.load()
  assert session.messages == [core.UserMessage("a")]
}
