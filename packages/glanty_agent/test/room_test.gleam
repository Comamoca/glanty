//// Tests for a room of agents, run for real: every agent is a process, the
//// mailbox is the one the program uses, and only the model and the chat are
//// scripted.
////
//// The chat is a `Channel` whose input is a subject the test writes to and
//// whose output is a subject the test reads, so a test is a conversation: a
//// person says something in the group, and the test reads what each agent said
//// back. Agents that speak to each other do it through `peer_mailbox`, and
//// that is the part under test.
////
//// Erlang only, because processes are.

@target(erlang)
import glanty/core

@target(erlang)
import glanty/runtime

@target(erlang)
import glanty_agent/frontend

@target(erlang)
import glanty_agent/history

@target(erlang)
import glanty_agent/peer

@target(erlang)
import glanty_agent/peer_mailbox

@target(erlang)
import glanty_agent/room

@target(erlang)
import glanty_agent/serve

@target(erlang)
import gleam/erlang/process.{type Pid, type Subject}

@target(erlang)
import gleam/int

@target(erlang)
import gleam/list

@target(erlang)
import gleam/option

@target(erlang)
import gleam/string

// ---------------------------------------------------------------------------
// Scaffolding
// ---------------------------------------------------------------------------

@target(erlang)
/// What an agent said into the chat: who, where, and what.
type Said {
  Said(agent: String, chat: String, text: String)
}

@target(erlang)
/// The group, as seen from one agent: a way to talk into it, once the agent has
/// started listening.
type Ear {
  Ear(announced: Subject(Subject(frontend.Poll)))
}

@target(erlang)
fn channel(name: String, said: Subject(Said), ear: Ear) -> room.Channel {
  room.Channel(
    listen: fn(deliver) {
      process.spawn(fn() {
        // The subject belongs to this process, which is the one that reads it.
        let inbox = process.new_subject()
        process.send(ear.announced, inbox)
        forward(inbox, deliver)
      })
    },
    status: fn(_conversation, _status) { Nil },
    send: fn(conversation, text) {
      process.send(said, Said(name, conversation.id, text))
    },
    notify: fn(conversation, notice) {
      process.send(
        said,
        Said(name, conversation.id, "NOTICE " <> frontend.notice_text(notice)),
      )
    },
    // A reaction is not a line in the chat, so it is recorded apart from them.
    react: fn(conversation, emoji) {
      process.send(
        said,
        Said(
          name,
          conversation.id,
          "REACT " <> emoji <> " on " <> int.to_string(conversation.reply_to),
        ),
      )
    },
  )
}

@target(erlang)
fn forward(
  inbox: Subject(frontend.Poll),
  deliver: fn(frontend.Poll) -> Nil,
) -> Nil {
  deliver(process.receive_forever(inbox))
  forward(inbox, deliver)
}

@target(erlang)
fn engine(model: runtime.Model, tools: List(runtime.Tool)) -> serve.Engine {
  serve.Engine(
    whole: model,
    streamed: fn(_on_delta, _on_end) { model },
    tools: tools,
    agents: [],
    driver: serve.synchronous,
    max_turns: 4,
    compaction: core.CompactionConfig(
      context_window: 1_000_000,
      reserve_tokens: 0,
      keep_recent_tokens: 1_000_000,
    ),
    memory_enabled: False,
  )
}

@target(erlang)
fn agent(
  name: String,
  model: runtime.Model,
  tools: List(runtime.Tool),
  said: Subject(Said),
  ear: Ear,
) -> room.Agent {
  room.Agent(
    name: name,
    channel: channel(name, said, ear),
    options: serve.Options(
      engine: engine(model, tools),
      history: fn(_conversation) {
        history.whole(
          load: fn() { Ok(core.Session([], [])) },
          save: fn(_session) { Ok(Nil) },
        )
      },
      memory: fn(_conversation) { "" },
      prompt: "you are " <> name,
      max_failures: 1,
    ),
  )
}

@target(erlang)
fn fast() -> room.Supervision {
  room.Supervision(max_restarts: 3, backoff_ms: 20)
}

@target(erlang)
fn tool(name: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: name,
      description: name,
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(_arguments) { Ok("done") },
  )
}

@target(erlang)
/// A person in the group, speaking to the agent.
fn person_says(text: String) -> frontend.Poll {
  frontend.Received(frontend.Incoming(
    conversation: frontend.Conversation(
      id: "-100",
      label: "Studio",
      thread: 0,
      reply_to: 7,
      route: "",
    ),
    body: frontend.Say(text),
    sender: frontend.Sender(id: "1", name: "yuki", origin: frontend.Human),
    audience: frontend.Group(addressed: True),
  ))
}

