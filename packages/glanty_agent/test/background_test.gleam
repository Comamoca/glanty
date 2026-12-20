//// Tool calls run in the background and the user hears about them as they
//// land.
////
//// Each test drives `serve` with a scripted model and a frontend that records
//// every message it is sent, then checks what the user saw, in order, and
//// what was saved. Erlang only: the background is processes.

@target(erlang)
import glanty/core
@target(erlang)
import glanty/runtime
@target(erlang)
import glanty_agent/background
@target(erlang)
import glanty_agent/frontend
@target(erlang)
import glanty_agent/jobs
@target(erlang)
import glanty_agent/processes
@target(erlang)
import glanty_agent/serve
@target(erlang)
import gleam/erlang/process.{type Subject}
@target(erlang)
import gleam/int
@target(erlang)
import gleam/list
@target(erlang)
import gleam/set
@target(erlang)
import gleam/string
@target(erlang)
import memory_store

@target(erlang)
pub fn results_are_shown_as_they_land_and_recorded_in_call_order_test() {
  // `slow` is asked for first and finishes last. Run one after the other,
  // `fast` could not be shown before `slow`; run together, it is.
  let model =
    scripted([
      calls("", [call("a", "slow"), call("b", "fast")]),
      answer("both done"),
    ])
  let seen =
    serve_once(model, [sleeping("slow", 200, "slow done"), instant("fast")], [
      "go",
    ])

  assert seen.sent == ["both done"]
  assert list.map(seen.saved, describe)
    == [
      "user:go",
      "assistant:slow,fast",
      "tool:a=slow done",
      "tool:b=fast done",
      "assistant:both done",
    ]
}

@target(erlang)
pub fn a_call_that_outlasts_the_wait_joins_the_conversation_later_test() {
  // The wait is 50ms and the tool takes 300ms. The turn ends without it; the
  // result is shown when it lands and the agent gets a turn to answer it.
  let model = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.ToolResultMessage(name: "background_result", content:, ..)) ->
        Ok(core.ModelOutput("it said " <> content, [], core.EndTurn))
      Ok(core.ToolResultMessage(..)) ->
        Ok(core.ModelOutput("still waiting", [], core.EndTurn))
      _ -> Ok(core.ModelOutput("", [call("c1", "slow")], core.ToolUse))
    }
  }
  let seen =
    serve_with(
      model,
      [sleeping("slow", 300, "late output")],
      ["start it"],
      4,
      50,
    )

  assert seen.sent
    == [
      "still waiting",
      "it said " <> serve.late_note <> "late output",
    ]
  assert list.map(seen.saved, describe)
    == [
      "user:start it",
      "assistant:slow",
      "tool:c1=" <> serve.still_running,
      "assistant:still waiting",
      "assistant:background_result",
      "tool:c1-late=" <> serve.late_note <> "late output",
      "assistant:it said " <> serve.late_note <> "late output",
    ]
  // Every history that was saved on the way could be sent to a provider.
  assert list.all(seen.saves, paired)
}

@target(erlang)
pub fn a_late_result_alone_is_reported_not_taken_up_again_test() {
  // The late turn has no message of its own, so it lands among whatever the
  // person has moved on to: it quotes the question it belongs to, while the
  // turn that asked, alone in its chat, quoted nothing. And it is told not to
  // resume the request that the history ends with.
  let model = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.ToolResultMessage(name: "background_result", ..)) ->
        case history {
          [core.SystemMessage(prompt), ..] ->
            case string.contains(prompt, serve.unasked_note) {
              True -> Ok(core.ModelOutput("told", [], core.EndTurn))
              False -> Ok(core.ModelOutput("not told", [], core.EndTurn))
            }
          _ -> Ok(core.ModelOutput("no prompt", [], core.EndTurn))
        }
      Ok(core.ToolResultMessage(..)) ->
        case history {
          [core.SystemMessage(prompt), ..] ->
            case string.contains(prompt, serve.unasked_note) {
              True -> Ok(core.ModelOutput("told too soon", [], core.EndTurn))
              False -> Ok(core.ModelOutput("still waiting", [], core.EndTurn))
            }
          _ -> Ok(core.ModelOutput("no prompt", [], core.EndTurn))
        }
      _ -> Ok(core.ModelOutput("", [call("c1", "slow")], core.ToolUse))
    }
  }
  let seen =
    serve_with(
      model,
      [sleeping("slow", 300, "late output")],
      ["start it"],
      4,
      50,
    )

  assert seen.sent == ["still waiting", "told"]
  assert seen.quotes == [0, 9]
}

