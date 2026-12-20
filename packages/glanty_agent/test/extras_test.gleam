//// The heartbeat and the voice check, as `serve` applies them.
////
//// Each test serves a few inputs to a scripted model through a frontend that
//// records what it is sent, and then reads what the conversation kept. Erlang
//// only: the history store and the recording use processes.

@target(erlang)
import glanty/core
@target(erlang)
import glanty_agent/frontend
@target(erlang)
import glanty_agent/heartbeat
@target(erlang)
import glanty_agent/serve
@target(erlang)
import glanty_agent/tone
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import gleam/string
@target(erlang)
import memory_store
@target(erlang)
import simplifile

// ---------------------------------------------------------------------------
// Heartbeat
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_heartbeat_with_nothing_to_say_is_neither_sent_nor_kept_test() {
  let seen =
    serve_inputs(
      [heartbeat.beat(beat_config(), "2026-11-15 15:30", "- quiet")],
      extras(Some(beat_config()), None),
      checklist_model,
    )
  assert seen.sent == []
  assert seen.statuses == []
  assert memory_store.current(seen.memory).messages == []
}

@target(erlang)
pub fn a_heartbeat_with_something_to_say_is_sent_and_kept_test() {
  let seen =
    serve_inputs(
      [heartbeat.beat(beat_config(), "2026-11-15 15:30", "- rain")],
      extras(Some(beat_config()), None),
      checklist_model,
    )
  assert seen.sent == [#("chat", "傘を持っていくといい、よ。")]
  // Nobody asked, so nobody was shown that the agent was typing.
  assert seen.statuses == []
  let assert [core.UserMessage(beat), core.AssistantMessage(answer, [])] =
    memory_store.current(seen.memory).messages
  assert string.starts_with(beat, "[Heartbeat 2026-11-15 15:30]")
  assert answer == "傘を持っていくといい、よ。"
}

@target(erlang)
pub fn a_heartbeat_that_fails_is_logged_rather_than_told_to_the_chat_test() {
  let seen =
    serve_inputs(
      [heartbeat.beat(beat_config(), "2026-11-15 15:30", "- fail")],
      extras(Some(beat_config()), None),
      checklist_model,
    )
  assert seen.sent == [#("", "error: heartbeat: the model is down")]
  assert memory_store.current(seen.memory).messages == []
}

@target(erlang)
pub fn a_person_saying_the_token_is_answered_as_usual_test() {
  // Only a turn the heartbeat started may be held back.
  let seen =
    serve_inputs(
      [say("HEARTBEAT_OK")],
      extras(Some(beat_config()), None),
      fn(_history, _declared) {
        Ok(core.ModelOutput("HEARTBEAT_OK", [], core.EndTurn))
      },
    )
  assert seen.sent == [#("chat", "HEARTBEAT_OK")]
}

@target(erlang)
fn beat_config() -> heartbeat.Config {
  heartbeat.Config(
    every: 60_000,
    active: None,
    target: "chat",
    file: "HEARTBEAT.md",
    ack: heartbeat.default_ack,
    ack_max: 10,
  )
}

@target(erlang)
/// Answers a beat by its checklist: `quiet` has nothing to say, `rain` has
/// something, `fail` fails.
fn checklist_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  let assert Ok(core.UserMessage(beat)) = list.last(history)
  case string.ends_with(beat, "- quiet"), string.ends_with(beat, "- rain") {
    True, _ -> Ok(core.ModelOutput("HEARTBEAT_OK", [], core.EndTurn))
    _, True -> Ok(core.ModelOutput("傘を持っていくといい、よ。", [], core.EndTurn))
    _, _ -> Error("the model is down")
  }
}

// ---------------------------------------------------------------------------
// Voice check
// ---------------------------------------------------------------------------

@target(erlang)
pub fn an_answer_out_of_character_is_rewritten_before_it_is_sent_test() {
  let seen =
    serve_inputs([say("明日の予定は?")], extras(None, Some(gate(3))), polite_model)
  assert seen.sent == [#("chat", "了解した。明日やる。")]
  // What is kept is what was sent.
  let assert [_question, core.AssistantMessage(kept, [])] =
    memory_store.current(seen.memory).messages
  assert kept == "了解した。明日やる。"
}

@target(erlang)
pub fn the_rewrite_is_told_why_and_keeps_the_system_prompt_test() {
  let asked = process.new_subject()
  let model = fn(history: List(core.Message), declared) {
    process.send(asked, history)
    polite_model(history, declared)
  }
  serve_inputs([say("明日の予定は?")], extras(None, Some(gate(3))), model)
  let assert [_turn, rewrite] = drain(asked, [])
  let assert [core.SystemMessage(prompt), core.UserMessage(brief)] = rewrite
  assert string.ends_with(prompt, "you are a test")
  assert string.contains(brief, "です・ます調になっている")
  assert string.ends_with(brief, "了解しました。明日やります。")
}

@target(erlang)
pub fn when_the_rewrites_run_out_the_last_one_is_sent_test() {
  // A model that never stops being polite: one rewrite is allowed, and its
  // result goes out even though it still fails.
  let stubborn = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.UserMessage(brief)) ->
        case string.contains(brief, "Rewrite it.") {
          True -> Ok(core.ModelOutput("承知しました。", [], core.EndTurn))
          False -> Ok(core.ModelOutput("了解しました。", [], core.EndTurn))
        }
      _ -> Error("unexpected")
    }
  }
  let seen = serve_inputs([say("hi")], extras(None, Some(gate(1))), stubborn)
  assert seen.sent == [#("chat", "承知しました。")]
}

@target(erlang)
fn gate(attempts: Int) -> tone.Config {
  tone.Config(
    rules: [
      tone.Rule(
        name: "desu_masu",
        question: "",
        pattern: "(です|ます|ました)",
        threshold: 0.8,
        reason: "です・ます調になっている",
        fix: "言い切る",
      ),
    ],
    stiff: None,
    verdict: "",
    warn_at: 0.75,
    attempts: attempts,
    card: None,
    judge: None,
    log: None,
    learning: None,
    style: tone.default_style,
  )
}

@target(erlang)
/// A gate that keeps its lessons in `path`.
fn learning_gate(path: String) -> tone.Config {
  tone.Config(
    ..gate(3),
    learning: Some(tone.Learning(..tone.default_learning, path: path)),
  )
}

@target(erlang)
pub fn what_was_sent_back_is_told_to_later_turns_test() {
  let path = "build/extras_test/lessons.jsonl"
  // Each run starts with no record, as a gate that has never sent anything
  // back does.
  let _cleared = simplifile.delete(path)
  let asked = process.new_subject()
  let model = fn(history: List(core.Message), declared) {
    process.send(asked, history)
    polite_model(history, declared)
  }
  // The first conversation is sent back once; nothing had been learned yet,
  // so its prompt carries no reminder.
  serve_inputs([say("明日の予定は?")], extras(None, Some(learning_gate(path))), model)
  let assert [core.SystemMessage(first), ..] = first_request(drain(asked, []))
  assert !string.contains(first, "Voice reminders")
  // A later one — here a new serving loop, as after a restart — is warned
  // before it writes: the fix, the reason, and the words it used.
  serve_inputs([say("週末は?")], extras(None, Some(learning_gate(path))), model)
  let assert [core.SystemMessage(later), ..] = first_request(drain(asked, []))
  assert string.contains(later, "# Voice reminders")
  assert string.contains(
    later,
    "- 言い切る (です・ます調になっている; 1 time, for example 「ました」)",
  )
}

@target(erlang)
/// The request of the last turn: the first message of the last request that
/// was not a rewrite.
fn first_request(requests: List(List(core.Message))) -> List(core.Message) {
  let assert Ok(turn) =
    requests
    |> list.filter(fn(history) {
      case list.last(history) {
        Ok(core.UserMessage(text)) -> !string.contains(text, "Rewrite it.")
        _ -> False
      }
    })
    |> list.last
  turn
}

@target(erlang)
/// Answers politely, and plainly when asked to rewrite.
fn polite_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  case list.last(history) {
    Ok(core.UserMessage(text)) ->
      case string.contains(text, "Rewrite it.") {
        True -> Ok(core.ModelOutput("了解した。明日やる。", [], core.EndTurn))
        False -> Ok(core.ModelOutput("了解しました。明日やります。", [], core.EndTurn))
      }
    _ -> Error("unexpected history")
  }
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

@target(erlang)
type Seen {
  Seen(
    sent: List(#(String, String)),
    statuses: List(frontend.Status),
    memory: memory_store.Memory,
  )
}

@target(erlang)
fn extras(
  beat: option.Option(heartbeat.Config),
  gate: option.Option(tone.Config),
) -> serve.Extras {
  serve.Extras(heartbeat: beat, tone: gate, keeper: None)
}

@target(erlang)
fn say(text: String) -> frontend.Incoming {
  frontend.incoming(
    conversation: frontend.conversation(id: "chat", label: "chat"),
    body: frontend.Say(text),
  )
}

@target(erlang)
fn serve_inputs(
  inputs: List(frontend.Incoming),
  extras: serve.Extras,
  model: fn(List(core.Message), List(core.ToolDefinition)) ->
    Result(core.ModelOutput, String),
) -> Seen {
  let sent = process.new_subject()
  let statuses = process.new_subject()
  let memory = memory_store.new()
  serve.run_extended(
    serve.Options(
      engine: serve.Engine(
        whole: model,
        streamed: fn(_, _) { model },
        tools: [],
        agents: [],
        driver: serve.synchronous,
        max_turns: 4,
        compaction: core.CompactionConfig(
          context_window: 1_000_000,
          reserve_tokens: 0,
          keep_recent_tokens: 1_000_000,
        ),
        memory_enabled: False,
      ),
      history: fn(_conversation) { memory_store.store(memory) },
      memory: fn(_conversation) { "" },
      prompt: "you are a test",
      max_failures: 1,
    ),
    serve.unchanged(),
    serve.Limits(wait: 2000, parallel: 4),
    extras,
    frontend.Frontend(
      name: "recording",
      receive: fn(queue) {
        case queue {
          [] -> #([], frontend.Closed)
          [incoming, ..rest] -> #(rest, frontend.Received(incoming))
        }
      },
      reply: frontend.Whole(
        status: fn(_conversation, status) {
          case status {
            frontend.Settled -> Nil
            _ -> process.send(statuses, status)
          }
        },
        send: fn(conversation: frontend.Conversation, text) {
          process.send(sent, #(conversation.id, text))
        },
        limit: 0,
      ),
      notify: fn(conversation, notice) {
        process.send(sent, #(conversation.id, frontend.notice_text(notice)))
      },
    ),
    inputs,
  )
  Seen(sent: drain(sent, []), statuses: drain(statuses, []), memory: memory)
}

@target(erlang)
fn drain(subject: Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}