@target(erlang)
/// The next thing an agent said in the room, other than progress on the
/// `ask_peer` call it makes: these tests are about what the agents answer.
fn hear(said: Subject(Said), within: Int) -> Said {
  let assert Ok(heard) = process.receive(said, within)
  case
    string.starts_with(heard.text, "working on: ask_peer")
    || string.starts_with(heard.text, "REACT ")
    || string.starts_with(heard.text, "ask_peer finished")
    || string.starts_with(heard.text, "ask_peer failed: ")
  {
    True -> hear(said, within)
    False -> heard
  }
}

@target(erlang)
fn silence(said: Subject(Said), within: Int) -> Nil {
  case process.receive(said, within) {
    Ok(Said(_, _, "REACT " <> _)) -> silence(said, within)
    Ok(Said(agent, _, text)) ->
      panic as { agent <> " said something unexpected: " <> text }
    Error(Nil) -> Nil
  }
}

@target(erlang)
/// The next reaction, passing over anything said before it.
fn hear_reaction(said: Subject(Said), within: Int) -> Said {
  let assert Ok(heard) = process.receive(said, within)
  case string.starts_with(heard.text, "REACT ") {
    True -> heard
    False -> hear_reaction(said, within)
  }
}

@target(erlang)
fn ask(name: String, message: String) -> core.ModelOutput {
  core.ModelOutput(
    "",
    [
      core.ToolCall(
        id: "ask-" <> name,
        name: "ask_peer",
        arguments: "{\"name\":\""
          <> name
          <> "\",\"message\":\""
          <> message
          <> "\"}",
        complete: True,
      ),
    ],
    core.ToolUse,
  )
}

@target(erlang)
fn say(text: String) -> Result(core.ModelOutput, String) {
  Ok(core.ModelOutput(text, [], core.EndTurn))
}

@target(erlang)
fn last_text(history: List(core.Message)) -> String {
  case list.last(history) {
    Ok(core.UserMessage(text)) -> text
    Ok(core.ToolResultMessage(content:, ..)) -> content
    _ -> ""
  }
}

@target(erlang)
fn names(declared: List(core.ToolDefinition)) -> String {
  declared
  |> list.map(fn(definition) { definition.name })
  |> string.join(",")
}

@target(erlang)
/// Start a room of two. `alpha` is the one the person talks to.
fn pair(
  alpha_model: runtime.Model,
  beta_model: runtime.Model,
  limits: peer.Limits,
) -> #(room.Fleet, Subject(Said), Subject(Subject(frontend.Poll))) {
  pair_supervised(alpha_model, beta_model, limits, fast())
}

@target(erlang)
fn pair_supervised(
  alpha_model: runtime.Model,
  beta_model: runtime.Model,
  limits: peer.Limits,
  supervision: room.Supervision,
) -> #(room.Fleet, Subject(Said), Subject(Subject(frontend.Poll))) {
  let said = process.new_subject()
  let alpha_ear = Ear(process.new_subject())
  let beta_ear = Ear(process.new_subject())
  let tools = [tool("read_file"), tool("run_shell")]
  let assert Ok(fleet) =
    room.start(
      [
        agent("alpha", alpha_model, tools, said, alpha_ear),
        agent("beta", beta_model, tools, said, beta_ear),
      ],
      limits,
      supervision,
    )
  #(fleet, said, alpha_ear.announced)
}

@target(erlang)
/// Speak into alpha's group once it is listening.
fn talk(announced: Subject(Subject(frontend.Poll)), text: String) -> Nil {
  let assert Ok(inbox) = process.receive(announced, 2000)
  process.send(inbox, person_says(text))
}

// ---------------------------------------------------------------------------
// Asking a peer
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_peer_asked_for_help_has_only_the_tools_a_peer_gets_test() {
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "Answer to your request") {
      // What beta reported having is forwarded to the group verbatim.
      True -> say(text)
      False ->
        case string.contains(text, "ask beta about") {
          True -> Ok(ask("beta", "what tools do you have?"))
          False -> say("I asked beta")
        }
    }
  }
  let beta = fn(_history, declared) { say("beta has: " <> names(declared)) }
  let #(fleet, said, announced) = pair(alpha, beta, peer.default_limits())

  talk(announced, "ask beta about its tools")
  assert hear(said, 3000).text == "I asked beta"
  let forwarded = hear(said, 3000).text
  // Read-only, plus the way to ask: no shell, though alpha's person has one.
  assert string.contains(forwarded, "beta has: read_file,ask_peer")
  assert !string.contains(forwarded, "run_shell")
  room.stop(fleet)
}

