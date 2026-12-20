//// A room of agents: several independent agents sharing a chat, each able to
//// ask the others for help.
////
////     Telegram group (a person, bot alpha, bot beta)
////        |  getUpdates               |  getUpdates
////     poller ---+                 poller ---+
////               v                           v
////     agent process alpha          agent process beta
////               ^                           ^
////               +---- peer_mailbox ---------+   ask_peer / answers
////
//// Every agent is a process of its own with its own bot, its own persona and
//// its own history. In the group each hears everything and answers only what
//// is addressed to it (see `serve` and `telegram.standing`). What the group
//// cannot carry is one bot talking to another — Telegram does not deliver a
//// bot's messages to other bots — so agents talk through `peer_mailbox`
//// instead, and the group sees only what an agent chooses to say.
////
//// **Asking is not waiting.** `ask_peer` sends a request and returns at once;
//// the agent finishes its turn. The answer comes back as a message of its own
//// and starts a new turn, in the conversation that asked. An agent that is
//// busy with a long turn does not stop another from reading the group, and a
//// peer that never answers costs a timeout, not a hung agent.
////
//// **A peer is not a person.** A turn that another agent started gets only the
//// tools in `Limits.peer_tools` — read-only by default — whatever the agent
//// that sent the request was allowed. What reaches a model through a peer may
//// have come from anywhere, and a person's permission does not travel with it.
////
//// **It stops.** A request carries its depth, and one past `Limits.max_hops`
//// is refused and blocks the chain for a while; see `glanty_agent/peer`.
////
//// **Each agent has a directory of its own** for the file and shell tools
//// (`GLANTY_AGENT_<NAME>_WORKSPACE`, or `GLANTY_ROOM_WORKSPACE_DIR/<name>`).
//// A peer can read it only by asking the agent that owns it.
////
//// The pieces that touch Telegram are the `Channel`; everything else is the
//// same for any platform and is exercised without a network.
////
//// Erlang only, because processes are.
////
//// Run it with:
////
////     export GLANTY_ROOM_AGENTS=alpha,beta
////     export GLANTY_TELEGRAM_TOKEN_ALPHA=111:AA...
////     export GLANTY_TELEGRAM_TOKEN_BETA=222:BB...
////     export GLANTY_TELEGRAM_ALLOWED_USERS=11111111
////     export GLANTY_AGENT_ALPHA_PROMPT_FILE=alpha.md   # optional persona
////     gleam run -m glanty_agent/room

@target(erlang)
import glanty/core

@target(erlang)
import glanty/runtime

@target(erlang)
import glanty_agent/frontend.{
  type Conversation, type Frontend, type Incoming, type Notice, type Poll,
  type Status, Frontend, Group, Peer, Received, Say, Waiting, Whole,
}

@target(erlang)
import glanty_agent/frontend/telegram

@target(erlang)
import glanty_agent/history

@target(erlang)
import glanty_agent/peer.{type Envelope, type Limits, type Route, Envelope}

@target(erlang)
import glanty_agent/peer_mailbox.{type Directory, type Ledger}

@target(erlang)
import glanty_agent/serve

@target(erlang)
import glanty_agent/settings

@target(erlang)
import glanty_agent/system_prompt

@target(erlang)
import glanty_llm/host

import gleam/bool
@target(erlang)
import gleam/dynamic/decode

@target(erlang)
import gleam/erlang/process.{type Pid, type Subject}

@target(erlang)
import gleam/int

@target(erlang)
import gleam/io

@target(erlang)
import gleam/json

@target(erlang)
import gleam/list

@target(erlang)
import gleam/option.{None, Some}

@target(erlang)
import gleam/result

@target(erlang)
import gleam/string

@target(erlang)
import simplifile

// ---------------------------------------------------------------------------
// The pieces of an agent
// ---------------------------------------------------------------------------

