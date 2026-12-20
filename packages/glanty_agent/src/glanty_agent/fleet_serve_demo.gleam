//// Three agents, each with a frontend of its own, each delegating to a sub
//// agent.
////
////     root process (main)
////     |
////     -- serve.run(frontend "alpha") -- planner ----- researcher
////     -- serve.run(frontend "beta")  -- reviewer ---- critic
////     -- serve.run(frontend "gamma") -- archivist --- indexer
////
//// `serve.run` is a blocking loop that owns its process, so attaching a
//// frontend to each agent is a matter of spawning it three times. Nothing in
//// the driver had to learn about the fan-out.
////
//// Each agent is served with the driver from `glanty_agent/processes`, so the
//// sub agents are not run in place: every one of them gets a process of its
//// own, linked to the agent that delegated to it. The pids printed below show
//// it — each child reports a pid that is neither the root's nor its parent's.
////
//// What each frontend gets is the top of its own tree. A delegation is one
//// tool result inside a turn, so the frontend is sent one finished answer; it
//// is told `Working(name)` while the child runs, which is what keeps a chat
//// app's typing indicator alive across a delegation that takes many turns.
////
//// The frontends here are stubs that feed one message and collect what comes
//// back, because the terminal frontend cannot be used three times over: there
//// is one stdin to read. A real fan-out gives each agent a frontend with its
//// own channel — three Telegram chats, three sockets.
////
//// No network: every model is a function. Erlang only, for the processes.
////
//// Run it with:
////   gleam run -m glanty_agent/fleet_serve_demo

@target(erlang)
import glanty/core

@target(erlang)
import glanty/runtime

@target(erlang)
import glanty_agent/frontend

@target(erlang)
import glanty_agent/history

@target(erlang)
import glanty_agent/processes

@target(erlang)
import glanty_agent/serve

@target(erlang)
import gleam/erlang/process

@target(erlang)
import gleam/io

@target(erlang)
import gleam/list

@target(erlang)
import gleam/string

@target(erlang)
/// How long each sub agent pretends to work, in milliseconds.
const work = 300

@target(erlang)
/// What one agent answered, reported back to the root by its frontend.
type Answer {
  Answer(frontend: String, text: String, statuses: List(String))
}

@target(erlang)
pub fn main() -> Nil {
  io.println("root process: " <> string.inspect(process.self()))

  // The root hears from the frontends through one subject, so the answers
  // arrive as they are produced rather than in the order they were started.
  let answers = process.new_subject()

  let agents = [
    #("alpha", "planner", "researcher"),
    #("beta", "reviewer", "critic"),
    #("gamma", "archivist", "indexer"),
  ]

  let pids =
    list.map(agents, fn(entry) {
      let #(channel, agent, child) = entry
      // Unlinked, so one agent failing does not take the root or its siblings
      // with it.
      process.spawn_unlinked(fn() {
        let sent = process.new_subject()
        let statuses = process.new_subject()
        serve.run(
          options(agent, child),
          reporting_frontend(channel, sent, statuses),
          ["report back"],
        )
        // Read once serving has returned: the turn runs in a process of its
        // own, and only then is it certainly finished.
        process.send(
          answers,
          Answer(
            frontend: channel,
            text: case drain(sent, []) {
              [text, ..] -> text
              [] -> "(nothing was sent)"
            },
            statuses: list.map(drain(statuses, []), frontend.status_text),
          ),
        )
      })
    })

  list.each(list.zip(agents, pids), fn(pair) {
    let #(#(channel, agent, child), pid) = pair
    io.println(
      "  "
      <> channel
      <> " -> "
      <> agent
      <> " -> "
      <> child
      <> "   in "
      <> string.inspect(pid),
    )
  })

  io.println(
    "\none process per agent, because serve.run owns the process it is called",
  )
  io.println(
    "in; one more per child, because these are served with the driver from",
  )
  io.println(
    "glanty_agent/processes. Each child reports its own pid below, which is",
  )
  io.println("neither this process nor the agent's.")

  io.println("\n-- what each frontend was sent --------------------------")
  list.each(collect(answers, list.length(agents), []), fn(answer) {
    io.println(answer.frontend <> ": " <> answer.text)
    io.println(
      "  statuses: " <> string.join(list.reverse(answer.statuses), " -> "),
    )
  })
}

@target(erlang)
/// Gather one answer per agent, in the order they finish.
fn collect(
  answers: process.Subject(Answer),
  remaining: Int,
  seen: List(Answer),
) -> List(Answer) {
  case remaining <= 0 {
    True -> list.reverse(seen)
    False ->
      case process.receive(answers, 5000) {
        Ok(answer) -> collect(answers, remaining - 1, [answer, ..seen])
        Error(Nil) -> list.reverse(seen)
      }
  }
}