@target(erlang)
pub fn a_repeated_call_id_is_run_once_test() {
  let runs = process.new_subject()
  let counted =
    runtime.Tool(..instant("fast"), run: fn(_arguments) {
      process.send(runs, Nil)
      Ok("fast done")
    })
  let model =
    scripted([
      calls("", [call("same", "fast"), call("same", "fast")]),
      answer("done"),
    ])
  let seen = serve_once(model, [counted], ["twice"])

  assert drain(runs, []) == [Nil]
  assert seen.sent == ["done"]
}

@target(erlang)
pub fn continue_resumes_a_turn_that_hit_the_limit_test() {
  // One model call per turn: the first turn runs the tool and stops before
  // the model has seen the result, which is what /continue picks up.
  let model =
    scripted([calls("", [call("a", "fast")]), answer("resumed with it")])
  let seen =
    serve_with(model, [instant("fast")], ["go", "/continue"], 1, 30_000)

  assert seen.sent == ["resumed with it"]
  assert list.map(seen.saved, describe)
    == [
      "user:go",
      "assistant:fast",
      "tool:a=fast done",
      "assistant:resumed with it",
    ]
}

@target(erlang)
pub fn a_result_that_lands_between_waits_is_shown_before_the_next_test() {
  let #(registry, _) = jobs.launch(jobs.new(), 0, call("a", "slow"), Nil)
  let #(registry, _) = jobs.launch(registry, 0, call("b", "fast"), Nil)
  // `b` comes back while nobody is waiting…
  let #(registry, effects) = jobs.finished(registry, 2, Ok("fast done"))
  assert effects == []
  // …so whoever waits next hears about it first, as not theirs.
  let #(_, effects) = jobs.claim(registry, 0, "slow", "{}", "waiter")
  assert effects
    == [
      jobs.Tell(
        "waiter",
        jobs.Landed(call("b", "fast"), Ok("fast done"), yours: False),
      ),
      jobs.Expire(1),
    ]
}

@target(erlang)
pub fn a_late_result_waits_for_the_turn_running_in_its_conversation_test() {
  // The turn that detached `c1` is still writing its answer when the result
  // lands. The late turn waits for it to end, so it starts from a history
  // that has the call it answers, and is stored after it.
  let model = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.ToolResultMessage(name: "background_result", content:, ..)) ->
        Ok(core.ModelOutput("it said " <> content, [], core.EndTurn))
      Ok(core.ToolResultMessage(..)) -> {
        process.sleep(600)
        Ok(core.ModelOutput("still waiting", [], core.EndTurn))
      }
      _ -> Ok(core.ModelOutput("", [call("c1", "slow")], core.ToolUse))
    }
  }
  let seen =
    serve_with(
      model,
      [sleeping("slow", 200, "late output")],
      ["start it"],
      4,
      50,
    )

  assert seen.sent
    == ["still waiting", "it said " <> serve.late_note <> "late output"]
  assert list.map(seen.saved, describe)
    == [
      "user:start it",
      "assistant:slow",
      "tool:c1=" <> serve.still_running,
      "assistant:still waiting",
      "assistant:background_result",
      "tool:c1-late=" <> serve.late_note <> "late output",
      "assistant:it said " <> serve.late_note <> "late output",
    ]
  assert list.all(seen.saves, paired)
}