@target(erlang)
/// Where an agent hears people and speaks to them.
///
/// `listen` starts whatever produces input and returns the process doing it;
/// it is linked to the agent, so the two live and die together, and the agent
/// stops it when it finishes. Each poll is handed to the function it is given.
/// The rest are the platform's answers to the same questions `Frontend` asks.
pub type Channel {
  Channel(
    listen: fn(fn(Poll) -> Nil) -> Pid,
    status: fn(Conversation, Status) -> Nil,
    send: fn(Conversation, String) -> Nil,
    notify: fn(Conversation, Notice) -> Nil,
    /// Mark the message a conversation is answering with an emoji, as an
    /// acknowledgement that does not add a line to the chat. A platform without
    /// reactions does nothing.
    react: fn(Conversation, String) -> Nil,
  )
}

@target(erlang)
/// One agent: a name, a channel, and what it needs to answer.
///
/// The name is how the others address it, and is checked by `peer.valid_name`.
pub type Agent {
  Agent(name: String, channel: Channel, options: serve.Options)
}

@target(erlang)
/// What an agent's process waits on.
type Inbox {
  Chat(Poll)
  Mail(Envelope)
}

@target(erlang)
/// How often an idle agent looks at the clock, in milliseconds. This is the
/// resolution of a timeout and nothing else; an arriving message wakes the
/// agent at once.
const tick = 250

// ---------------------------------------------------------------------------
// One agent
// ---------------------------------------------------------------------------

@target(erlang)
/// Run one agent in the calling process until its frontend gives up.
///
/// It registers the agent's name, so that envelopes for it arrive here, starts
/// the channel, and serves. Returns when serving ends, which for a live agent
/// means the channel kept failing; a supervisor decides what happens then.
pub fn run_agent(agent: Agent, directory: Directory, limits: Limits) -> Nil {
  case mailbox_for(directory, agent.name) {
    Error(reason) -> io.println(agent.name <> "> cannot start: " <> reason)
    Ok(mail) -> {
      let ledger = peer_mailbox.new_ledger()
      let chat = process.new_subject()
      let listener = agent.channel.listen(fn(poll) { process.send(chat, poll) })
      let selector =
        process.new_selector()
        |> process.select_map(chat, Chat)
        |> process.select_map(mail, Mail)
      serve.run_with(
        agent.options,
        serve.Hooks(tools_for: tools_for(
          agent.name,
          directory,
          ledger,
          limits,
          agent.channel.react,
        )),
        frontend(agent, directory, ledger, limits, selector),
        Nil,
      )
      process.kill(listener)
    }
  }
}

@target(erlang)
fn mailbox_for(
  directory: Directory,
  name: String,
) -> Result(Subject(Envelope), String) {
  use Nil <- result.try(peer_mailbox.register(directory, name))
  peer_mailbox.inbox(directory, name)
}

@target(erlang)
fn frontend(
  agent: Agent,
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  selector: process.Selector(Inbox),
) -> Frontend(Nil) {
  Frontend(
    name: agent.name,
    receive: fn(state) {
      #(state, next(agent.name, directory, ledger, limits, selector))
    },
    reply: Whole(
      status: agent.channel.status,
      send: fn(conversation, text) {
        deliver(agent, directory, ledger, conversation, text)
      },
      // The channel splits a long answer itself. Splitting here would turn
      // one answer to a peer into several, and the first would settle the
      // request.
      limit: 0,
    ),
    notify: fn(conversation, notice) {
      case peer.decode_route(conversation.route) {
        peer.Answering(..) ->
          deliver(
            agent,
            directory,
            ledger,
            conversation,
            frontend.notice_text(notice),
          )
        _ -> agent.channel.notify(conversation, notice)
      }
    },
  )
}

@target(erlang)
/// Send what the agent said to wherever the turn says it belongs.
///
/// A turn that answers a peer sends nothing to the chat. And when it has asked
/// someone else in the meantime, what it said is only a remark on the way, so
/// it is dropped: the peer is answered once, by the turn that settles the last
/// open question.
fn deliver(
  agent: Agent,
  directory: Directory,
  ledger: Ledger,
  conversation: Conversation,
  text: String,
) -> Nil {
  case peer.decode_route(conversation.route) {
    peer.Answering(id, chain, hops, from) ->
      case peer_mailbox.holding(ledger, id) {
        True -> Nil
        False -> {
          let answer =
            Envelope(
              id: id,
              chain: chain,
              from: agent.name,
              to: from,
              hops: hops,
              kind: peer.Answer,
              body: text,
              context: conversation.id,
            )
          case peer_mailbox.send(directory, answer) {
            Ok(Nil) -> Nil
            Error(reason) ->
              io.println(
                agent.name <> "> could not answer " <> from <> ": " <> reason,
              )
          }
        }
      }
    _ -> agent.channel.send(conversation, text)
  }
}