@target(erlang)
pub fn asking_for_an_agent_that_is_not_there_fails_the_call_test() {
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "ask nobody") {
      True -> Ok(ask("nobody", "hello?"))
      False -> say("tool said: " <> text)
    }
  }
  let #(fleet, said, announced) =
    pair(alpha, fn(_h, _d) { say("unused") }, peer.default_limits())
  talk(announced, "ask nobody")
  let reply = hear(said, 3000).text
  assert string.contains(reply, "there is no agent called nobody")
  assert string.contains(reply, "the others here are beta")
  room.stop(fleet)
}

// ---------------------------------------------------------------------------
// It stops
// ---------------------------------------------------------------------------

@target(erlang)
pub fn two_agents_cannot_hand_a_question_back_and_forth_forever_test() {
  // Alpha asks beta again every time it hears back. Without a limit this never
  // ends; with one, the third request is refused and alpha is told why.
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "Request alpha-") {
      True -> say("asked again")
      False ->
        case string.contains(text, "limit of 2 hops") {
          True -> say("stopped: " <> text)
          False -> Ok(ask("beta", "again"))
        }
    }
  }
  let beta = fn(_history, _declared) { say("answer") }
  let limits = peer.Limits(..peer.default_limits(), max_hops: 2)
  let #(fleet, said, announced) = pair(alpha, beta, limits)
  talk(announced, "start")

  assert hear(said, 3000).text == "asked again"
  assert hear(said, 3000).text == "asked again"
  let stopped = hear(said, 3000).text
  assert string.contains(stopped, "stopped:")
  assert string.contains(stopped, "limit of 2 hops")
  // And that is the end of it: nothing keeps going in the background.
  silence(said, 500)
  room.stop(fleet)
}

@target(erlang)
pub fn a_request_nobody_answers_is_reported_lost_and_a_late_answer_is_ignored_test() {
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "No answer came from beta") {
      True -> say("beta did not answer")
      False ->
        case string.contains(text, "Answer to your request") {
          True -> say("acted on a late answer")
          False ->
            case string.contains(text, "ask beta") {
              True -> Ok(ask("beta", "hello"))
              False -> say("I asked beta")
            }
        }
    }
  }
  // Beta takes far longer than alpha will wait.
  let beta = fn(_history, _declared) {
    process.sleep(900)
    say("too late")
  }
  let limits = peer.Limits(..peer.default_limits(), timeout_ms: 300)
  let #(fleet, said, announced) = pair(alpha, beta, limits)
  talk(announced, "ask beta")

  assert hear(said, 3000).text == "I asked beta"
  assert hear(said, 3000).text == "beta did not answer"
  // Beta's answer does arrive, later. Nobody is waiting for it any more, so it
  // is not turned into a message in the group.
  silence(said, 1500)
  room.stop(fleet)
}

// ---------------------------------------------------------------------------
// The mailbox
// ---------------------------------------------------------------------------

@target(erlang)
fn envelope(to: String) -> peer.Envelope {
  peer.Envelope(
    id: "i",
    chain: "c",
    from: "x",
    to: to,
    hops: 1,
    kind: peer.Ask,
    body: "b",
    context: "-1",
  )
}

@target(erlang)
pub fn sending_to_an_agent_that_is_not_running_is_refused_test() {
  let directory = peer_mailbox.directory(["up", "down"])
  let assert Ok(Nil) = peer_mailbox.register(directory, "up")
  assert peer_mailbox.send(directory, envelope("down"))
    == Error("down is not running")
  assert peer_mailbox.send(directory, envelope("ghost"))
    == Error("there is no agent called ghost")
  assert peer_mailbox.send(directory, envelope("up")) == Ok(Nil)
}

@target(erlang)
pub fn a_request_is_settled_once_and_only_once_test() {
  let ledger = peer_mailbox.new_ledger()
  let pending =
    peer.Pending(
      id: "p1",
      to: "beta",
      chain: "c",
      hops: 1,
      conversation: frontend.conversation(id: "-1", label: "x"),
      origin: peer.Fresh,
      deadline: 100,
    )
  peer_mailbox.expect(ledger, pending)
  assert peer_mailbox.settle(ledger, "p1") == Ok(pending)
  assert peer_mailbox.settle(ledger, "p1") == Error(Nil)
}

@target(erlang)
pub fn a_request_past_its_deadline_is_taken_exactly_once_test() {
  let ledger = peer_mailbox.new_ledger()
  let pending =
    peer.Pending(
      id: "p1",
      to: "beta",
      chain: "c",
      hops: 1,
      conversation: frontend.conversation(id: "-1", label: "x"),
      origin: peer.Fresh,
      deadline: 100,
    )
  peer_mailbox.expect(ledger, pending)
  assert peer_mailbox.next_expired(ledger, 99) == option.None
  assert peer_mailbox.next_expired(ledger, 100) == option.Some(pending)
  assert peer_mailbox.next_expired(ledger, 100) == option.None
}