@target(erlang)
pub fn a_message_that_comes_with_a_late_result_answers_both_in_one_turn_test() {
  // `c1` lands while the user is still typing. Their message takes it in, so
  // one turn answers both instead of two turns answering beside each other.
  let model = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.UserMessage("hello")) ->
        Ok(core.ModelOutput("answered both", [], core.EndTurn))
      Ok(core.ToolResultMessage(name: "background_result", ..)) ->
        Ok(core.ModelOutput("a turn of its own", [], core.EndTurn))
      Ok(core.ToolResultMessage(..)) ->
        Ok(core.ModelOutput("still waiting", [], core.EndTurn))
      _ -> Ok(core.ModelOutput("", [call("c1", "slow")], core.ToolUse))
    }
  }
  let seen =
    serve_with(
      model,
      [sleeping("slow", 200, "late output")],
      ["start it", "later:hello"],
      4,
      50,
    )

  assert seen.sent == ["still waiting", "answered both"]
  assert list.map(seen.saved, describe)
    == [
      "user:start it",
      "assistant:slow",
      "tool:c1=" <> serve.still_running,
      "assistant:still waiting",
      "assistant:background_result",
      "tool:c1-late=" <> serve.late_note <> "late output",
      "user:hello",
      "assistant:answered both",
    ]
  assert list.all(seen.saves, paired)
}

@target(erlang)
pub fn calling_the_late_result_name_explains_it_and_it_is_never_declared_test() {
  let declared = process.new_subject()
  let model = fn(history: List(core.Message), tools: List(core.ToolDefinition)) {
    process.send(declared, list.map(tools, fn(tool) { tool.name }))
    case list.last(history) {
      Ok(core.ToolResultMessage(..)) ->
        Ok(core.ModelOutput("ok", [], core.EndTurn))
      _ -> Ok(core.ModelOutput("", [call("x", serve.late_tool)], core.ToolUse))
    }
  }
  let seen = serve_once(model, [instant("fast")], ["go"])

  assert list.all(drain(declared, []), fn(names) { names == ["fast"] })
  let assert [_, _, core.ToolResultMessage(content:, failed: True, ..), _] =
    seen.saved
  assert string.contains(content, background.late_tool_explained)
  assert list.all(seen.saves, paired)
}