@target(erlang)
/// The next input: a request that ran out of time, a message from the chat, or
/// a message from a peer — whichever is first.
fn next(
  name: String,
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  selector: process.Selector(Inbox),
) -> Poll {
  case peer_mailbox.next_expired(ledger, peer_mailbox.now()) {
    Some(pending) -> Received(lost(pending, limits))
    None ->
      case process.selector_receive(selector, tick) {
        Ok(Chat(poll)) -> poll
        Ok(Mail(envelope)) ->
          from_mail(name, directory, ledger, limits, envelope)
        Error(Nil) -> Waiting
      }
  }
}

@target(erlang)
fn from_mail(
  name: String,
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  envelope: Envelope,
) -> Poll {
  case envelope.kind {
    peer.Ask ->
      case envelope.hops > limits.max_hops {
        // The sender checks too. This is for a sender that does not.
        True -> {
          // Best effort: a sender that has gone cannot be told.
          let _delivered =
            result.is_ok(peer_mailbox.send(
              directory,
              peer.reply(
                envelope,
                envelope.hops,
                "refused: this exchange is already "
                  <> int.to_string(envelope.hops)
                  <> " hops deep",
              ),
            ))
          Waiting
        }
        False -> Received(asked(envelope))
      }
    peer.Answer ->
      case peer_mailbox.settle(ledger, envelope.id) {
        Ok(pending) -> Received(answered(pending, envelope))
        // Nobody is waiting for this: it came twice, or after the timeout
        // reported it lost, or the agent restarted since it asked. Acting on
        // it would be answering a question that is no longer open.
        Error(Nil) -> {
          io.println(
            name
            <> "> ignored an answer to "
            <> envelope.id
            <> " from "
            <> envelope.from
            <> ": no such request is open",
          )
          Waiting
        }
      }
  }
}

@target(erlang)
fn agent_sender(name: String) -> frontend.Sender {
  frontend.Sender(id: "peer:" <> name, name: "agent " <> name, origin: Peer)
}

@target(erlang)
/// A peer's request, as an input in the conversation both are in.
///
/// It is not addressed to a person's chat: the route sends the answer back to
/// the peer. The conversation id is the chat the request came from, so the
/// agent reads the request with the room's history behind it.
fn asked(envelope: Envelope) -> Incoming {
  let route =
    peer.Answering(
      id: envelope.id,
      chain: envelope.chain,
      hops: envelope.hops,
      from: envelope.from,
    )
  frontend.Incoming(
    conversation: frontend.Conversation(
      id: envelope.context,
      label: "request from " <> envelope.from,
      thread: 0,
      reply_to: 0,
      route: peer.encode_route(route),
    ),
    body: Say(
      envelope.body
      <> "\n\n(This is a request from "
      <> envelope.from
      <> ". Your reply goes to it, not to the room.)",
    ),
    sender: agent_sender(envelope.from),
    audience: Group(addressed: True),
  )
}

@target(erlang)
/// A peer's answer, as an input in the conversation that asked.
fn answered(pending: peer.Pending, envelope: Envelope) -> Incoming {
  frontend.Incoming(
    conversation: frontend.Conversation(
      ..pending.conversation,
      route: peer.encode_route(peer.resume(pending, envelope.hops)),
    ),
    body: Say(
      "(Answer to your request "
      <> pending.id
      <> ", which you asked of "
      <> pending.to
      <> ".)\n"
      <> envelope.body,
    ),
    sender: agent_sender(envelope.from),
    audience: Group(addressed: True),
  )
}

