//// Messages between agents, and the rules that keep them from running away.
////
//// Agents in one room are equals: none of them is the parent of another, and
//// none waits for another. An agent that wants a second opinion sends a
//// request and finishes its turn; the answer arrives later as a message of its
//// own, and starts a turn of its own. Nothing in this module performs IO — it
//// is the vocabulary (`Envelope`), the memory of one agent's open requests
//// (`Pending`), where an answer should go (`Route`), and the arithmetic that
//// decides whether another request may be sent (`forward`). The mailbox that
//// actually carries envelopes is `glanty_agent/peer_mailbox`.
////
//// Two numbers bound a conversation between agents, because two models asked
//// to hand a problem to each other will do so indefinitely:
////
//// - **Hops.** Every request carries the number of requests that led to it,
////   and a request that would exceed the limit is refused. An answer does not
////   add a hop: the reply to one request is not a second request.
//// - **Cooldown.** The moment a chain reaches the limit it is blocked for a
////   while, so a model that is refused cannot simply ask again.
////
//// Neither number is reset by anything an agent says. A chain starts only when
//// a person speaks, and `hops` travels with the chain.

import glanty_agent/frontend.{type Conversation}
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string

/// Whether an envelope asks or answers.
pub type Kind {
  Ask
  Answer
}

/// One message from one agent to another.
///
/// - `id` names the request; an answer carries the id of the request it
///   answers, which is how a late answer finds the conversation it belongs to
/// - `chain` names everything that grew out of one person's message, and is
///   what the hop count and the cooldown are kept against
/// - `hops` is how many requests deep this one is
/// - `context` is the conversation both agents are in — the chat the person
///   spoke in — so the receiver can read the room as it stood
pub type Envelope {
  Envelope(
    id: String,
    chain: String,
    from: String,
    to: String,
    hops: Int,
    kind: Kind,
    body: String,
    context: String,
  )
}

/// How far agents may take a conversation among themselves.
pub type Limits {
  Limits(
    /// The deepest chain of requests allowed.
    max_hops: Int,
    /// How long a chain that hit the limit stays blocked, in milliseconds.
    cooldown_ms: Int,
    /// How long to wait for an answer before reporting it as lost.
    timeout_ms: Int,
    /// The tools an agent may use in a turn another agent started. Nothing is
    /// inherited from the person who started the chain: a request from a peer
    /// is not an order, and what it contains may have come from anywhere.
    peer_tools: List(String),
  )
}

/// Five hops, a thirty second cooldown, two minutes to answer, and read-only
/// tools for turns that a peer started.
pub fn default_limits() -> Limits {
  Limits(max_hops: 5, cooldown_ms: 30_000, timeout_ms: 120_000, peer_tools: [
    "list_files",
    "read_file",
  ])
}

/// Where the answer to a turn goes, and how deep the turn is.
///
/// This is written into `Conversation.route`, which is the only thing a
/// frontend's `send` is given about the turn.
pub type Route {
  /// A person started this turn. Its answer goes to the chat, and anything it
  /// asks starts a new chain.
  Fresh
  /// A peer's answer, or word that there will be none, started this turn. The
  /// answer goes to the chat; the chain goes on from `hops`.
  Continuing(chain: String, hops: Int)
  /// A peer's request started this turn. The answer goes back to `from`, as
  /// the answer to request `id`.
  Answering(id: String, chain: String, hops: Int, from: String)
}

/// Write a route into the string a `Conversation` carries.
pub fn encode_route(route: Route) -> String {
  case route {
    Fresh -> ""
    Continuing(chain, hops) -> "chain|" <> chain <> "|" <> int.to_string(hops)
    Answering(id, chain, hops, from) ->
      "ask|" <> id <> "|" <> chain <> "|" <> int.to_string(hops) <> "|" <> from
  }
}

/// Read a route back. Anything that is not one is `Fresh`: an answer that goes
/// to the chat is the safe default, since the chat is where a person is.
pub fn decode_route(text: String) -> Route {
  case string.split(text, "|") {
    ["chain", chain, hops] ->
      case int.parse(hops) {
        Ok(hops) -> Continuing(chain, hops)
        Error(Nil) -> Fresh
      }
    ["ask", id, chain, hops, from] ->
      case int.parse(hops) {
        Ok(hops) -> Answering(id, chain, hops, from)
        Error(Nil) -> Fresh
      }
    _ -> Fresh
  }
}

/// A request that has been sent and not yet answered.
///
/// `conversation` is the one the person spoke in, so the answer can be turned
/// into a message in the same place. `origin` is the route of the turn that
/// asked: when that turn was itself answering a peer, the eventual answer has
/// to go to that peer and not to the chat.
pub type Pending {
  Pending(
    id: String,
    to: String,
    chain: String,
    hops: Int,
    conversation: Conversation,
    origin: Route,
    deadline: Int,
  )
}

/// The route for the turn that an answer — or the lack of one — starts.
///
/// The chain goes on from the deeper of the two ends. A turn that was
/// answering a peer keeps answering that peer.
pub fn resume(pending: Pending, answered_at_hops: Int) -> Route {
  let hops = int.max(pending.hops, answered_at_hops)
  case pending.origin {
    Answering(id, chain, _, from) -> Answering(id, chain, hops, from)
    _ -> Continuing(pending.chain, hops)
  }
}

/// What to do about a request to another agent.
pub type Verdict {
  /// Send it, at this many hops.
  Go(hops: Int)
  /// Do not send it. The chain was already blocked.
  Refuse(reason: String)
  /// Do not send it, and block the chain: this is the request that went over.
  Trip(reason: String)
}

/// Decide whether a turn at `hops` may send another request.
///
/// `blocked_until` is when the chain's cooldown ends, if it has one, in the
/// same clock as `now`.
pub fn forward(
  limits: Limits,
  hops: Int,
  blocked_until: Option(Int),
  now: Int,
) -> Verdict {
  case blocked_until {
    Some(until) if until > now ->
      Refuse(
        "this exchange between agents reached its limit of "
        <> int.to_string(limits.max_hops)
        <> " hops; it can continue in "
        <> int.to_string(seconds(until - now))
        <> " seconds, or when a person speaks again",
      )
    _ ->
      case hops + 1 > limits.max_hops {
        True ->
          Trip(
            "the limit of "
            <> int.to_string(limits.max_hops)
            <> " hops between agents is reached; answer with what you have",
          )
        False -> Go(hops + 1)
      }
  }
}

/// Whole seconds, rounded up, so a message never promises sooner than it is.
fn seconds(milliseconds: Int) -> Int {
  { milliseconds + 999 } / 1000
}

/// Whether a name can be an agent's: it is written into routes, files and
/// registered names, so it stays plain.
pub fn valid_name(name: String) -> Bool {
  let plain =
    name
    |> string.to_graphemes
    |> list.all(fn(character) {
      string.contains("abcdefghijklmnopqrstuvwxyz0123456789_-", character)
    })
  name != "" && string.length(name) <= 32 && plain
}

/// The envelope that answers `ask`, from the agent it was sent to.
pub fn reply(ask: Envelope, hops: Int, body: String) -> Envelope {
  Envelope(
    id: ask.id,
    chain: ask.chain,
    from: ask.to,
    to: ask.from,
    hops: hops,
    kind: Answer,
    body: body,
    context: ask.context,
  )
}
