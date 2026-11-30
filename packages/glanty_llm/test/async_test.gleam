//// The promise driver runs the tool calls of one turn at the same time.

@target(javascript)
import glanty/core
@target(javascript)
import glanty_llm/async
@target(javascript)
import gleam/javascript/promise.{type Promise}
@target(javascript)
import gleam/list

@target(javascript)
@external(javascript, "./async_test_ffi.mjs", "now")
fn now() -> Int

@target(javascript)
fn waits(name: String, milliseconds: Int) -> async.Tool {
  async.Tool(
    definition: core.ToolDefinition(name, "for tests", "{}"),
    run: fn(_arguments) {
      promise.wait(milliseconds)
      |> promise.map(fn(_) { Ok(name <> " done") })
    },
  )
}

@target(javascript)
fn scripted(outputs: List(Result(core.ModelOutput, String))) -> async.Model {
  fn(history, _declared) {
    let turn =
      list.count(history, fn(message) {
        case message {
          core.AssistantMessage(..) -> True
          _ -> False
        }
      })
    promise.resolve(case list.drop(outputs, turn) {
      [output, ..] -> output
      [] -> Error("script exhausted")
    })
  }
}

@target(javascript)
fn results(run: core.Run) -> List(String) {
  list.filter_map(run.history, fn(message) {
    case message {
      core.ToolResultMessage(content:, ..) -> Ok(content)
      _ -> Error(Nil)
    }
  })
}

@target(javascript)
pub fn a_turns_tools_run_at_the_same_time_test() -> Promise(Nil) {
  let model =
    scripted([
      Ok(core.ModelOutput(
        "",
        [
          core.ToolCall("c1", "slow", "{}", True),
          core.ToolCall("c2", "fast", "{}", True),
          core.ToolCall("c3", "slow2", "{}", True),
        ],
        core.ToolUse,
      )),
      Ok(core.ModelOutput("all back", [], core.EndTurn)),
    ])
  let tools = [waits("slow", 200), waits("fast", 0), waits("slow2", 200)]
  let started = now()

  use run <- promise.map(
    async.run(async.solo(model:, tools:, max_turns: 4), [core.UserMessage("go")]),
  )
  // one after another this would take 400ms
  assert now() - started < 350
  assert run.stop == core.Completed("all back")
  // recorded in the order the model listed them, not the order they finished
  assert results(run) == ["slow done", "fast done", "slow2 done"]
}