@target(erlang)
pub fn a_blocked_chain_unblocks_by_itself_test() {
  let ledger = peer_mailbox.new_ledger()
  assert peer_mailbox.blocked_until(ledger, "c", 0) == option.None
  peer_mailbox.block(ledger, "c", 500)
  assert peer_mailbox.blocked_until(ledger, "c", 100) == option.Some(500)
  assert peer_mailbox.blocked_until(ledger, "c", 500) == option.None
  // Another chain is unaffected.
  assert peer_mailbox.blocked_until(ledger, "other", 100) == option.None
}

// ---------------------------------------------------------------------------
// Keeping them running
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_fleet_refuses_names_that_cannot_be_addressed_test() {
  let said = process.new_subject()
  let ear = Ear(process.new_subject())
  let model = fn(_h, _d) { say("x") }
  assert result_is_error(room.start(
    [agent("Bad Name", model, [], said, ear)],
    peer.default_limits(),
    fast(),
  ))
  assert result_is_error(room.start(
    [
      agent("same", model, [], said, ear),
      agent("same", model, [], said, ear),
    ],
    peer.default_limits(),
    fast(),
  ))
}

@target(erlang)
fn result_is_error(result: Result(a, String)) -> Bool {
  case result {
    Error(_) -> True
    Ok(_) -> False
  }
}

@target(erlang)
fn pid_of(fleet: room.Fleet, name: String) -> Result(Pid, Nil) {
  list.key_find(room.running(fleet), name)
}

@target(erlang)
pub fn a_crashed_agent_comes_back_under_the_same_name_test() {
  let model = fn(_history, _declared) { say("alpha is here") }
  let #(fleet, said, announced) =
    pair(model, fn(_h, _d) { say("unused") }, peer.default_limits())
  talk(announced, "hello")
  assert hear(said, 3000).text == "alpha is here"

  let assert Ok(before) = pid_of(fleet, "alpha")
  let assert Ok(beta_before) = pid_of(fleet, "beta")
  process.kill(before)

  // The supervisor starts it again, listening again.
  talk(announced, "hello again")
  assert hear(said, 3000).text == "alpha is here"
  let assert Ok(after) = pid_of(fleet, "alpha")
  assert after != before
  // Its sibling never noticed.
  assert pid_of(fleet, "beta") == Ok(beta_before)
  room.stop(fleet)
}

@target(erlang)
pub fn a_stopped_agent_does_not_receive_requests_and_the_asker_is_told_test() {
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "ask beta") {
      True -> Ok(ask("beta", "hello"))
      False -> say("tool said: " <> text)
    }
  }
  // Beta is not restarted for five seconds, which is longer than this test.
  let #(fleet, said, announced) =
    pair_supervised(
      alpha,
      fn(_h, _d) { say("unused") },
      peer.default_limits(),
      room.Supervision(max_restarts: 3, backoff_ms: 5000),
    )
  let assert Ok(beta) = pid_of(fleet, "beta")
  process.kill(beta)
  process.sleep(50)
  talk(announced, "ask beta")
  // The call fails at once and alpha says so; it does not wait on a corpse.
  assert hear(said, 3000).text == "tool said: tool failed: beta is not running"
  room.stop(fleet)
}

@target(erlang)
pub fn asking_a_peer_reacts_to_the_message_instead_of_saying_so_test() {
  // The model follows the tool's advice and ends the turn without text.
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "Answer to your request") {
      True -> say("beta says: 4")
      False ->
        case string.contains(text, "ask beta") {
          True -> Ok(ask("beta", "what is 2+2?"))
          False -> say("")
        }
    }
  }
  let beta = fn(_history, _declared) { say("4") }
  let #(fleet, said, announced) = pair(alpha, beta, peer.default_limits())
  talk(announced, "please ask beta")

  // 👀 on the person's message (reply_to 7 in `person_says`), and no line.
  assert hear_reaction(said, 3000) == Said("alpha", "-100", "REACT 👀 on 7")
  assert hear(said, 3000) == Said("alpha", "-100", "beta says: 4")
  silence(said, 300)
  room.stop(fleet)
}

@target(erlang)
pub fn the_tool_tells_the_model_not_to_announce_that_it_asked_test() {
  let alpha = fn(history, _declared) {
    let text = last_text(history)
    case string.contains(text, "ask beta") {
      True -> Ok(ask("beta", "hello"))
      False -> say("tool said: " <> text)
    }
  }
  let #(fleet, said, announced) =
    pair(alpha, fn(_h, _d) { say("unused") }, peer.default_limits())
  talk(announced, "ask beta")
  let _reaction = hear_reaction(said, 3000)
  let advice = hear(said, 3000).text
  assert string.contains(advice, "eyes reaction")
  assert string.contains(advice, "do not write that you asked")
  room.stop(fleet)
}
