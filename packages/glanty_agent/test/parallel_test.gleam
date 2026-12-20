//// Every input that needs the model runs as a turn in a process of its own.
////
//// Each test drives `serve` with a scripted model whose speed depends on what
//// it is asked, and a frontend that records everything it is sent with the
//// time it arrived. What is checked is what a user sees, in which order, and
//// what the conversation keeps. Erlang only: turns are processes.

@target(erlang)
import glanty/core
@target(erlang)
import glanty/runtime
@target(erlang)
import glanty_agent/compaction
@target(erlang)
import glanty_agent/frontend
@target(erlang)
import glanty_agent/history
@target(erlang)
import glanty_agent/keeper
@target(erlang)
import glanty_agent/peer_mailbox
@target(erlang)
import glanty_agent/serve
import glanty_agent/settings
@target(erlang)
import gleam/dict
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/list
@target(erlang)
import gleam/option.{None, Some}
@target(erlang)
import gleam/string
@target(erlang)
import memory_store.{type Memory}

// ---------------------------------------------------------------------------
// Across conversations
// ---------------------------------------------------------------------------

@target(erlang)
pub fn no_more_turns_than_the_limit_run_at_once_test() {
  let running = counter()
  let model = fn(history, declared) {
    bump(running, 1)
    let answer = timed(history, declared)
    bump(running, -1)
    answer
  }
  let seen =
    serve_with(
      model,
      [
        say("a", "slow 150"),
        say("b", "slow 150"),
        say("c", "slow 150"),
        say("d", "slow 150"),
        say("e", "slow 150"),
      ],
      parallel: 2,
    )
  assert list.length(answers(seen)) == 5
  assert peak(running) == 2
}