// --- One agent ---------------------------------------------------------------

@target(erlang)
/// What the driver needs: an engine that delegates, and a history store.
fn options(agent: String, child: String) -> serve.Options {
  serve.Options(
    engine: serve.Engine(
      whole: manager_model(agent, child),
      // These frontends do not stream, so this is never reached; the contract
      // still has to be satisfied.
      streamed: fn(_on_delta, _on_end) { manager_model(agent, child) },
      tools: [],
      agents: [sub_agent(child)],
      // The driver that gives the sub agent a process of its own. `deadline`
      // caps one request at every level; `timeout` caps the whole turn.
      driver: processes.driver(deadline: 4000, timeout: 20_000),
      max_turns: 4,
      compaction: core.CompactionConfig(
        context_window: 1_000_000,
        reserve_tokens: 0,
        keep_recent_tokens: 1_000_000,
      ),
      memory_enabled: False,
    ),
    history: fn(_conversation) { in_memory() },
    memory: fn(_conversation) { "" },
    prompt: "You are " <> agent,
    max_failures: 1,
  )
}

@target(erlang)
/// The sub agent this one delegates to.
fn sub_agent(name: String) -> runtime.Agent {
  runtime.Agent(
    definition: core.AgentDefinition(
      name: name,
      description: "subcontractor",
      parameters: "{\"type\":\"object\"}",
    ),
    config: runtime.solo(model: worker_model, tools: [], max_turns: 2),
  )
}

@target(erlang)
/// Delegates once, then reports what the child said and where it ran.
fn manager_model(agent: String, child: String) -> runtime.Model {
  fn(history, _declared) {
    case list.last(history) {
      Ok(core.UserMessage(_)) ->
        Ok(core.ModelOutput(
          "",
          [core.ToolCall(agent <> "_1", child, "{}", True)],
          core.ToolUse,
        ))
      Ok(core.ToolResultMessage(content:, ..)) ->
        Ok(core.ModelOutput(
          agent <> " delegated to " <> child <> " → " <> content,
          [],
          core.EndTurn,
        ))
      _ -> Error("unexpected history")
    }
  }
}

@target(erlang)
/// The sub agent: works, then reports the process it worked in.
///
/// That is a process of its own, linked to the agent that delegated to it,
/// because these agents are served with the driver from
/// `glanty_agent/processes`. Its pid is therefore neither the root's nor its
/// parent's — and it is one level deeper still, since the driver also gives
/// each model call a worker of its own.
fn worker_model(
  _history: List(core.Message),
  _declared: List(core.ToolDefinition),
) -> Result(core.ModelOutput, String) {
  process.sleep(work)
  Ok(core.ModelOutput(
    "done (ran in " <> string.inspect(process.self()) <> ")",
    [],
    core.EndTurn,
  ))
}

@target(erlang)
/// A store that keeps nothing: this demo is about the fan-out, not persistence.
fn in_memory() -> history.HistoryStore {
  history.whole(load: fn() { Ok(core.Session([], [])) }, save: fn(_session) {
    Ok(Nil)
  })
}

// --- One frontend ------------------------------------------------------------

@target(erlang)
/// A `Whole` frontend that asks once and passes on what it is sent.
///
/// `Whole` rather than `Streamed` because that is the interesting case for
/// delegation: it is the kind that has to be told the agent is still working.
fn reporting_frontend(
  channel: String,
  sent: process.Subject(String),
  statuses: process.Subject(frontend.Status),
) -> frontend.Frontend(List(String)) {
  frontend.Frontend(
    name: channel,
    receive: fn(queue) {
      case queue {
        [] -> #(queue, frontend.Closed)
        [line, ..rest] -> #(
          rest,
          frontend.Received(frontend.incoming(
            conversation: frontend.conversation(id: channel, label: channel),
            body: frontend.body_of(line),
          )),
        )
      }
    },
    reply: frontend.Whole(
      status: fn(_conversation, status) {
        process.send(statuses, status)
        Nil
      },
      send: fn(_conversation, text) {
        process.send(sent, text)
        Nil
      },
      limit: 0,
    ),
    notify: fn(_conversation, notice) {
      io.println(channel <> " notice: " <> frontend.notice_text(notice))
    },
  )
}

@target(erlang)
/// Everything queued on a subject, most recent first.
fn drain(subject: process.Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(value) -> drain(subject, [value, ..seen])
    Error(Nil) -> seen
  }
}