@target(erlang)
/// The input that tells an agent a request got no answer.
fn lost(pending: peer.Pending, limits: Limits) -> Incoming {
  frontend.Incoming(
    conversation: frontend.Conversation(
      ..pending.conversation,
      route: peer.encode_route(peer.resume(pending, pending.hops)),
    ),
    body: Say(
      "No answer came from "
      <> pending.to
      <> " to your request "
      <> pending.id
      <> " within "
      <> int.to_string(limits.timeout_ms / 1000)
      <> " seconds. It may be busy or stopped. Tell whoever is waiting, or carry on without it."
      <> " Do not ask it again for the same thing right away.",
    ),
    sender: frontend.Sender(id: "peer:system", name: "system", origin: Peer),
    audience: Group(addressed: True),
  )
}

// ---------------------------------------------------------------------------
// The tool
// ---------------------------------------------------------------------------

@target(erlang)
/// The tools one turn gets.
///
/// A person's turn gets everything the engine has. A turn that a peer started
/// gets only `Limits.peer_tools`: asking another agent is allowed, but the
/// power to change the machine is not handed on by an agent to an agent.
/// `ask_peer` is added when there is anyone to ask.
fn tools_for(
  name: String,
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  react: fn(Conversation, String) -> Nil,
) -> fn(Incoming, List(runtime.Tool)) -> List(runtime.Tool) {
  let peers =
    peer_mailbox.names(directory) |> list.filter(fn(other) { other != name })
  fn(incoming: Incoming, base: List(runtime.Tool)) {
    let kept = case incoming.sender.origin {
      // A heartbeat carries the owner's own checklist.
      frontend.Human | frontend.Heartbeat -> base
      Peer ->
        list.filter(base, fn(tool: runtime.Tool) {
          list.contains(limits.peer_tools, tool.definition.name)
        })
    }
    case peers {
      [] -> kept
      _ ->
        list.append(kept, [
          ask_peer(name, peers, directory, ledger, limits, react, incoming),
        ])
    }
  }
}

@target(erlang)
/// The tool that sends a request to another agent.
///
/// It is built for one turn, because what it may do depends on how deep the
/// turn already is. A turn a person started opens a chain here, so every
/// request this turn makes counts against the same limit.
fn ask_peer(
  name: String,
  peers: List(String),
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  react: fn(Conversation, String) -> Nil,
  incoming: Incoming,
) -> runtime.Tool {
  let route = peer.decode_route(incoming.conversation.route)
  let #(chain, hops) = case route {
    peer.Fresh -> #(name <> "-c" <> peer_mailbox.unique(), 0)
    peer.Continuing(chain, hops) -> #(chain, hops)
    peer.Answering(_, chain, hops, _) -> #(chain, hops)
  }
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "ask_peer",
      description: "Ask another agent in this room for help and carry on. It does not wait: the answer arrives later as a new message from that agent, so finish this turn by saying what you asked. Give it one self-contained request; it has read the room but not your thoughts.",
      parameters: json.to_string(
        json.object([
          #("type", json.string("object")),
          #(
            "properties",
            json.object([
              #(
                "name",
                json.object([
                  #("type", json.string("string")),
                  #("enum", json.array(peers, json.string)),
                ]),
              ),
              #("message", json.object([#("type", json.string("string"))])),
            ]),
          ),
          #("required", json.array(["name", "message"], json.string)),
        ]),
      ),
    ),
    run: fn(arguments) {
      use #(to, message) <- result.try(parse_ask(arguments))
      use <- bool.guard(
        when: !list.contains(peers, to),
        return: Error(core.ToolFailed(
          "there is no agent called "
          <> to
          <> "; the others here are "
          <> string.join(peers, ", "),
        )),
      )
      let now = peer_mailbox.now()
      let blocked = peer_mailbox.blocked_until(ledger, chain, now)
      case peer.forward(limits, hops, blocked, now) {
        peer.Refuse(reason) -> Error(core.ToolFailed(reason))
        peer.Trip(reason) -> {
          peer_mailbox.block(ledger, chain, now + limits.cooldown_ms)
          Error(core.ToolFailed(reason))
        }
        peer.Go(next) ->
          send_request(
            name,
            directory,
            ledger,
            limits,
            react,
            incoming,
            route,
            chain,
            next,
            to,
            message,
            now,
          )
      }
    },
  )
}

