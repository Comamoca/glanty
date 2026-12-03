//// Three agents, each in its own process, driven by stub models.
////
//// No network: every model here is a function, so the run is reproducible and
//// what it shows is the shape of the delegation, not a model's wording. The
//// supervisor delegates to `researcher` and then to `scribe`; the researcher
//// delegates again, to `counter`, so the tree is three levels deep.
////
//// Run it with:
////   gleam run -m glanty_otp/demo

import glanty/core
import glanty/runtime
import glanty_otp
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string

pub fn main() -> Nil {
  let tree =
    glanty_otp.from_sync(
      runtime.traced(supervisor(), fn(line) { io.println("  " <> line) }),
      deadline: 2000,
    )

  io.println("-- the tree ----------------------------------------------")
  list.each(outline(supervisor(), 0), io.println)

  io.println("\n-- the run -----------------------------------------------")
  io.println("parent process: " <> string.inspect(process.self()))
  case
    glanty_otp.run(tree, [core.UserMessage("do the thing")], timeout: 10_000)
  {
    Error(reason) -> io.println("failed: " <> reason)
    Ok(run) -> {
      io.println("\n-- the parent's history ----------------------------------")
      list.each(transcript(run), io.println)
      io.println("\n" <> runtime.summary(run))
    }
  }
}

/// The agent tree, as one nested value.
fn supervisor() -> runtime.Config {
  runtime.Config(
    model: supervisor_model,
    tools: [],
    agents: [
      runtime.Agent(
        definition: core.AgentDefinition(
          "researcher",
          "Delegate research",
          "{\"type\":\"object\",\"properties\":{\"task\":{\"type\":\"string\"}}}",
        ),
        // A child with a child of its own: delegation nests.
        config: runtime.Config(
          model: researcher_model,
          tools: [where_tool()],
          agents: [
            runtime.Agent(
              definition: core.AgentDefinition(
                "counter",
                "Count characters",
                "{\"type\":\"object\"}",
              ),
              config: runtime.solo(
                model: counter_model,
                tools: [where_tool()],
                max_turns: 3,
              ),
            ),
          ],
          max_turns: 4,
        ),
      ),
      runtime.Agent(
        definition: core.AgentDefinition(
          "scribe",
          "Delegate writing",
          "{\"type\":\"object\"}",
        ),
        // This one is told to do something it has no tool for, so it gives up
        // and the parent carries on regardless.
        config: runtime.solo(model: scribe_model, tools: [], max_turns: 2),
      ),
    ],
    max_turns: 6,
  )
}

// --- The models --------------------------------------------------------------
//
// Each decides from the history alone: how many assistant turns have happened
// so far, and what came back last.

/// Delegates twice, then reports both answers.
fn supervisor_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  case turns(history), list.last(history) {
    0, _ -> Ok(asks("d1", "researcher", "{\"task\":\"Where did you run?\"}"))
    1, _ -> Ok(asks("d2", "scribe", "{\"task\":\"Write it\"}"))
    _, Ok(core.ToolResultMessage(content:, failed:, ..)) ->
      Ok(
        says(case failed {
          True ->
            "scribe declined ("
            <> content
            <> "), so using only the researcher's report"
          False -> "Summary: " <> content
        }),
      )
    _, _ -> Error("unexpected history")
  }
}

/// Runs its own tool, delegates to the counter, then answers.
fn researcher_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  case turns(history) {
    0 -> Ok(asks("r1", "where", "{}"))
    1 -> Ok(asks("r2", "counter", "{\"text\":\"gleam\"}"))
    _ ->
      Ok(says(
        history
        |> results
        |> string.join(" / "),
      ))
  }
}

/// The deepest agent: one tool call, then an answer.
fn counter_model(
  history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  case turns(history) {
    0 -> Ok(asks("c1", "where", "{}"))
    _ -> Ok(says("counter is a separate process too " <> last_result(history)))
  }
}

/// Has no tool for what it was asked, and says so by answering nothing, which
/// the loop reports as a failure rather than passing an empty result up.
fn scribe_model(
  _history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  Ok(says(""))
}

/// The one tool in the demo: it reports the process it ran in, which is how the
/// output shows that each agent got one of its own.
fn where_tool() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "where",
      description: "Returns the process it runs in",
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(_arguments) { Ok(string.inspect(process.self())) },
  )
}

// --- Rendering ---------------------------------------------------------------

/// The tree as indented lines, without running anything.
fn outline(config: runtime.Config, depth: Int) -> List(String) {
  list.flat_map(config.agents, fn(agent) {
    let tools =
      runtime.definitions(agent.config.tools)
      |> list.map(fn(tool) { tool.name })
      |> string.join(", ")
    let line =
      string.repeat("  ", depth)
      <> "- "
      <> agent.definition.name
      <> " (tools: "
      <> case tools {
        "" -> "none"
        some -> some
      }
      <> ", max_turns: "
      <> int.to_string(agent.config.max_turns)
      <> ")"
    [line, ..outline(agent.config, depth + 1)]
  })
}

fn transcript(run: core.Run) -> List(String) {
  list.map(run.history, fn(message) {
    case message {
      core.SystemMessage(content) -> "system:    " <> content
      core.UserMessage(content) -> "user:      " <> content
      core.AssistantMessage(content, []) -> "assistant: " <> content
      core.AssistantMessage(_, calls) ->
        "assistant: delegates "
        <> string.join(list.map(calls, fn(call) { call.name }), ", ")
      core.ToolResultMessage(name:, content:, failed: True, ..) ->
        "failed!    " <> name <> ": " <> content
      core.ToolResultMessage(name:, content:, ..) ->
        "result:    " <> name <> ": " <> content
    }
  })
}

// --- Reading the history -----------------------------------------------------

fn turns(history: List(core.Message)) -> Int {
  list.count(history, fn(message) {
    case message {
      core.AssistantMessage(..) -> True
      _ -> False
    }
  })
}

fn results(history: List(core.Message)) -> List(String) {
  list.filter_map(history, fn(message) {
    case message {
      core.ToolResultMessage(content:, ..) -> Ok(content)
      _ -> Error(Nil)
    }
  })
}

fn last_result(history: List(core.Message)) -> String {
  case list.last(results(history)) {
    Ok(content) -> content
    Error(Nil) -> "(no result)"
  }
}

fn asks(id: String, name: String, arguments: String) -> core.ModelOutput {
  core.ModelOutput("", [core.ToolCall(id, name, arguments, True)], core.ToolUse)
}

fn says(content: String) -> core.ModelOutput {
  core.ModelOutput(content, [], core.EndTurn)
}