@target(erlang)
pub fn a_manual_background_job_can_be_collected_in_a_later_call_test() {
  // Each launched call runs in a process of its own, and a manual job is kept
  // by the process that started it, so these run in the turn's process.
  let model = fn(history: List(core.Message), _declared) {
    case list.last(history) {
      Ok(core.ToolResultMessage(name: "start_background_task", content:, ..)) -> {
        let assert Ok(#(_, rest)) = string.split_once(content, "\"job_id\":\"")
        let assert Ok(#(id, _)) = string.split_once(rest, "\"")
        Ok(get_job(id, "get-1"))
      }
      Ok(core.ToolResultMessage(name: "get_background_task", content:, ..)) ->
        case string.contains(content, "\"status\":\"running\"") {
          True -> {
            let assert Ok(#(_, rest)) =
              string.split_once(content, "\"job_id\":\"")
            let assert Ok(#(id, _)) = string.split_once(rest, "\"")
            Ok(get_job(id, "get-" <> int_text(list.length(history))))
          }
          False -> Ok(core.ModelOutput(content, [], core.EndTurn))
        }
      _ ->
        Ok(core.ModelOutput(
          "",
          [
            core.ToolCall(
              id: "start",
              name: "start_background_task",
              arguments: "{\"tool\":\"fast\",\"arguments\":{}}",
              complete: True,
            ),
          ],
          core.ToolUse,
        ))
    }
  }
  let seen =
    serve_with(model, background.all([instant("fast")]), ["go"], 20, 2000)
  let assert [answer] = seen.sent
  assert string.contains(answer, "\"status\":\"completed\"")
  assert string.contains(answer, "fast done")
  background.clear()
}

@target(erlang)
pub fn an_unknown_job_id_is_answered_rather_than_refused_test() {
  let assert Ok(get) =
    list.find(background.all([]), fn(tool) {
      tool.definition.name == "get_background_task"
    })
  let assert Ok(output) = get.run("{\"job_id\":\"call_123\"}")
  assert string.contains(output, "\"status\":\"not_found\"")
  assert string.contains(output, "background_result")
}

@target(erlang)
pub fn starting_the_late_result_name_in_the_background_explains_it_test() {
  let assert Ok(start) =
    list.find(background.all([instant("fast")]), fn(tool) {
      tool.definition.name == "start_background_task"
    })
  let assert Error(core.InvalidArguments(reason)) =
    start.run("{\"tool\":\"background_result\",\"arguments\":{}}")
  assert string.starts_with(reason, background.late_tool_explained)
  assert string.ends_with(reason, "Available tools: fast")
}

@target(erlang)
fn get_job(id: String, call_id: String) -> core.ModelOutput {
  core.ModelOutput(
    "",
    [
      core.ToolCall(
        id: call_id,
        name: "get_background_task",
        arguments: "{\"job_id\":\"" <> id <> "\"}",
        complete: True,
      ),
    ],
    core.ToolUse,
  )
}

@target(erlang)
fn int_text(value: Int) -> String {
  int.to_string(value)
}

// ---------------------------------------------------------------------------

@target(erlang)
type Seen {
  Seen(
    sent: List(String),
    saved: List(core.Message),
    saves: List(List(core.Message)),
    /// The message each one sent quoted, in the same order as `sent`.
    quotes: List(Int),
  )
}

@target(erlang)
fn serve_once(
  model: runtime.Model,
  tools: List(runtime.Tool),
  inputs: List(String),
) -> Seen {
  serve_with(model, tools, inputs, 4, 2000)
}

@target(erlang)
fn serve_with(
  model: runtime.Model,
  tools: List(runtime.Tool),
  inputs: List(String),
  max_turns: Int,
  wait: Int,
) -> Seen {
  serve_driven(model, tools, inputs, max_turns, wait, serve.synchronous)
}

@target(erlang)
/// Serve `inputs` to a frontend that records what it is sent, with a store
/// that keeps every save, performing each run with `driver`.
fn serve_driven(
  model: runtime.Model,
  tools: List(runtime.Tool),
  inputs: List(String),
  max_turns: Int,
  wait: Int,
  driver: serve.Driver,
) -> Seen {
  let sent = process.new_subject()
  let quotes = process.new_subject()
  let memory = memory_store.new()
  serve.run_with_wait(
    serve.Options(
      engine: serve.Engine(
        whole: model,
        streamed: fn(_, _) { model },
        tools: tools,
        agents: [],
        driver: driver,
        max_turns: max_turns,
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
    wait,
    recording(sent, quotes),
    inputs,
  )
  let saves =
    list.map(memory_store.saves(memory), fn(session) { session.messages })
  Seen(
    sent: list.reverse(drain(sent, [])),
    saved: list.last(saves) |> unwrap_or([]),
    saves: saves,
    quotes: list.reverse(drain(quotes, [])),
  )
}

@target(erlang)
fn unwrap_or(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

@target(erlang)
/// A frontend that hands over `inputs` and records what it is sent.
///
/// `/continue` is handed over only once a turn has been reported as stopped at
/// the limit, the way a person sends it: turns run in processes of their own,
/// and a `/continue` read while that turn is still running has nothing to
/// resume yet.
fn recording(
  sent: Subject(String),
  quotes: Subject(Int),
) -> frontend.Frontend(List(String)) {
  let limits = process.new_subject()
  frontend.Frontend(
    name: "recording",
    receive: fn(queue) {
      case queue {
        [] -> #([], frontend.Closed)
        [line, ..rest] -> {
          // `later:` hands the rest of the line over half a second after it
          // is asked for, the way a person answers after a pause.
          let line = case line {
            "/continue" -> {
              let assert Ok(Nil) = process.receive(limits, 5000)
              line
            }
            "later:" <> later -> {
              process.sleep(800)
              later
            }
            _ -> line
          }
          #(
            rest,
            frontend.Received(frontend.incoming(
              // Every input is message 9, so a quote of it can be seen.
              conversation: frontend.Conversation(
                ..frontend.conversation(id: "c", label: "c"),
                reply_to: 9,
              ),
              body: frontend.body_of(line),
            )),
          )
        }
      }
    },
    reply: frontend.Whole(
      status: fn(_, _) { Nil },
      send: fn(conversation, text) {
        process.send(quotes, conversation.reply_to)
        process.send(sent, text)
      },
      limit: 0,
    ),
    notify: fn(_conversation, notice) {
      case notice {
        frontend.Problem(reason) ->
          case string.starts_with(reason, "reached the turn limit") {
            True -> process.send(limits, Nil)
            False -> panic as reason
          }
        frontend.Note(_) -> Nil
      }
    },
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
/// The history invariant a provider holds a request to: every call is
/// followed by its results, before anything else.
fn paired(messages: List(core.Message)) -> Bool {
  case messages {
    [] -> True
    [core.AssistantMessage(_, [_, ..] as calls), ..rest] -> {
      let wanted = set.from_list(list.map(calls, fn(call) { call.id }))
      let #(results, after) =
        list.split_while(rest, fn(message) {
          case message {
            core.ToolResultMessage(..) -> True
            _ -> False
          }
        })
      let answered =
        set.from_list(
          list.filter_map(results, fn(message) {
            case message {
              core.ToolResultMessage(tool_call_id:, ..) -> Ok(tool_call_id)
              _ -> Error(Nil)
            }
          }),
        )
      answered == wanted && paired(after)
    }
    [core.ToolResultMessage(..), ..] -> False
    [_, ..rest] -> paired(rest)
  }
}

@target(erlang)
/// A model that walks a script, one output per invocation, counted by the
/// assistant messages already in the history.
fn scripted(outputs: List(core.ModelOutput)) -> runtime.Model {
  fn(history, _declared) {
    let answered =
      list.count(history, fn(message) {
        case message {
          core.AssistantMessage(..) -> True
          _ -> False
        }
      })
    case list.drop(outputs, answered) {
      [output, ..] -> Ok(output)
      [] -> Error("the script ran out")
    }
  }
}

@target(erlang)
fn calls(content: String, calls: List(core.ToolCall)) -> core.ModelOutput {
  core.ModelOutput(content, calls, core.ToolUse)
}

@target(erlang)
fn answer(content: String) -> core.ModelOutput {
  core.ModelOutput(content, [], core.EndTurn)
}

@target(erlang)
fn call(id: String, name: String) -> core.ToolCall {
  core.ToolCall(id: id, name: name, arguments: "{}", complete: True)
}

@target(erlang)
fn instant(name: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(name, name, "{\"type\":\"object\"}"),
    run: fn(_arguments) { Ok(name <> " done") },
  )
}

@target(erlang)
fn sleeping(name: String, milliseconds: Int, output: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(name, name, "{\"type\":\"object\"}"),
    run: fn(_arguments) {
      process.sleep(milliseconds)
      Ok(output)
    },
  )
}

@target(erlang)
fn describe(message: core.Message) -> String {
  case message {
    core.SystemMessage(content) -> "system:" <> content
    core.UserMessage(content) -> "user:" <> content
    core.AssistantMessage(content, []) -> "assistant:" <> content
    core.AssistantMessage(_, calls) ->
      "assistant:" <> string.join(list.map(calls, fn(call) { call.name }), ",")
    core.ToolResultMessage(tool_call_id:, content:, ..) ->
      "tool:" <> tool_call_id <> "=" <> content
  }
}

@target(erlang)
pub fn calls_collected_at_once_each_get_their_own_result_test() {
  // The process driver collects the calls of a turn at the same time, so the
  // runner is asked for several results of one turn at once. Each of them has
  // to get its own result, in time.
  let model =
    scripted([
      calls("", [call("a", "slow"), call("b", "fast"), call("c", "medium")]),
      answer("all done"),
    ])
  let started = monotonic_time(Millisecond)
  let seen =
    serve_driven(
      model,
      [
        sleeping("slow", 300, "slow done"),
        instant("fast"),
        sleeping("medium", 100, "medium done"),
      ],
      ["go"],
      4,
      2000,
      processes.driver(deadline: 4000, timeout: 20_000),
    )

  assert monotonic_time(Millisecond) - started < 1500
  assert seen.sent == ["all done"]
  assert list.map(seen.saved, describe)
    == [
      "user:go",
      "assistant:slow,fast,medium",
      "tool:a=slow done",
      "tool:b=fast done",
      "tool:c=medium done",
      "assistant:all done",
    ]
}

@target(erlang)
type TimeUnit {
  Millisecond
}

@target(erlang)
@external(erlang, "erlang", "monotonic_time")
fn monotonic_time(unit: TimeUnit) -> Int