@target(erlang)
fn send_request(
  name: String,
  directory: Directory,
  ledger: Ledger,
  limits: Limits,
  react: fn(Conversation, String) -> Nil,
  incoming: Incoming,
  route: Route,
  chain: String,
  hops: Int,
  to: String,
  message: String,
  now: Int,
) -> Result(String, core.ToolFailure) {
  let id = name <> "-" <> peer_mailbox.unique()
  // Recorded before it is sent: a quick peer can answer before this function
  // returns, and an answer with nothing open to meet is ignored.
  peer_mailbox.expect(
    ledger,
    peer.Pending(
      id: id,
      to: to,
      chain: chain,
      hops: hops,
      conversation: incoming.conversation,
      origin: route,
      deadline: now + limits.timeout_ms,
    ),
  )
  let envelope =
    Envelope(
      id: id,
      chain: chain,
      from: name,
      to: to,
      hops: hops,
      kind: peer.Ask,
      body: message,
      context: incoming.conversation.id,
    )
  case peer_mailbox.send(directory, envelope) {
    Ok(Nil) -> {
      // The person sees at once that the message was taken up, without a line
      // in the chat that the answer would then have to follow.
      react(incoming.conversation, "👀")
      Ok(
        "Request "
        <> id
        <> " sent to "
        <> to
        <> ". Its answer will arrive later as a new message; do not wait for it. The message you are answering now shows an eyes reaction, so do not write that you asked: end this turn with no text unless you have something else to say.",
      )
    }
    Error(reason) -> {
      case peer_mailbox.settle(ledger, id) {
        Ok(_pending) -> Nil
        Error(Nil) -> Nil
      }
      Error(core.ToolFailed(reason))
    }
  }
}

