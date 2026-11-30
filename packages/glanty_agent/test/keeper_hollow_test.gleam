//// The keeper hands turns the part of a conversation the model sees, and the
//// file keeps everything.

import glanty/core
@target(erlang)
import glanty_agent/history
import glanty_agent/keeper
@target(erlang)
import glanty_agent/telemetry
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{None}
@target(erlang)
import simplifile

fn compacted() -> core.Session {
  core.Session(
    messages: [
      core.SystemMessage("old system"),
      core.UserMessage("old question"),
      core.AssistantMessage("calling", [
        core.ToolCall(id: "c1", name: "shell", arguments: "{}", complete: True),
      ]),
      core.ToolResultMessage(
        tool_call_id: "c1",
        name: "shell",
        content: "old output",
        failed: False,
      ),
      core.UserMessage("new question"),
      core.AssistantMessage("new answer", []),
    ],
    compactions: [
      core.CompactionEntry(summary: "s", first_kept_index: 4, tokens_before: 9),
    ],
  )
}

pub fn hollow_blanks_only_what_lies_before_the_latest_cut_test() {
  let hollowed = keeper.hollow(compacted())
  assert hollowed.compactions == compacted().compactions
  assert hollowed.messages
    == [
      core.SystemMessage(""),
      core.UserMessage(""),
      core.AssistantMessage("", [
        core.ToolCall(id: "c1", name: "shell", arguments: "", complete: True),
      ]),
      core.ToolResultMessage(
        tool_call_id: "c1",
        name: "shell",
        content: "",
        failed: False,
      ),
      core.UserMessage("new question"),
      core.AssistantMessage("new answer", []),
    ]
}

pub fn a_conversation_never_compacted_is_left_alone_test() {
  let session = core.Session(..compacted(), compactions: [])
  assert keeper.hollow(session) == session
}

@target(erlang)
pub fn the_keeper_hands_out_hollow_and_stores_whole_test() {
  let directory = "build/test-keeper-hollow"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_store(directory)
  let assert Ok(Nil) = store.save(compacted())
  let keeper = keeper.start(store)
  let assert Ok(start) = keeper.take(keeper)
  assert start.session == keeper.hollow(compacted())
  let assert Ok(keeper.Appended) =
    keeper.finish(keeper, start, [core.UserMessage("next")], [], None)
  let assert Ok(stored) = store.load()
  assert stored.messages
    == list_append(compacted().messages, [core.UserMessage("next")])
  keeper.stop(keeper)
}

@target(erlang)
fn list_append(a: List(a), b: List(a)) -> List(a) {
  case a {
    [] -> b
    [x, ..rest] -> [x, ..list_append(rest, b)]
  }
}

@target(erlang)
pub fn a_keeper_is_named_after_its_conversation_in_the_metrics_test() {
  let store = history.jsonl_store("build/test-keeper-label")
  let keeper = keeper.start_named(store, "label-test")
  let names =
    telemetry.top_processes(100_000)
    |> list.map(fn(process) { process.0 })
  assert list.contains(names, "keeper label-test")
  keeper.stop(keeper)
}

@target(erlang)
/// `recent` reads, line by line, what `hollow(load())` makes of the whole file.
fn recent_of(store: history.HistoryStore) -> Result(core.Session, String) {
  let assert option.Some(recent) = store.recent
  recent()
}

@target(erlang)
pub fn recent_reads_what_hollow_makes_of_the_whole_file_test() {
  let directory = "build/test-history-recent"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_store(directory)
  let assert Ok(Nil) = store.save(compacted())
  // A later summary moves the cut, and a write cut short leaves a last line
  // without its newline: both as `load` sees them.
  let assert Ok(_) =
    history.append(
      store,
      history.Addition(
        base: 6,
        messages: [core.UserMessage("after")],
        compactions: [
          core.CompactionEntry(
            summary: "t",
            first_kept_index: 5,
            tokens_before: 3,
          ),
        ],
      ),
    )
  let path = directory <> "/data/conversations/main.jsonl"
  let assert Ok(Nil) = simplifile.append(path, "{\"kind\":\"mess")
  let assert Ok(whole) = store.load()
  assert list.length(whole.compactions) == 2
  assert recent_of(store) == Ok(keeper.hollow(whole))
}

@target(erlang)
pub fn recent_reads_a_line_however_it_is_spaced_test() {
  let directory = "build/test-history-recent-spaced"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_store(directory)
  let assert Ok(Nil) = store.save(compacted())
  let path = directory <> "/data/conversations/main.jsonl"
  let assert Ok(Nil) =
    simplifile.append(
      path,
      "\n  { \"kind\" : \"message\", \"message\": {\"role\":\"user\",\"content\":\"spaced\"}}\n",
    )
  let assert Ok(whole) = store.load()
  assert recent_of(store) == Ok(keeper.hollow(whole))
}

@target(erlang)
pub fn recent_refuses_a_damaged_line_as_load_does_test() {
  let directory = "build/test-history-recent-damaged"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_store(directory)
  let assert Ok(Nil) = store.save(compacted())
  let path = directory <> "/data/conversations/main.jsonl"
  let assert Ok(Nil) = simplifile.append(path, "{\"kind\":\"message\",\n")
  assert store.load() == Error("the conversation history is damaged")
  assert recent_of(store) == Error("the conversation history is damaged")
}

@target(erlang)
pub fn recent_of_a_conversation_never_stored_is_empty_test() {
  let directory = "build/test-history-recent-empty"
  let _ = simplifile.delete(directory)
  let store = history.jsonl_store(directory)
  assert recent_of(store) == Ok(core.Session([], []))
}