@target(erlang)
pub fn a_crashing_turn_is_reported_and_harms_nothing_else_test() {
  let seen =
    serve_inputs(
      [say("a", "crash"), say("b", "slow 100"), say("a", "quick")],
      parallel: 8,
    )

  let assert [crash] =
    list.filter(seen.events, fn(e) {
      string.starts_with(e.text, "error: the turn failed: ")
    })
  assert crash.chat == "a"
  assert list.sort(answers(seen), compare)
    == [#("a", "done: quick"), #("b", "done: slow 100")]
  // The crashed turn added nothing; the one after it in the same chat did.
  assert describe_all(memory_store.current(seen.memory("a")))
    == ["user:quick", "assistant:done: quick"]
}

// ---------------------------------------------------------------------------
// Within one conversation
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_failed_turn_leaves_no_user_message_behind_test() {
  let model = fn(history, _declared) {
    case last_prompt(history) {
      "fail" -> Error("the provider is down")
      prompt -> finish(prompt)
    }
  }
  let seen =
    serve_with(model, [say("a", "fail"), say("a", "fail"), say("a", "hi")], 1)

  // Two failures in a row, and the history holds only what was answered.
  assert describe_all(memory_store.current(seen.memory("a")))
    == ["user:hi", "assistant:done: hi"]
}

@target(erlang)
pub fn a_turn_that_times_out_after_its_tools_is_kept_and_continued_test() {
  // The model asks for a tool and then times out on the call that should
  // answer it. The work is kept, ending in the tool result, so `/continue`
  // resumes it instead of saying there is nothing to continue.
  let calls = counter()
  let model = fn(history, declared) {
    case list.last(history) {
      Ok(core.ToolResultMessage(..)) -> {
        bump(calls, 1)
        case peak(calls) {
          1 -> Error("timeout")
          _ -> finish(last_prompt(history))
        }
      }
      _ -> timed(history, declared)
    }
  }
  let seen =
    serve_with(model, [say("a", "tool x"), command("a", "continue")], 1)

  assert list.map(seen.events, fn(e) { e.text })
    |> list.contains("error: timeout")
  assert describe_all(memory_store.current(seen.memory("a")))
    == [
      "user:tool x",
      "assistant:echo",
      "tool:tool x",
      "assistant:done: tool x",
    ]
}

@target(erlang)
pub fn an_empty_answer_is_asked_for_again_once_test() {
  // The counter only goes up, so its peak is the number of calls so far.
  let calls = counter()
  let model = fn(history, _declared) {
    bump(calls, 1)
    case peak(calls) {
      1 -> Ok(core.ModelOutput("", [], core.EndTurn))
      _ -> finish(last_prompt(history))
    }
  }
  let seen = serve_with(model, [say("a", "hi")], 1)

  assert peak(calls) == 2
  assert answers(seen) == [#("a", "done: hi")]
  assert describe_all(memory_store.current(seen.memory("a")))
    == ["user:hi", "assistant:done: hi"]
}

@target(erlang)
pub fn an_answer_that_stays_empty_is_reported_and_not_kept_test() {
  let model = fn(_history, _declared) {
    Ok(core.ModelOutput("", [], core.EndTurn))
  }
  let seen = serve_with(model, [say("a", "hi")], 1)

  assert list.map(seen.events, fn(e) { e.text })
    == ["error: the model answered nothing; try again"]
  assert describe_all(memory_store.current(seen.memory("a"))) == []
}

@target(erlang)
pub fn a_turn_works_on_the_history_as_it_was_when_it_started_test() {
  // The second prompt starts while the first is running and does not see its
  // work; it sees what was stored before either started, and is told that
  // another turn is running beside it.
  let contexts = process.new_subject()
  let model = fn(history: List(core.Message), declared) {
    process.send(contexts, list.map(history, describe))
    timed(history, declared)
  }
  let start = core.Session([core.UserMessage("before"), assistant("noted")], [])
  let seen =
    serve_seeded(
      model,
      [say("a", "slow 200"), say("a", "quick")],
      dict.from_list([#("a", start)]),
      8,
    )
  let quick =
    drain(contexts, [])
    |> list.find(fn(context) { list.last(context) == Ok("user:quick") })
  assert quick
    == Ok([
      "system:"
        <> settings.with_contract("you are a test\n\n" <> serve.alongside_note),
      "user:before",
      "assistant:noted",
      "user:quick",
    ])
  assert list.length(memory_store.current(seen.memory("a")).messages) == 6
}

@target(erlang)
pub fn an_answer_alone_in_its_chat_quotes_nothing_test() {
  let seen = serve_inputs([numbered("a", "quick", 7)], 8)

  assert quoted_answers(seen) == [#("done: quick", 0)]
}

@target(erlang)
pub fn a_turn_that_gets_company_quotes_its_question_from_then_on_test() {
  // The first turn starts alone and so cannot know at its start that its
  // answer will arrive after another one's. Both answers quote their own
  // question, so neither reads as the answer to the other.
  let seen =
    serve_inputs([numbered("a", "slow 300", 1), numbered("a", "quick", 2)], 8)

  assert quoted_answers(seen) == [#("done: quick", 2), #("done: slow 300", 1)]
}

@target(erlang)
pub fn quoting_follows_the_conversation_not_the_whole_bot_test() {
  // Company in another chat is no reason to quote.
  let seen =
    serve_inputs([numbered("a", "slow 300", 1), numbered("b", "quick", 2)], 8)

  assert quoted_answers(seen) == [#("done: quick", 0), #("done: slow 300", 0)]
}

@target(erlang)
pub fn new_drops_what_a_turn_started_before_it_produces_test() {
  // The rule: `/new` starts a conversation, and a turn that started before it
  // belongs to the one that was cleared. It still answers; its messages are
  // not added to the fresh conversation.
  let seen =
    serve_inputs(
      [say("a", "slow 300"), command("a", "new"), say("a", "quick")],
      8,
    )

  assert answers(seen) == [#("a", "done: quick"), #("a", "done: slow 300")]
  assert describe_all(memory_store.current(seen.memory("a")))
    == ["user:quick", "assistant:done: quick"]
}

@target(erlang)
pub fn continue_resumes_the_turn_that_hit_the_limit_test() {
  // The first turn stops at the limit, after its tool ran. Another turn of
  // the same chat started alongside it and is stored after it. `/continue`
  // resumes the first: the model is shown the history as it was when that
  // turn stopped, ending in the tool result, without the other turn's
  // block, and the continuation is added at the end of the stored history.
  let contexts = process.new_subject()
  let model = fn(history: List(core.Message), declared) {
    process.send(contexts, list.map(history, describe))
    timed(history, declared)
  }
  let limited = process.new_subject()
  let seen =
    serve_full(
      model,
      [
        say("a", "tool limit"),
        say("a", "slow 200"),
        Wait(limited),
        command("a", "continue"),
      ],
      dict.new(),
      parallel: 8,
      max_turns: 1,
      limited: limited,
    )

  let resumed =
    drain(contexts, [])
    |> list.find(fn(context) { list.last(context) == Ok("tool:tool limit") })
  assert resumed
    == Ok([
      "system:" <> settings.with_contract("you are a test"),
      "user:tool limit",
      "assistant:echo",
      "tool:tool limit",
    ])
  let stored = describe_all(memory_store.current(seen.memory("a")))
  assert list.take(stored, 3)
    == ["user:tool limit", "assistant:echo", "tool:tool limit"]
  assert list.contains(stored, "assistant:done: slow 200")
  assert list.contains(stored, "assistant:done: tool limit")
  assert list.length(stored) == 6
  assert paired(memory_store.current(seen.memory("a")).messages)
}

// ---------------------------------------------------------------------------
// The keeper and the merge, as pure rules
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_merge_appends_after_whatever_was_stored_meanwhile_test() {
  let snapshot = core.Session([core.UserMessage("one"), assistant("1")], [])
  let other = [core.UserMessage("two"), assistant("2")]
  let stored =
    core.Session(..snapshot, messages: list.append(snapshot.messages, other))
  let mine = [core.UserMessage("three"), assistant("3")]

  let assert Ok(merged) =
    history.merge(
      stored,
      history.Addition(base: 2, messages: mine, compactions: []),
    )
  assert merged.messages == list.flatten([snapshot.messages, other, mine])

  // A stored history shorter than the snapshot is not the one the turn
  // started from.
  assert history.merge(
      core.Session([], []),
      history.Addition(base: 2, messages: mine, compactions: []),
    )
    |> is_error
}

@target(erlang)
pub fn a_summary_made_by_a_concurrent_turn_hides_nothing_it_did_not_see_test() {
  // Turn A summarized its snapshot up to index 2 while turn B appended. The
  // cut lies inside A's snapshot, so B's block stays visible after it; a cut
  // past the snapshot would hide B unsummarized and is refused; a cut behind
  // the stored one is refused too.
  let snapshot =
    core.Session(
      [
        core.UserMessage("one"),
        assistant("1"),
        core.UserMessage("two"),
        assistant("2"),
      ],
      [],
    )
  let other = [core.UserMessage("concurrent"), assistant("c")]
  let stored =
    core.Session(..snapshot, messages: list.append(snapshot.messages, other))
  let mine = [core.UserMessage("three"), assistant("3")]
  let summary = fn(cut) { core.CompactionEntry("earlier", cut, 100) }

  let assert Ok(merged) =
    history.merge(
      stored,
      history.Addition(base: 4, messages: mine, compactions: [summary(2)]),
    )
  assert merged.compactions == [summary(2)]
  let projected = compaction.project(merged, "p") |> list.map(describe)
  assert projected
    == [
      "system:p",
      "system:Conversation summary:\nearlier",
      "user:two",
      "assistant:2",
      "user:concurrent",
      "assistant:c",
      "user:three",
      "assistant:3",
    ]

  let assert Ok(past) =
    history.merge(
      stored,
      history.Addition(base: 4, messages: mine, compactions: [summary(5)]),
    )
  assert past.compactions == []

  let assert Ok(behind) =
    history.merge(
      merged,
      history.Addition(base: 4, messages: [], compactions: [summary(2)]),
    )
  assert behind.compactions == [summary(2)]
}

@target(erlang)
pub fn the_ledger_follows_new_and_continue_test() {
  let stored = core.Session([core.UserMessage("go"), tool_result("t")], [])
  let ledger = keeper.ledger_of(stored)
  // A history that ends in a tool result is resumable after a restart.
  assert ledger == keeper.Ledger(epoch: 0, unfinished: Some(2))

  let before = keeper.begin(ledger, stored)
  let cleared = keeper.reset(ledger)
  assert keeper.admit(cleared, before, [core.UserMessage("late")], [])
    |> is_error
  assert keeper.resume(cleared, stored) |> is_error

  // A turn that started after the unfinished one was stored means the user
  // moved on; one that ran alongside it does not.
  let after = keeper.begin(ledger, stored)
  assert keeper.appended(ledger, after, [assistant("ok")], 3).unfinished == None
  let alongside = keeper.Start(core.Session([], []), 0)
  assert keeper.appended(ledger, alongside, [assistant("ok")], 3).unfinished
    == Some(2)
}

// ---------------------------------------------------------------------------

@target(erlang)
type Event {
  Event(chat: String, text: String, at: Int, quote: Int)
}

@target(erlang)
type Seen {
  Seen(events: List(Event), started: Int, memory: fn(String) -> Memory)
}

@target(erlang)
type Input {
  Input(incoming: frontend.Incoming)
  /// Hand over nothing until a turn has been reported as stopped at the
  /// limit, as a person does before sending `/continue`.
  Wait(limited: Subject(Nil))
}

@target(erlang)
fn say(chat: String, text: String) -> Input {
  Input(frontend.incoming(
    conversation: frontend.conversation(id: chat, label: chat),
    body: frontend.Say(text),
  ))
}

@target(erlang)
/// `say`, from a frontend that numbers its messages so an answer can quote
/// one.
fn numbered(chat: String, text: String, id: Int) -> Input {
  Input(frontend.incoming(
    conversation: frontend.Conversation(
      ..frontend.conversation(id: chat, label: chat),
      reply_to: id,
    ),
    body: frontend.Say(text),
  ))
}

@target(erlang)
fn command(chat: String, name: String) -> Input {
  Input(frontend.incoming(
    conversation: frontend.conversation(id: chat, label: chat),
    body: frontend.Command(name, ""),
  ))
}

@target(erlang)
fn serve_inputs(inputs: List(Input), parallel parallel: Int) -> Seen {
  serve_with(timed, inputs, parallel)
}

@target(erlang)
fn serve_with(
  model: runtime.Model,
  inputs: List(Input),
  parallel parallel: Int,
) -> Seen {
  serve_seeded(model, inputs, dict.new(), parallel)
}

@target(erlang)
fn serve_seeded(
  model: runtime.Model,
  inputs: List(Input),
  seeded: dict.Dict(String, core.Session),
  parallel: Int,
) -> Seen {
  serve_full(
    model,
    inputs,
    seeded,
    parallel:,
    max_turns: 4,
    limited: process.new_subject(),
  )
}

@target(erlang)
/// Serve `inputs`, one store per chat, and collect what was sent.
fn serve_full(
  model: runtime.Model,
  inputs: List(Input),
  seeded: dict.Dict(String, core.Session),
  parallel parallel: Int,
  max_turns max_turns: Int,
  limited limited: Subject(Nil),
) -> Seen {
  let events = process.new_subject()
  let chats = ["a", "b", "c", "d", "e"]
  let memories =
    list.map(chats, fn(chat) {
      #(chat, case dict.get(seeded, chat) {
        Ok(session) -> memory_store.holding(session)
        Error(Nil) -> memory_store.new()
      })
    })
    |> dict.from_list
  let memory = fn(chat) {
    let assert Ok(memory) = dict.get(memories, chat)
    memory
  }
  let started = peer_mailbox.now()
  serve.run_with_limits(
    serve.Options(
      engine: serve.Engine(
        whole: model,
        streamed: fn(_, _) { model },
        tools: [echo_tool()],
        agents: [],
        driver: serve.synchronous,
        max_turns: max_turns,
        compaction: core.CompactionConfig(
          context_window: 1_000_000,
          reserve_tokens: 0,
          keep_recent_tokens: 1_000_000,
        ),
        memory_enabled: False,
      ),
      history: fn(conversation) { memory_store.store(memory(conversation.id)) },
      memory: fn(_conversation) { "" },
      prompt: "you are a test",
      max_failures: 1,
    ),
    serve.unchanged(),
    serve.Limits(wait: 2000, parallel: parallel),
    recording(events, limited),
    inputs,
  )
  Seen(events: list.reverse(drain(events, [])), started:, memory:)
}

@target(erlang)
fn recording(
  events: Subject(Event),
  limited: Subject(Nil),
) -> frontend.Frontend(List(Input)) {
  let record = fn(conversation: frontend.Conversation, text) {
    process.send(
      events,
      Event(conversation.id, text, peer_mailbox.now(), conversation.reply_to),
    )
  }
  frontend.Frontend(
    name: "recording",
    receive: fn(queue) {
      case queue {
        [] -> #([], frontend.Closed)
        [Wait(limited), ..rest] -> {
          let assert Ok(Nil) = process.receive(limited, 5000)
          #(rest, frontend.Waiting)
        }
        [Input(incoming), ..rest] -> #(rest, frontend.Received(incoming))
      }
    },
    reply: frontend.Whole(
      status: fn(_, _) { Nil },
      send: fn(conversation, text) {
        case string.starts_with(text, "working on:") {
          True -> Nil
          False -> record(conversation, text)
        }
      },
      limit: 0,
    ),
    notify: fn(conversation, notice) {
      case notice {
        frontend.Problem("reached the turn limit" <> _) ->
          process.send(limited, Nil)
        _ -> record(conversation, frontend.notice_text(notice))
      }
    },
  )
}

@target(erlang)
/// The answers, in the order they arrived, with the message each quoted.
fn quoted_answers(seen: Seen) -> List(#(String, Int)) {
  seen.events
  |> list.filter(fn(e) { string.starts_with(e.text, "done: ") })
  |> list.map(fn(e) { #(e.text, e.quote) })
}

@target(erlang)
/// The answers, in the order they arrived, as chat and text.
fn answers(seen: Seen) -> List(#(String, String)) {
  seen.events
  |> list.filter(fn(e) { string.starts_with(e.text, "done: ") })
  |> list.map(fn(e) { #(e.chat, e.text) })
}

@target(erlang)
/// A model whose speed is set by the prompt: `slow N` takes N milliseconds,
/// `crash` panics, `tool …` first calls `echo` with the prompt. It answers
/// `done: <prompt>` once the last thing in the history is the prompt or a tool
/// result.
fn timed(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  let prompt = last_prompt(history)
  case list.last(history) {
    Ok(core.UserMessage(_)) ->
      case prompt {
        "crash" -> panic as "the model fell over"
        "tool " <> _ ->
          Ok(core.ModelOutput(
            "",
            [
              core.ToolCall(
                id: "call-" <> prompt,
                name: "echo",
                arguments: prompt,
                complete: True,
              ),
            ],
            core.ToolUse,
          ))
        _ -> finish(prompt)
      }
    _ -> finish(prompt)
  }
}

@target(erlang)
fn finish(prompt: String) -> Result(core.ModelOutput, String) {
  case string.split(prompt, " ") {
    [_, "slow", millis] | ["slow", millis] -> {
      let assert Ok(millis) = int_parse(millis)
      process.sleep(millis)
      Nil
    }
    _ -> Nil
  }
  Ok(core.ModelOutput("done: " <> prompt, [], core.EndTurn))
}

@target(erlang)
fn int_parse(text: String) -> Result(Int, Nil) {
  case string.to_graphemes(text) {
    [] -> Error(Nil)
    digits ->
      list.try_fold(digits, 0, fn(total, digit) {
        case string.contains("0123456789", digit) {
          True ->
            Ok(
              total
              * 10
              + {
                string.to_utf_codepoints(digit)
                |> list.first
                |> fn(found) {
                  let assert Ok(point) = found
                  string.utf_codepoint_to_int(point) - 48
                }
              },
            )
          False -> Error(Nil)
        }
      })
  }
}

@target(erlang)
fn last_prompt(history: List(core.Message)) -> String {
  list.fold(history, "", fn(found, message) {
    case message {
      core.UserMessage(text) -> text
      _ -> found
    }
  })
}

@target(erlang)
fn echo_tool() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition("echo", "echo", "{\"type\":\"object\"}"),
    run: fn(arguments) { Ok(arguments) },
  )
}

@target(erlang)
type Count {
  Bump(by: Int)
  Peak(reply: Subject(Int))
}

@target(erlang)
fn counter() -> Subject(Count) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let subject = process.new_subject()
    process.send(ready, subject)
    count(subject, 0, 0)
  })
  let assert Ok(subject) = process.receive(ready, 1000)
  subject
}

@target(erlang)
fn count(subject: Subject(Count), now: Int, most: Int) -> Nil {
  case process.receive_forever(subject) {
    Bump(by) -> {
      let now = now + by
      count(subject, now, case now > most {
        True -> now
        False -> most
      })
    }
    Peak(reply) -> {
      process.send(reply, most)
      count(subject, now, most)
    }
  }
}

@target(erlang)
fn bump(counter: Subject(Count), by: Int) -> Nil {
  process.send(counter, Bump(by))
}

@target(erlang)
fn peak(counter: Subject(Count)) -> Int {
  process.call(counter, 1000, Peak)
}

@target(erlang)
fn compare(a: #(String, String), b: #(String, String)) {
  string.compare(a.0 <> a.1, b.0 <> b.1)
}

@target(erlang)
fn is_error(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}

@target(erlang)
fn assistant(text: String) -> core.Message {
  core.AssistantMessage(text, [])
}

@target(erlang)
fn tool_result(text: String) -> core.Message {
  core.ToolResultMessage(
    tool_call_id: "x",
    name: "echo",
    content: text,
    failed: False,
  )
}

@target(erlang)
fn drain(subject: Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..seen])
    Error(Nil) -> seen
  }
}

@target(erlang)
fn describe_all(session: core.Session) -> List(String) {
  list.map(session.messages, describe)
}

@target(erlang)
fn describe(message: core.Message) -> String {
  case message {
    core.SystemMessage(content) -> "system:" <> content
    core.UserMessage(content) -> "user:" <> content
    core.AssistantMessage(content, []) -> "assistant:" <> content
    core.AssistantMessage(_, calls) ->
      "assistant:" <> string.join(list.map(calls, fn(call) { call.name }), ",")
    core.ToolResultMessage(content:, ..) -> "tool:" <> content
  }
}

@target(erlang)
/// Every call is followed by its results, before anything else.
fn paired(messages: List(core.Message)) -> Bool {
  case messages {
    [] -> True
    [core.AssistantMessage(_, [_, ..] as calls), ..rest] -> {
      let #(results, after) =
        list.split_while(rest, fn(message) {
          case message {
            core.ToolResultMessage(..) -> True
            _ -> False
          }
        })
      let wanted =
        list.map(calls, fn(call) { call.id }) |> list.sort(string.compare)
      let answered =
        list.filter_map(results, fn(message) {
          case message {
            core.ToolResultMessage(tool_call_id:, ..) -> Ok(tool_call_id)
            _ -> Error(Nil)
          }
        })
        |> list.sort(string.compare)
      answered == wanted && paired(after)
    }
    [core.ToolResultMessage(..), ..] -> False
    [_, ..rest] -> paired(rest)
  }
}