@target(erlang)
fn parse_ask(arguments: String) -> Result(#(String, String), core.ToolFailure) {
  let decoder = {
    use name <- decode.field("name", decode.string)
    use message <- decode.field("message", decode.string)
    decode.success(#(name, message))
  }
  json.parse(arguments, decoder)
  |> result.replace_error(core.InvalidArguments(
    "ask_peer takes a name and a message, both strings",
  ))
}

// ---------------------------------------------------------------------------
// Keeping them running
// ---------------------------------------------------------------------------

@target(erlang)
/// How a fleet reacts when an agent's process ends.
pub type Supervision {
  Supervision(
    /// How many times one agent is restarted before it is given up on.
    max_restarts: Int,
    /// The wait before the first restart, in milliseconds; each further one
    /// waits that much longer.
    backoff_ms: Int,
  )
}

@target(erlang)
/// Five restarts, starting two seconds apart.
pub fn default_supervision() -> Supervision {
  Supervision(max_restarts: 5, backoff_ms: 2000)
}

@target(erlang)
/// A running room.
pub type Fleet {
  Fleet(control: Subject(Control), supervisor: Pid, directory: Directory)
}

@target(erlang)
pub type Control {
  /// Stop every agent and the supervisor.
  Stop
  /// Say which process each agent is running in right now.
  Running(reply: Subject(List(#(String, Pid))))
}

@target(erlang)
type Slot {
  Slot(agent: Agent, pid: Pid, restarts: Int)
}

@target(erlang)
type Event {
  Ordered(Control)
  Exited(process.Down)
}

@target(erlang)
/// Start every agent in a process of its own, and a supervisor to restart
/// them.
///
/// An agent that crashes, or whose channel keeps failing, comes back after a
/// wait, up to `max_restarts` times; its name moves to the new process, so
/// envelopes sent in the meantime are refused rather than queued. One agent
/// being busy, broken or gone does not touch the others: they share no process
/// and no state, only the directory of names.
///
/// Fails without starting anything if two agents share a name or a name is not
/// plain.
pub fn start(
  agents: List(Agent),
  limits: Limits,
  supervision: Supervision,
) -> Result(Fleet, String) {
  let names = list.map(agents, fn(agent) { agent.name })
  let distinct = list.length(list.unique(names)) == list.length(names)
  case list.all(names, peer.valid_name), distinct {
    False, _ ->
      Error(
        "agent names are lower case letters, digits, - and _, up to 32 of them",
      )
    True, False -> Error("two agents have the same name")
    True, True -> start_fleet(agents, names, limits, supervision)
  }
}

@target(erlang)
fn start_fleet(
  agents: List(Agent),
  names: List(String),
  limits: Limits,
  supervision: Supervision,
) -> Result(Fleet, String) {
  let directory = peer_mailbox.directory(names)
  let ready = process.new_subject()
  let supervisor =
    process.spawn_unlinked(fn() {
      let control = process.new_subject()
      process.send(ready, control)
      let slots =
        list.map(agents, fn(agent) { spawn(agent, directory, limits, 0) })
      supervise(control, slots, directory, limits, supervision)
    })
  case process.receive(ready, 5000) {
    Ok(control) ->
      Ok(Fleet(control: control, supervisor: supervisor, directory: directory))
    Error(Nil) -> Error("the supervisor did not start")
  }
}

@target(erlang)
/// Stop a fleet: every agent, then the supervisor.
pub fn stop(fleet: Fleet) -> Nil {
  process.send(fleet.control, Stop)
}

@target(erlang)
/// The process each agent is running in now.
pub fn running(fleet: Fleet) -> List(#(String, Pid)) {
  let reply = process.new_subject()
  process.send(fleet.control, Running(reply))
  process.receive(reply, 5000) |> result.unwrap([])
}

@target(erlang)
fn spawn(
  agent: Agent,
  directory: Directory,
  limits: Limits,
  restarts: Int,
) -> Slot {
  // Unlinked: a crash is for the supervisor to hear about and decide on, not
  // something to spread to its siblings.
  let pid = process.spawn_unlinked(fn() { run_agent(agent, directory, limits) })
  let _monitor = process.monitor(pid)
  Slot(agent: agent, pid: pid, restarts: restarts)
}

@target(erlang)
fn give_up_or_restart(
  control: Subject(Control),
  slots: List(Slot),
  slot: Slot,
  reason: process.ExitReason,
  directory: Directory,
  limits: Limits,
  supervision: Supervision,
) -> Nil {
  let others = list.filter(slots, fn(other) { other.pid != slot.pid })
  case slot.restarts >= supervision.max_restarts {
    True -> {
      io.println(
        slot.agent.name
        <> "> gave up after "
        <> int.to_string(slot.restarts)
        <> " restarts",
      )
      supervise(control, others, directory, limits, supervision)
    }
    False -> {
      io.println(
        slot.agent.name
        <> "> stopped ("
        <> string.inspect(reason)
        <> "); restarting",
      )
      process.sleep(supervision.backoff_ms * { slot.restarts + 1 })
      let again = spawn(slot.agent, directory, limits, slot.restarts + 1)
      supervise(control, [again, ..others], directory, limits, supervision)
    }
  }
}

@target(erlang)
fn supervise(
  control: Subject(Control),
  slots: List(Slot),
  directory: Directory,
  limits: Limits,
  supervision: Supervision,
) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(control, Ordered)
    |> process.select_monitors(Exited)
  case slots {
    [] -> Nil
    _ ->
      case process.selector_receive_forever(selector) {
        Ordered(Stop) -> list.each(slots, fn(slot) { process.kill(slot.pid) })
        Ordered(Running(reply)) -> {
          process.send(
            reply,
            list.map(slots, fn(slot) { #(slot.agent.name, slot.pid) }),
          )
          supervise(control, slots, directory, limits, supervision)
        }
        Exited(process.ProcessDown(pid:, reason:, ..)) ->
          case list.find(slots, fn(slot) { slot.pid == pid }) {
            // A monitor from before a restart, or something that is not ours.
            Error(Nil) ->
              supervise(control, slots, directory, limits, supervision)
            Ok(slot) ->
              give_up_or_restart(
                control,
                slots,
                slot,
                reason,
                directory,
                limits,
                supervision,
              )
          }
        Exited(_) -> supervise(control, slots, directory, limits, supervision)
      }
  }
}

// ---------------------------------------------------------------------------
// Telegram
// ---------------------------------------------------------------------------

@target(erlang)
/// Which transcript a conversation is kept in.
///
/// Normally one per chat, so a group and a direct message are separate
/// conversations. With `shared` they are one: everything an agent hears from
/// its owner, in the group or in private, lands in a single history, so what
/// was settled in the group is there word for word when the owner raises it in
/// a direct message, and the other way round.
///
/// That is only safe when every person in the room is the owner. A direct
/// message and a group share a transcript, so whatever one said can come out in
/// the other.
pub fn history_key(shared: Bool, conversation: Conversation) -> String {
  use <- bool.guard(when: shared, return: "owner")
  conversation.id
}

@target(erlang)
/// Mark a direct message as one, for a transcript it shares with a group.
///
/// Group lines carry the speaker's name and direct messages carry nothing, so
/// in one history the two would be told apart only by the lack of a tag.
/// Commands are left alone: `/new` is a command wherever it is typed.
pub fn mark_direct(poll: Poll) -> Poll {
  case poll {
    Received(frontend.Incoming(
      conversation: conversation,
      body: Say(text),
      sender: sender,
      audience: frontend.Direct,
    )) ->
      Received(frontend.Incoming(
        conversation: conversation,
        body: Say("[DM] " <> text),
        sender: sender,
        audience: frontend.Direct,
      ))
    other -> other
  }
}

@target(erlang)
/// A Telegram bot as a channel.
///
/// Long polling blocks for up to `poll_seconds`, and an agent that is blocked
/// cannot hear a peer. So the polling is a process of its own, linked to the
/// agent, that hands what it finds to the agent's mailbox. The agent reads it
/// together with envelopes from its peers and with its own clock, and a slow
/// poll delays none of them.
///
/// The cursor lives in that process: when the agent is restarted polling
/// begins again from the last update Telegram was told about, so a message
/// taken in by a dying agent is lost and one still in Telegram's queue is not.
pub fn telegram_channel(config: telegram.Config, shared: Bool) -> Channel {
  Channel(
    listen: fn(deliver) {
      let deliver = case shared {
        True -> fn(poll) { deliver(mark_direct(poll)) }
        False -> deliver
      }
      process.spawn(fn() { poll_forever(config, telegram.start(), deliver) })
    },
    status: fn(conversation, status) {
      telegram.show(config, conversation, status)
    },
    send: fn(conversation, text) { telegram.say(config, conversation, text) },
    notify: fn(conversation, notice) {
      telegram.say(config, conversation, frontend.notice_text(notice))
    },
    react: fn(conversation, emoji) {
      telegram.react(config, conversation, emoji)
    },
  )
}

@target(erlang)
fn poll_forever(
  config: telegram.Config,
  cursor: telegram.Cursor,
  deliver: fn(Poll) -> Nil,
) -> Nil {
  let #(next_cursor, poll) = telegram.receive(config, cursor)
  case poll {
    // An empty poll is for the driver to loop on; the agent has its own tick.
    Waiting -> Nil
    other -> deliver(other)
  }
  poll_forever(config, next_cursor, deliver)
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

@target(erlang)
/// The environment variable that holds something for one agent, such as
/// `GLANTY_TELEGRAM_TOKEN_ALPHA` for `alpha`.
fn per_agent(prefix: String, name: String, suffix: String) -> String {
  let key =
    string.uppercase(name)
    |> string.replace("-", "_")
  host.getenv(prefix <> key <> suffix)
}

@target(erlang)
/// What each agent is told about where it is, added to its persona.
fn introduction(name: String, others: List(String)) -> String {
  "In this room you are called "
  <> name
  <> case others {
    [] -> "."
    _ ->
      ". The other agents here are "
      <> string.join(others, ", ")
      <> ". Call on one with ask_peer when its help would improve your answer, and not otherwise: asking costs everyone time, and in the room people can see what you say but not what you ask."
  }
}

@target(erlang)
/// The agent's persona: its own file if it has one, otherwise the one every
/// agent shares.
fn persona(name: String) -> Result(String, String) {
  case per_agent("GLANTY_AGENT_", name, "_PROMPT_FILE") {
    "" ->
      system_prompt.load(system_prompt.environment_as(
        system_prompt.text(settings.default_persona),
        Some(system_prompt.Identity(name, system_prompt.Derived)),
      ))
    path -> system_prompt.load(system_prompt.file(path))
  }
}

@target(erlang)
/// The directory one agent works in: `GLANTY_AGENT_<NAME>_WORKSPACE` if set,
/// otherwise a directory of its name under `GLANTY_ROOM_WORKSPACE_DIR`
/// (default `workspaces`). Each agent has one of its own, created here, so
/// what one writes is not what another reads unless it says so through a peer.
fn workspace_for(name: String) -> Result(String, String) {
  use <- bool.guard(
    when: name == "." || name == ".." || string.contains(name, "/"),
    return: Error("an agent name cannot be used as a directory name: " <> name),
  )
  let root = case per_agent("GLANTY_AGENT_", name, "_WORKSPACE") {
    "" ->
      case host.getenv("GLANTY_ROOM_WORKSPACE_DIR") {
        "" -> "workspaces"
        base -> base
      }
      <> "/"
      <> name
    path -> path
  }
  simplifile.create_directory_all(root)
  |> result.map(fn(_) { root })
  |> result.map_error(fn(error) {
    "cannot create the workspace "
    <> root
    <> ": "
    <> simplifile.describe_error(error)
  })
}

@target(erlang)
/// Build one agent from the environment.
fn agent_from_environment(
  name: String,
  others: List(String),
  base: telegram.Config,
  settings: settings.Settings,
) -> Result(Agent, String) {
  use token <- result.try(case per_agent("GLANTY_TELEGRAM_TOKEN_", name, "") {
    "" ->
      Error(
        "set GLANTY_TELEGRAM_TOKEN_"
        <> string.uppercase(string.replace(name, "-", "_"))
        <> " to the token BotFather gave the bot for "
        <> name,
      )
    token -> Ok(token)
  })
  use prompt <- result.try(persona(name))
  use workspace <- result.try(workspace_for(name))
  let config = telegram.Config(..base, token: token)
  let config = telegram.Config(..config, identity: telegram.identify(config))
  let directory = settings.history_directory() <> "/" <> name
  // On unless turned off: the room is meant for one owner. See `history_key`.
  let shared = host.getenv("GLANTY_ROOM_SHARED_HISTORY") != "0"
  Ok(Agent(
    name: name,
    channel: telegram_channel(config, shared),
    options: serve.Options(
      engine: serve.engine_in(settings, workspace),
      // One transcript per chat and per agent: each hears the same room and
      // keeps its own account of it.
      history: fn(conversation) {
        history.jsonl_named(directory, history_key(shared, conversation))
      },
      memory: fn(_conversation) { directory },
      prompt: prompt <> "\n\n" <> introduction(name, others),
      max_failures: 5,
    ),
  ))
}

@target(erlang)
/// Run every agent named in `GLANTY_ROOM_AGENTS`, each as its own Telegram bot.
pub fn main() -> Nil {
  case settings.from_environment(), telegram.from_environment() {
    Error(reason), _ | _, Error(reason) ->
      io.println("configuration error: " <> reason)
    Ok(settings), Ok(base) -> run_room(settings, base)
  }
}

@target(erlang)
fn run_room(settings: settings.Settings, base: telegram.Config) -> Nil {
  let names =
    host.getenv("GLANTY_ROOM_AGENTS")
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(name) { name != "" })
  case names {
    [] -> io.println("configuration error: set GLANTY_ROOM_AGENTS")
    _ ->
      case
        list.try_map(names, fn(name) {
          agent_from_environment(
            name,
            list.filter(names, fn(other) { other != name }),
            base,
            settings,
          )
        })
      {
        Error(reason) -> io.println("configuration error: " <> reason)
        Ok(agents) -> run_fleet(agents, names)
      }
  }
}

@target(erlang)
fn run_fleet(agents: List(Agent), names: List(String)) -> Nil {
  case start(agents, peer.default_limits(), default_supervision()) {
    Error(reason) -> io.println("configuration error: " <> reason)
    Ok(fleet) -> {
      io.println(
        "room> "
        <> int.to_string(list.length(agents))
        <> " agents: "
        <> string.join(names, ", "),
      )
      // Held until the supervisor ends: the agents are its.
      let _monitor = process.monitor(fleet.supervisor)
      wait(fleet)
    }
  }
}

@target(erlang)
fn wait(fleet: Fleet) -> Nil {
  use <- bool.guard(when: !process.is_alive(fleet.supervisor), return: Nil)
  process.sleep(1000)
  wait(fleet)
}
