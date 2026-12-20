//// The Telegram frontend: a bot that talks to the same agent the terminal does.
////
//// Telegram is the case the abstraction exists for. It cannot stream — a
//// message is sent once and editing it repeatedly is rate limited and ugly —
//// so it is a `Whole` frontend and pays for that with `sendChatAction`: the
//// "typing…" line is what the user sees instead of text appearing.
////
//// That indicator lasts at most five seconds, and a model call can take a
//// minute, so sending it once per status event would show a flash and then
//// nothing. Instead the status events start and stop a `glanty_agent/typing`,
//// which repeats the request from a process that is not blocked, and the
//// indicator runs unbroken from the question to the answer.
////
//// Both sides of every exchange are logged to the terminal the bot was started
//// from, since the operator cannot see the chat.
////
//// Input arrives by long polling `getUpdates`. There is no webhook to host and
//// no inbound port to open, which matters for an agent that is likely running
//// on someone's laptop.
////
//// Everything that builds a request or reads a response is pure and returns
//// data, so the protocol is tested without a network or a bot token; only
//// `frontend` and `main` touch the world.
////
//// Run it with:
////
////     export OPENAI_API_KEY=...
////     export GLANTY_TELEGRAM_TOKEN=123456:AA...
////     export GLANTY_TELEGRAM_ALLOWED_USERS=11111111
////     gleam run -m glanty_agent/frontend/telegram

import glanty/core
import glanty/runtime
import glanty_agent/frontend.{
  type Conversation, type Frontend, type Incoming, type Poll, type Status,
  Failed, Frontend, Received, Settled, Thinking, Waiting, Whole, Working,
}
import glanty_agent/frontend/telegram_html
import glanty_agent/heartbeat
import glanty_agent/history
import glanty_agent/pause
import glanty_agent/serve
import glanty_agent/settings
import glanty_agent/system_prompt
import glanty_agent/telemetry
import glanty_agent/tone
import glanty_agent/tools
import glanty_agent/typing
import glanty_agent/workspace
import glanty_llm.{type HttpRequest, HttpRequest}
import glanty_llm/host
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// Telegram accepts 4096 characters per message. The margin leaves room for
/// the prefix a notice adds.
pub const message_limit = 3900

/// Everything needed to reach one bot.
pub type Config {
  Config(
    token: String,
    /// The API root, so a test or a proxy can point somewhere else.
    api_base: String,
    /// How long to hold a `getUpdates` request open, in seconds.
    poll_seconds: Int,
    /// Telegram user ids allowed to talk to this bot. Never empty: this agent
    /// can run shell commands as whoever started it, and a bot username is
    /// guessable, so an unrestricted bot hands a shell to strangers.
    allowed_users: List(Int),
    /// Who this bot is, which a group needs to tell "to me" from "to someone
    /// else". `unknown` is fine for a bot that only answers direct messages.
    identity: Identity,
  )
}

/// A bot's own account, as `getMe` reports it.
///
/// In a chat of two every message is for the bot. In a group it is for the bot
/// only if it names it, replies to it, or sends it a command, and each of those
/// is a comparison against this.
pub type Identity {
  Identity(id: Int, username: String)
}

/// An identity that matches nothing: no mention, reply or command is ever for
/// this bot, so in a group it hears everything and is never called.
pub const unknown = Identity(id: 0, username: "")

/// What the frontend carries between reads.
///
/// `offset` is the Telegram acknowledgement cursor: asking for updates from it
/// is what tells the server the earlier ones were handled. `pending` holds the
/// rest of a batch, since one poll can return several messages and the driver
/// takes one at a time.
pub type Cursor {
  Cursor(offset: Int, pending: List(Incoming))
}

/// A fresh cursor: no acknowledged updates, nothing buffered.
pub fn start() -> Cursor {
  Cursor(offset: 0, pending: [])
}

/// The parsed result of one `getUpdates` call.
pub type Updates {
  Updates(
    /// The cursor to use next, or `None` when the batch was empty and the
    /// current one still stands.
    offset: Option(Int),
    inputs: List(Incoming),
  )
}

// ---------------------------------------------------------------------------
// The protocol, as pure functions
// ---------------------------------------------------------------------------

/// The long poll request. `offset` of `0` or less asks for whatever is queued.
pub fn get_updates(config: Config, offset: Int) -> HttpRequest {
  let fields = [
    #("timeout", json.int(config.poll_seconds)),
    // Anything else — edits, reactions, channel posts — would only be
    // acknowledged and dropped, so it is not requested.
    #("allowed_updates", json.array(["message"], json.string)),
  ]
  let fields = case offset > 0 {
    True -> [#("offset", json.int(offset)), ..fields]
    False -> fields
  }
  post(config, "getUpdates", json.object(fields))
}

/// A plain-text message to a chat: no `parse_mode`, so the text arrives exactly
/// as given. This is the form `send_text` falls back to when Telegram refuses an
/// HTML chunk. Answers go through `send_text`, which renders markdown.
pub fn send_message(config: Config, chat: String, text: String) -> HttpRequest {
  send_to(config, frontend.conversation(id: chat, label: ""), text, False)
}

/// A plain-text message to send into a conversation, in the place the
/// conversation names.
///
/// A forum group has topics, and a message with no `message_thread_id` lands in
/// the general one whichever topic asked. `quote` makes it a reply to the
/// message being answered, which in a group is what shows who it is for; a
/// long answer sent in pieces quotes only the first.
pub fn send_to(
  config: Config,
  conversation: Conversation,
  text: String,
  quote: Bool,
) -> HttpRequest {
  send_with(config, conversation, text, quote, [])
}

/// Like `send_to`, but `html` is Telegram HTML as `telegram_html` writes it.
pub fn send_html(
  config: Config,
  conversation: Conversation,
  html: String,
  quote: Bool,
) -> HttpRequest {
  send_with(config, conversation, html, quote, [
    #("parse_mode", json.string("HTML")),
  ])
}

fn send_with(
  config: Config,
  conversation: Conversation,
  text: String,
  quote: Bool,
  mode: List(#(String, json.Json)),
) -> HttpRequest {
  let fields = [
    #("chat_id", json.string(conversation.id)),
    #("text", json.string(text)),
    ..list.append(mode, place(conversation))
  ]
  let fields = case quote && conversation.reply_to > 0 {
    True -> [
      #(
        "reply_parameters",
        json.object([
          #("message_id", json.int(conversation.reply_to)),
          // The message may have been deleted while the agent was thinking; an
          // answer without the quote is better than no answer.
          #("allow_sending_without_reply", json.bool(True)),
        ]),
      ),
      ..fields
    ]
    False -> fields
  }
  post(config, "sendMessage", json.object(fields))
}

/// The topic of a conversation as request fields: none outside a forum.
fn place(conversation: Conversation) -> List(#(String, json.Json)) {
  case conversation.thread > 0 {
    True -> [#("message_thread_id", json.int(conversation.thread))]
    False -> []
  }
}

/// A `sendChatAction` request. The action lasts about five seconds.
pub fn chat_action(
  config: Config,
  chat: String,
  action: String,
) -> HttpRequest {
  chat_action_in(config, frontend.conversation(id: chat, label: ""), action)
}

/// A `sendChatAction` request in the topic the conversation is in.
pub fn chat_action_in(
  config: Config,
  conversation: Conversation,
  action: String,
) -> HttpRequest {
  post(
    config,
    "sendChatAction",
    json.object([
      #("chat_id", json.string(conversation.id)),
      #("action", json.string(action)),
      ..place(conversation)
    ]),
  )
}

/// A `setMessageReaction` request: mark the message a conversation is
/// answering with one emoji, or with none when `emoji` is empty.
///
/// A reaction acknowledges a message without adding a line under it, which in a
/// room is the difference between "seen" and one more thing to read. Telegram
/// accepts only a fixed set of emoji; 👀 is among them.
pub fn set_reaction(
  config: Config,
  conversation: Conversation,
  emoji: String,
) -> HttpRequest {
  post(
    config,
    "setMessageReaction",
    json.object([
      #("chat_id", json.string(conversation.id)),
      #("message_id", json.int(conversation.reply_to)),
      #("reaction", case emoji {
        "" -> json.preprocessed_array([])
        given ->
          json.preprocessed_array([
            json.object([
              #("type", json.string("emoji")),
              #("emoji", json.string(given)),
            ]),
          ])
      }),
    ]),
  )
}

/// React to the message a conversation is answering.
///
/// Does nothing when there is no such message, as in a chat of two where
/// nothing is quoted. A refused reaction is logged and otherwise ignored: it
/// is decoration, and must not fail the turn it decorates.
pub fn react(config: Config, conversation: Conversation, emoji: String) -> Nil {
  use <- bool.guard(when: conversation.reply_to <= 0, return: Nil)
  case host.send(set_reaction(config, conversation, emoji)) {
    Error(reason) -> failed("reaction", "unreachable", reason)
    Ok(response) ->
      case accepted(response.body) {
        Ok(Nil) -> Nil
        Error(reason) -> failed("reaction", "refused", reason)
      }
  }
}

/// Log a request Telegram did not take, count it on
/// `glanty_telegram_errors_total`, and write a `telegram_failed` event.
/// `request` is what was being sent; `kind` is `unreachable` when the request
/// never got an answer and `refused` when Telegram said no.
fn failed(request: String, kind: String, reason: String) -> Nil {
  case kind {
    "unreachable" -> log("could not reach telegram: " <> reason)
    _ -> log("telegram refused a " <> request <> ": " <> reason)
  }
  telemetry.count("glanty_telegram_errors_total", [
    #("request", request),
    #("kind", kind),
  ])
  telemetry.event("telegram_failed", [
    #("request", json.string(request)),
    #("kind", json.string(kind)),
    #("reason", json.string(telemetry.clip(reason, 500))),
  ])
}

/// The `getMe` request, which says which account the token belongs to.
pub fn get_me(config: Config) -> HttpRequest {
  post(config, "getMe", json.object([]))
}

/// Read a `getMe` body.
pub fn identity_of(body: String) -> Result(Identity, String) {
  let decoder = {
    use id <- decode.field("id", decode.int)
    use username <- decode.optional_field("username", "", decode.string)
    decode.success(Identity(id: id, username: username))
  }
  json.parse(body, envelope_decoder(decoder))
  |> result.map_error(describe)
  |> result.flatten
}

/// Ask Telegram who this bot is.
pub fn fetch_identity(config: Config) -> Result(Identity, String) {
  use response <- result.try(host.send(get_me(config)))
  identity_of(response.body)
}

/// The chat action that stands in for streaming.
pub fn action_of(status: Status) -> Option(String) {
  case status {
    Thinking -> Some("typing")
    Working(_) -> Some("typing")
    // Nothing to show: the answer itself has already been sent.
    Settled -> None
  }
}

fn post(config: Config, method: String, body: json.Json) -> HttpRequest {
  HttpRequest(
    method: "POST",
    url: string.append(base(config), method),
    headers: [#("content-type", "application/json")],
    body: json.to_string(body),
  )
}

fn base(config: Config) -> String {
  let root = case string.ends_with(config.api_base, "/") {
    True -> string.drop_end(config.api_base, 1)
    False -> config.api_base
  }
  root <> "/bot" <> config.token <> "/"
}

/// Read a `getUpdates` body.
///
/// The cursor advances past every update in the batch, including the ones this
/// bot ignores: leaving an update unacknowledged would have Telegram hand it
/// back forever.
pub fn updates_of(body: String, allowed: List(Int)) -> Result(Updates, String) {
  updates_for(body, allowed, unknown)
}

/// Read a `getUpdates` body for a bot that knows who it is.
///
/// What happens to a message depends on where it was said:
///
/// - **Direct**: from an allowed user it is an input; from anyone else it is
///   dropped silently.
/// - **Group, for this bot** (mention, reply or command): from an allowed user
///   it is an input. From anyone else it is kept as context but not acted on,
///   because being able to type into a room is not being allowed to use the
///   agent.
/// - **Group, not for this bot**: kept as context, from anyone.
/// - **Group, a command for another bot**: dropped. It is not part of the
///   conversation, and running `/new@other_bot` here would wipe the wrong
///   history.
///
/// The allowlist is checked against the sender's numeric id and never against
/// a name, which anyone can change.
pub fn updates_for(
  body: String,
  allowed: List(Int),
  me: Identity,
) -> Result(Updates, String) {
  use updates <- result.try(
    json.parse(body, envelope_decoder(decode.list(update_decoder())))
    |> result.map_error(describe)
    |> result.flatten,
  )
  let offset =
    list.fold(updates, 0, fn(highest, update) { int.max(highest, update.id) })
  let inputs =
    updates
    |> list.filter_map(fn(update) {
      case update.post {
        Some(post) -> incoming_of(post, allowed, me)
        None -> Error(Nil)
      }
    })
  Ok(Updates(
    offset: case offset {
      0 -> None
      highest -> Some(highest + 1)
    },
    inputs: inputs,
  ))
}

fn incoming_of(
  post: Post,
  allowed: List(Int),
  me: Identity,
) -> Result(Incoming, Nil) {
  let permitted = list.contains(allowed, post.user)
  let sender =
    frontend.Sender(
      id: int.to_string(post.user),
      name: post.name,
      origin: frontend.Human,
    )
  case post.kind {
    "private" ->
      case permitted {
        // Silently dropped rather than answered: a stranger learns nothing
        // about whether the bot is running.
        False -> Error(Nil)
        True ->
          Ok(frontend.Incoming(
            // `reply_to` lets an answer quote its question. The driver uses
            // it only once two turns of this chat overlap.
            conversation: frontend.Conversation(
              ..frontend.conversation(
                id: int.to_string(post.chat),
                label: label_of(post),
              ),
              reply_to: post.message_id,
            ),
            body: frontend.body_of(with_quote(post.text, post.quoted)),
            sender: sender,
            audience: frontend.Direct,
          ))
      }
    _ -> {
      let stand = standing(post.text, post.mentioned, post.reply_to_user, me)
      case stand {
        Elsewhere -> Error(Nil)
        Overheard | Called ->
          Ok(frontend.Incoming(
            conversation: frontend.Conversation(
              id: int.to_string(post.chat),
              label: label_of(post),
              thread: post.thread,
              reply_to: post.message_id,
              route: "",
            ),
            body: frontend.body_of(with_quote(post.text, post.quoted)),
            sender: sender,
            audience: frontend.Group(addressed: stand == Called && permitted),
          ))
      }
    }
  }
}

/// How a message in a group stands with respect to this bot.
pub type Standing {
  /// For this bot: it names it, replies to it, or is a command with its name.
  Called
  /// For nobody in particular. Context.
  Overheard
  /// For someone else: a command addressed to another bot.
  Elsewhere
}

/// Decide whom a message in a group is for.
///
/// `mentioned` holds the ids of users named by `text_mention` entities, which
/// is how Telegram marks a mention of an account that has no username;
/// `reply_to` is the id of the author of the message being replied to, or `0`.
///
/// A command is judged by its `@name` and by nothing else. A bare `/new` in a
/// room with several bots reaches all of them, and every one answering would
/// be worse than none, so it only counts when it is a reply to this bot. Use
/// `/new@this_bot`, which Telegram's command menu inserts in a group anyway.
pub fn standing(
  text: String,
  mentioned: List(Int),
  reply_to: Int,
  me: Identity,
) -> Standing {
  let replied = me.id != 0 && reply_to == me.id
  case frontend.command_target(text) {
    Some(target) ->
      case me.username != "" && target == string.lowercase(me.username) {
        True -> Called
        False -> Elsewhere
      }
    None ->
      case string.starts_with(string.trim(text), "/") {
        True ->
          case replied {
            True -> Called
            False -> Elsewhere
          }
        False ->
          case
            replied
            || names(text, me.username)
            || { me.id != 0 && list.contains(mentioned, me.id) }
          {
            True -> Called
            False -> Overheard
          }
      }
  }
}

/// Whether `text` contains `@username` as a whole name, in any case.
///
/// `@alpha_bot` must not match inside `@alpha_bot2`, a different account.
fn names(text: String, username: String) -> Bool {
  case username {
    "" -> False
    _ ->
      case
        string.split(string.lowercase(text), "@" <> string.lowercase(username))
      {
        [_, ..rest] -> list.any(rest, fn(after) { !continues_name(after) })
        [] -> False
      }
  }
}

fn continues_name(after: String) -> Bool {
  case string.first(after) {
    Ok(character) ->
      string.contains("abcdefghijklmnopqrstuvwxyz0123456789_", character)
    Error(Nil) -> False
  }
}

/// Read a response whose payload does not matter, such as `sendMessage`.
pub fn accepted(body: String) -> Result(Nil, String) {
  json.parse(body, envelope_decoder(decode.success(Nil)))
  |> result.map_error(describe)
  |> result.flatten
}

/// One message worth keeping.
type Post {
  Post(
    chat: Int,
    /// `private`, `group` or `supergroup`.
    kind: String,
    title: String,
    message_id: Int,
    /// The forum topic, or `0` outside one.
    thread: Int,
    user: Int,
    name: String,
    text: String,
    mentioned: List(Int),
    reply_to_user: Int,
    /// The text of the message being replied to, or `""`.
    quoted: String,
  )
}

type Update {
  Update(id: Int, post: Option(Post))
}

/// The sender of a message, reduced to what a label and an allowlist need.
type From {
  From(id: Int, name: String)
}

fn label_of(post: Post) -> String {
  let who = case post.name {
    "" -> int.to_string(post.chat)
    name -> name
  }
  case post.kind, post.title {
    "private", _ -> who <> " (" <> int.to_string(post.chat) <> ")"
    _, "" -> who <> " (" <> int.to_string(post.chat) <> ")"
    _, title ->
      who <> " in " <> title <> " (" <> int.to_string(post.chat) <> ")"
  }
}

/// Every Bot API response is `{"ok": ..., "result": ...}` or `{"ok": false,
/// "description": ...}`, so the envelope is read once and the payload decoder
/// is supplied by the caller.
fn envelope_decoder(
  payload: decode.Decoder(a),
) -> decode.Decoder(Result(a, String)) {
  use ok <- decode.field("ok", decode.bool)
  case ok {
    True -> {
      use result <- decode.optional_field("result", Error(Nil), {
        use value <- decode.then(payload)
        decode.success(Ok(value))
      })
      decode.success(result |> result.replace_error("telegram sent no result"))
    }
    False -> {
      use description <- decode.optional_field(
        "description",
        "telegram rejected the request",
        decode.string,
      )
      decode.success(Error(description))
    }
  }
}

fn update_decoder() -> decode.Decoder(Update) {
  use id <- decode.field("update_id", decode.int)
  // Anything that is not a message — and any message this agent has nothing to
  // say about — decodes to `None` and is only acknowledged.
  use post <- decode.optional_field("message", None, post_decoder())
  decode.success(Update(id: id, post: post))
}

fn post_decoder() -> decode.Decoder(Option(Post)) {
  use chat <- decode.optional_field("chat", 0, decode.at(["id"], decode.int))
  use kind <- decode.then(decode.optionally_at(
    ["chat", "type"],
    "private",
    decode.string,
  ))
  use title <- decode.then(decode.optionally_at(
    ["chat", "title"],
    "",
    decode.string,
  ))
  use message_id <- decode.optional_field("message_id", 0, decode.int)
  use in_topic <- decode.optional_field("is_topic_message", False, decode.bool)
  use thread <- decode.optional_field("message_thread_id", 0, decode.int)
  use sender <- decode.optional_field("from", From(0, ""), sender_decoder())
  use text <- decode.optional_field("text", "", decode.string)
  use entities <- decode.optional_field(
    "entities",
    [],
    decode.list(entity_decoder()),
  )
  use reply_to_user <- decode.then(decode.optionally_at(
    ["reply_to_message", "from", "id"],
    0,
    decode.int,
  ))
  use quoted <- decode.then(decode.optionally_at(
    ["reply_to_message", "text"],
    "",
    decode.string,
  ))
  use quoted_caption <- decode.then(decode.optionally_at(
    ["reply_to_message", "caption"],
    "",
    decode.string,
  ))
  // No chat means it was not a message; no text means a photo, a sticker or a
  // join notice.
  case chat != 0 && string.trim(text) != "" {
    True ->
      decode.success(
        Some(Post(
          chat: chat,
          kind: kind,
          title: title,
          message_id: message_id,
          // `message_thread_id` is also set on a reply inside an ordinary
          // supergroup, where it names a message and not a place to send to.
          thread: case in_topic {
            True -> thread
            False -> 0
          },
          user: sender.id,
          name: sender.name,
          text: text,
          mentioned: entities,
          reply_to_user: reply_to_user,
          quoted: case quoted {
            "" -> quoted_caption
            text -> text
          },
        )),
      )
    False -> decode.success(None)
  }
}

/// The user a `text_mention` entity points at, or `0` for any other entity.
///
/// A plain `mention` carries no id — it is `@username` in the text, which
/// `names` reads — so only the kind that does is collected.
fn entity_decoder() -> decode.Decoder(Int) {
  use kind <- decode.optional_field("type", "", decode.string)
  use user <- decode.then(decode.optionally_at(["user", "id"], 0, decode.int))
  decode.success(case kind {
    "text_mention" -> user
    _ -> 0
  })
}

fn sender_decoder() -> decode.Decoder(From) {
  use id <- decode.field("id", decode.int)
  use username <- decode.optional_field("username", "", decode.string)
  use first <- decode.optional_field("first_name", "", decode.string)
  decode.success(
    From(id: id, name: case username {
      "" -> first
      given -> given
    }),
  )
}

fn describe(error: json.DecodeError) -> String {
  case error {
    json.UnableToDecode(_) -> "telegram sent an unexpected shape"
    _ -> "telegram sent a body that is not JSON"
  }
}

// ---------------------------------------------------------------------------
// The frontend
// ---------------------------------------------------------------------------

/// A Telegram frontend for `glanty_agent/serve`. Start it with `start()`.
pub fn frontend(config: Config) -> Frontend(Cursor) {
  Frontend(
    name: "telegram",
    receive: fn(cursor) { receive(config, cursor) },
    reply: Whole(
      status: fn(conversation, status) { show(config, conversation, status) },
      send: fn(conversation, text) { say(config, conversation, text) },
      // Zero: the driver would cut the answer on raw markdown, possibly inside
      // a code fence. `send_text` splits after rendering instead.
      limit: 0,
    ),
    notify: fn(conversation, notice) {
      say(config, conversation, frontend.notice_text(notice))
    },
  )
}

/// How long to wait after a poll that brought nothing.
///
/// Telegram holds `getUpdates` open for `poll_seconds`, so this normally adds a
/// second to a call that was already slow. It earns its keep against an
/// endpoint that answers immediately, where the driver would otherwise poll as
/// fast as the process can manage.
const idle_pause = 1000

/// How long to wait after a failed poll, so an outage or a revoked token does
/// not become a tight retry loop.
const failure_pause = 3000

pub fn receive(config: Config, cursor: Cursor) -> #(Cursor, Poll) {
  // Nothing should be waiting on an answer by the time the bot asks for more
  // input. If something is, it is left over from a turn that ended badly.
  typing.stop()
  case cursor.pending {
    [incoming, ..rest] -> #(
      Cursor(..cursor, pending: rest),
      hand_over(incoming),
    )
    [] ->
      case host.send(get_updates(config, cursor.offset)) {
        Error(reason) -> {
          pause.milliseconds(failure_pause)
          #(cursor, Failed(reason))
        }
        Ok(response) -> received_body(config, cursor, response.body)
      }
  }
}

fn received_body(
  config: Config,
  cursor: Cursor,
  body: String,
) -> #(Cursor, Poll) {
  case updates_for(body, config.allowed_users, config.identity) {
    Error(reason) -> {
      pause.milliseconds(failure_pause)
      #(cursor, Failed(reason))
    }
    Ok(updates) -> {
      let offset = option.unwrap(updates.offset, cursor.offset)
      case updates.inputs {
        // The batch held nothing for us, but the cursor still moves so
        // the same updates are not delivered again.
        [] -> {
          pause.milliseconds(idle_pause)
          #(Cursor(offset: offset, pending: []), Waiting)
        }
        [incoming, ..rest] -> #(
          Cursor(offset: offset, pending: rest),
          hand_over(incoming),
        )
      }
    }
  }
}

/// Log an input as it is handed to the driver, rather than when the batch was
/// parsed: the log then reads in the order things were actually answered.
fn hand_over(incoming: Incoming) -> Poll {
  log_text(incoming.conversation.label, asked, frontend.text_of(incoming.body))
  Received(incoming)
}

pub fn say(config: Config, conversation: Conversation, text: String) -> Nil {
  case frontend.addressed(conversation) {
    // A problem found while polling has no chat behind it, so there is nobody
    // to tell; it goes to the terminal the bot was started from.
    False -> log(text)
    True -> {
      // Before the answer, never after: a refresh that overtakes the answer
      // leaves "typing…" on the screen with nothing coming.
      typing.stop()
      log_text(conversation.label, answered, text)
      send_text(config, conversation, text)
    }
  }
}

/// Send markdown to a conversation as Telegram HTML, in as many messages as the
/// limit needs.
///
/// A chunk Telegram answers with 400 is resent as plain text, so a rendering
/// mistake costs the formatting and not the message.
pub fn send_text(
  config: Config,
  conversation: Conversation,
  text: String,
) -> Nil {
  list.index_map(telegram_html.convert(text, message_limit), fn(chunk, index) {
    let quote = index == 0
    case deliver(send_html(config, conversation, chunk.html, quote)) {
      Malformed -> {
        deliver(send_to(config, conversation, chunk.plain, quote))
        Nil
      }
      Delivered | Lost -> Nil
    }
  })
  Nil
}

type Delivery {
  Delivered
  /// Telegram answered 400: the request, not the network, was the problem.
  Malformed
  Lost
}

fn deliver(request: HttpRequest) -> Delivery {
  case host.send(request) {
    Error(reason) -> {
      failed("message", "unreachable", reason)
      Lost
    }
    Ok(response) ->
      case accepted(response.body) {
        Ok(Nil) -> Delivered
        Error(reason) -> {
          failed("message", "refused", reason)
          case response.status {
            400 -> Malformed
            _ -> Lost
          }
        }
      }
  }
}

/// Show, or stop showing, that the agent is busy.
///
/// The indicator is not sent from here. `sendChatAction` expires within five
/// seconds and the agent is about to block on a model call for much longer, so
/// the request is handed to `glanty_agent/typing`, which repeats it from
/// somewhere that is not blocked. Every `Thinking` and `Working` asks for the
/// same thing, and asking twice is free, so the driver's status events become
/// one continuous indicator rather than one flash each.
pub fn show(config: Config, conversation: Conversation, status: Status) -> Nil {
  case action_of(status) {
    None -> typing.stop()
    Some(action) ->
      typing.start(chat_action_in(config, conversation, action), beat_interval)
  }
}

/// How often to send `sendChatAction` while the agent is busy.
///
/// Telegram documents the indicator as lasting at most five seconds, so five
/// would be exactly on the edge and a slow round trip would show a gap. Four
/// leaves room. It is well inside the documented ceiling for chat actions of
/// twenty per five seconds to one chat.
const beat_interval = 4000

/// The bot's own log goes to the terminal it was started from; users see
/// `Notice` instead.
pub fn log(line: String) -> Nil {
  io.println("telegram> " <> line)
}

/// The marker for what a user sent.
pub const asked = ">"

/// The marker for what the bot answered.
pub const answered = "<"

fn log_text(label: String, arrow: String, text: String) -> Nil {
  list.each(transcript(label, arrow, text), log)
}

/// One exchange, as the lines to log.
///
/// A model's answer runs to several lines, and the point of the log is to read
/// the conversation as a conversation, so only the first line carries the
/// label and the rest are indented under it.
pub fn transcript(label: String, arrow: String, text: String) -> List(String) {
  case string.split(string.trim(text), "\n") {
    // Nothing was said, so there is nothing to log: a header with no line
    // after it would only be noise. Neither side produces this today — an
    // empty message is filtered out of a batch, and the driver does not send
    // an empty answer — but a lone marker would be worse than silence.
    [] | [""] -> []
    [first, ..rest] -> [
      label <> " " <> arrow <> " " <> first,
      ..list.map(rest, fn(line) { "  " <> line })
    ]
  }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

/// Read the bot's configuration from the environment.
///
///   GLANTY_TELEGRAM_TOKEN          required, from BotFather
///   GLANTY_TELEGRAM_ALLOWED_USERS  required, comma separated user ids
///   GLANTY_TELEGRAM_POLL_SECONDS   default 25
///   GLANTY_TELEGRAM_API_BASE       default https://api.telegram.org
pub fn from_environment() -> Result(Config, String) {
  from_lookup(host.getenv)
}

/// `from_environment` over variables read with `getenv`: a task run in a
/// resident VM notifies with the configuration it was started with.
pub fn from_lookup(getenv: fn(String) -> String) -> Result(Config, String) {
  use token <- result.try(case string.trim(getenv("GLANTY_TELEGRAM_TOKEN")) {
    "" -> Error("set GLANTY_TELEGRAM_TOKEN to the token BotFather gave you")
    token -> Ok(token)
  })
  use allowed <- result.try(
    case user_ids(getenv("GLANTY_TELEGRAM_ALLOWED_USERS")) {
      [] ->
        Error(
          "set GLANTY_TELEGRAM_ALLOWED_USERS to the Telegram user ids allowed to use this bot; the agent runs shell commands as you, so it is not left open",
        )
      allowed -> Ok(allowed)
    },
  )
  Ok(Config(
    token: token,
    api_base: case string.trim(getenv("GLANTY_TELEGRAM_API_BASE")) {
      "" -> "https://api.telegram.org"
      given -> given
    },
    poll_seconds: settings.int_or(getenv("GLANTY_TELEGRAM_POLL_SECONDS"), 25),
    allowed_users: allowed,
    identity: unknown,
  ))
}

/// Parse a comma separated list of user ids, ignoring anything that is not one.
pub fn user_ids(value: String) -> List(Int) {
  value
  |> string.split(",")
  |> list.filter_map(fn(entry) { int.parse(string.trim(entry)) })
}

/// Run the agent as a Telegram bot until input keeps failing.
pub fn main() -> Nil {
  let persona = settings.default_persona
  case settings.from_environment() {
    Error(reason) -> io.println("configuration error: " <> reason)
    Ok(settings) ->
      case from_environment() {
        Error(reason) -> io.println("configuration error: " <> reason)
        Ok(config) -> serve_bot(settings, persona, config, None)
      }
  }
}

/// A bot served beside the main one, in the same VM.
///
/// Each has a token of its own, so it is a separate account in Telegram, and a
/// history directory of its own under `<GLANTY_HISTORY_DIR>/bots/<name>`: a
/// chat of two has the user's id as its id, so two bots talking to the same
/// person would otherwise write one file. Its prompt is found by the username
/// Telegram reports for it (`system_prompt.environment_as`), never by
/// `GLANTY_AGENT_NAME`, which names the main bot.
pub type Bot {
  Bot(name: String, config: Config)
}

/// The extra bots `GLANTY_TELEGRAM_BOTS` lists, or none when it is unset.
///
/// The variable is the path of a JSON array:
///
///     [{"name": "helper", "token_file": "/run/secrets/helper-token",
///       "allowed_users": [11111111]}]
///
/// `token` may be given instead of `token_file`. `allowed_users`, `api_base`
/// and `poll_seconds` default to the main bot's.
pub fn bots_from_environment() -> Result(List(Bot), String) {
  case string.trim(host.getenv("GLANTY_TELEGRAM_BOTS")) {
    "" -> Ok([])
    path -> {
      use text <- result.try(read_text(path))
      bots_from(text, main_defaults(host.getenv), read_text)
    }
  }
}

fn read_text(path: String) -> Result(String, String) {
  simplifile.read(path)
  |> result.map_error(fn(error) {
    "cannot read " <> path <> ": " <> simplifile.describe_error(error)
  })
}

/// The main bot's settings that an extra bot falls back to. No token: that is
/// always the extra bot's own.
fn main_defaults(getenv: fn(String) -> String) -> Config {
  Config(
    token: "",
    api_base: case string.trim(getenv("GLANTY_TELEGRAM_API_BASE")) {
      "" -> "https://api.telegram.org"
      given -> given
    },
    poll_seconds: settings.int_or(getenv("GLANTY_TELEGRAM_POLL_SECONDS"), 25),
    allowed_users: user_ids(getenv("GLANTY_TELEGRAM_ALLOWED_USERS")),
    identity: unknown,
  )
}

/// Parse the `GLANTY_TELEGRAM_BOTS` file. Every entry must be usable: a bot
/// that cannot start is a configuration error, not one bot fewer.
pub fn bots_from(
  text: String,
  defaults: Config,
  read_text: fn(String) -> Result(String, String),
) -> Result(List(Bot), String) {
  let entry = {
    use name <- decode.field("name", decode.string)
    use token <- decode.optional_field("token", "", decode.string)
    use token_file <- decode.optional_field("token_file", "", decode.string)
    use allowed <- decode.optional_field(
      "allowed_users",
      defaults.allowed_users,
      decode.list(decode.int),
    )
    use api_base <- decode.optional_field(
      "api_base",
      defaults.api_base,
      decode.string,
    )
    use poll_seconds <- decode.optional_field(
      "poll_seconds",
      defaults.poll_seconds,
      decode.int,
    )
    decode.success(#(
      name,
      token,
      token_file,
      Config(
        token: "",
        api_base:,
        poll_seconds:,
        allowed_users: allowed,
        identity: unknown,
      ),
    ))
  }
  use entries <- result.try(
    json.parse(text, decode.list(entry))
    |> result.replace_error(
      "GLANTY_TELEGRAM_BOTS must name a JSON array of {name, token or token_file, allowed_users?}",
    ),
  )
  use bots <- result.try(
    list.try_map(entries, fn(entry) {
      let #(name, token, token_file, config) = entry
      use name <- result.try(bot_name(name))
      use token <- result.try(case string.trim(token), string.trim(token_file) {
        "", "" -> Error("bot " <> name <> " has neither token nor token_file")
        "", path -> result.map(read_text(path), string.trim)
        token, _ -> Ok(token)
      })
      case token, config.allowed_users {
        "", _ -> Error("bot " <> name <> " has an empty token")
        _, [] ->
          Error(
            "bot "
            <> name
            <> " has no allowed_users, and GLANTY_TELEGRAM_ALLOWED_USERS is not set either",
          )
        _, _ -> Ok(Bot(name:, config: Config(..config, token:)))
      }
    }),
  )
  let names = list.map(bots, fn(bot) { bot.name })
  case list.length(list.unique(names)) == list.length(names) {
    True -> Ok(bots)
    False -> Error("GLANTY_TELEGRAM_BOTS names a bot twice")
  }
}

/// A bot name becomes a directory, so it is held to `[a-z0-9_-]`.
fn bot_name(name: String) -> Result(String, String) {
  let name = string.trim(name)
  let valid =
    name != ""
    && list.all(string.to_graphemes(name), fn(character) {
      string.contains("abcdefghijklmnopqrstuvwxyz0123456789-_", character)
    })
  case valid {
    True -> Ok(name)
    False ->
      Error(
        "bot name "
        <> string.inspect(name)
        <> " must use only a-z, 0-9, - and _",
      )
  }
}

/// Serve one extra bot until input keeps failing.
pub fn serve_extra(bot: Bot) -> Nil {
  case settings.from_environment() {
    Error(reason) ->
      io.println("configuration error (bot " <> bot.name <> "): " <> reason)
    Ok(settings) ->
      serve_bot(settings, settings.default_persona, bot.config, Some(bot.name))
  }
}

/// `extra` is the name of a bot from `GLANTY_TELEGRAM_BOTS`, or `None` for the
/// main bot.
fn serve_bot(
  settings: settings.Settings,
  persona: String,
  config: Config,
  extra: Option(String),
) -> Nil {
  telemetry.serve_from_environment()
  telemetry.report_from_environment()
  let config = Config(..config, identity: identify(config))
  let derived = case config.identity.username {
    "" -> None
    username -> Some(username)
  }
  let source = case extra {
    None -> system_prompt.environment(system_prompt.text(persona), derived:)
    Some(_) ->
      system_prompt.environment_as(
        system_prompt.text(persona),
        option.map(derived, system_prompt.Identity(_, system_prompt.Derived)),
      )
  }
  let directory = case extra {
    None -> settings.history_directory()
    Some(name) -> settings.history_directory() <> "/bots/" <> name
  }
  case system_prompt.load(source), extra {
    Error(reason), _ -> io.println("system prompt error: " <> reason)
    // An extra bot has no heartbeat: its file and chat belong to the main bot.
    Ok(prompt), Some(_) ->
      case tone.from_environment() {
        Error(reason) -> io.println("configuration error: " <> reason)
        Ok(gate) ->
          serve_with(
            settings,
            config,
            prompt,
            serve.Extras(heartbeat: None, tone: gate, keeper: None),
            directory,
          )
      }
    Ok(prompt), None ->
      case extras(config) {
        Error(reason) -> io.println("configuration error: " <> reason)
        Ok(extras) -> serve_with(settings, config, prompt, extras, directory)
      }
  }
}

/// The heartbeat and the voice check, as the environment configures them.
///
/// A beat goes to `GLANTY_HEARTBEAT_TARGET`, or else where scheduled tasks
/// report: `GLANTY_NOTIFY_CHAT`, or the first allowed user's chat of two.
pub fn extras(config: Config) -> Result(serve.Extras, String) {
  let fallback = case
    string.trim(host.getenv("GLANTY_NOTIFY_CHAT")),
    config.allowed_users
  {
    "", [first, ..] -> Some(int.to_string(first))
    "", [] -> None
    chat, _ -> Some(chat)
  }
  use beat <- result.try(heartbeat.from_environment(fallback))
  use gate <- result.try(tone.from_environment())
  case beat {
    Some(beat) ->
      log(
        "heartbeat every "
        <> int.to_string(beat.every / 60_000)
        <> " min into chat "
        <> beat.target
        <> " from "
        <> beat.file,
      )
    None -> Nil
  }
  case gate {
    Some(gate) ->
      log(
        "tone gate on: "
        <> int.to_string(list.length(gate.rules))
        <> " rule(s), "
        <> case gate.judge {
          Some(_) -> "with jev"
          None -> "patterns only"
        },
      )
    None -> Nil
  }
  Ok(serve.Extras(heartbeat: beat, tone: gate, keeper: None))
}

fn serve_with(
  settings: settings.Settings,
  config: Config,
  prompt: String,
  extras: serve.Extras,
  directory: String,
) -> Nil {
  log(
    "listening for "
    <> int.to_string(list.length(config.allowed_users))
    <> " allowed user(s)",
  )
  // The MCP servers are connected to once, here, as the CLI does. Without
  // them the bot could not take a screenshot to send: a browser lives behind
  // MCP. A server that cannot be reached costs its own tools and is logged.
  let #(all_tools, warnings) = tools.all_with_mcp()
  list.each(warnings, log)
  serve.run_extended(
    serve.Options(
      engine: serve.Engine(..serve.engine(settings), tools: all_tools),
      // One transcript per chat, so a group and a direct message are
      // separate conversations.
      history: fn(conversation) {
        history.jsonl_named(directory, conversation.id)
      },
      memory: fn(_conversation) { directory },
      prompt: prompt,
      max_failures: 5,
    ),
    hooks(config),
    serve.Limits(
      wait: serve.tool_wait,
      parallel: serve.parallel_from_environment(),
    ),
    extras,
    frontend(config),
    start(),
  )
}

/// Ask Telegram who the bot is, and say so when it cannot.
///
/// Without an identity the bot still works in a chat of two. In a group it
/// would hear everything and never be called, which looks like a bot that does
/// not answer, so the reason is logged where the operator will see it.
pub fn identify(config: Config) -> Identity {
  case fetch_identity(config) {
    Ok(identity) -> {
      log("running as @" <> identity.username)
      identity
    }
    Error(reason) -> {
      log(
        "could not ask who this bot is ("
        <> reason
        <> "); it will not answer in groups",
      )
      unknown
    }
  }
}

// ---- sending images ----

@target(erlang)
/// The hooks the bot serves with: every turn gets `send_photo`, bound to the
/// chat that asked, so the model never names a chat and the token never
/// reaches a tool.
fn hooks(config: Config) -> serve.Hooks {
  serve.Hooks(tools_for: fn(incoming: Incoming, base: List(runtime.Tool)) {
    let #(current, _warnings) = tools.refreshed(base)
    list.append(current, [photo_tool(config, incoming.conversation)])
  })
}

@target(javascript)
fn hooks(_config: Config) -> serve.Hooks {
  serve.unchanged()
}

@target(erlang)
/// The `sendPhoto` request for an image file, in the chat and topic of a
/// conversation. The file is read here, so a missing or oversized one fails
/// before anything is sent.
pub fn photo_request(
  config: Config,
  conversation: Conversation,
  path: String,
  caption: String,
) -> Result(HttpRequest, String) {
  let fields =
    list.flatten([
      [#("chat_id", conversation.id)],
      case conversation.thread > 0 {
        True -> [#("message_thread_id", int.to_string(conversation.thread))]
        False -> []
      },
      case string.trim(caption) {
        "" -> []
        text -> [#("caption", string.slice(text, 0, 1000))]
      },
    ])
  use #(boundary, body) <- result.map(photo_body(fields, path))
  HttpRequest(
    method: "POST",
    url: string.append(base(config), "sendPhoto"),
    headers: [
      #("content-type", "multipart/form-data; boundary=" <> boundary),
    ],
    body: body,
  )
}

@target(erlang)
/// Send an image file to a conversation.
pub fn send_photo(
  config: Config,
  conversation: Conversation,
  path: String,
  caption: String,
) -> Result(Nil, String) {
  use request <- result.try(photo_request(config, conversation, path, caption))
  use response <- result.try(host.send(request))
  accepted(response.body)
}

@target(erlang)
/// The tool that sends an image from the workspace to the chat being served.
///
/// It is built for one turn, because which chat it answers to is a property of
/// the turn. Paths are held to the workspace like the file tools', and only
/// images go: otherwise a line of text inside a tool result could talk the
/// agent into posting any file it can read.
pub fn photo_tool(config: Config, conversation: Conversation) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "send_photo",
      description: "Send an image file (png, jpg, gif or webp, up to 10 MiB) from the current workspace to the user in this chat. Use it to show a screenshot or a chart instead of pasting a link.",
      parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"Relative path of the image\"},\"caption\":{\"type\":\"string\"}},\"required\":[\"path\"]}",
    ),
    run: fn(arguments) {
      let decoder = {
        use path <- decode.field("path", decode.string)
        use caption <- decode.optional_field("caption", "", decode.string)
        decode.success(#(path, caption))
      }
      use #(path, caption) <- result.try(
        json.parse(arguments, decoder)
        |> result.map_error(fn(_error) {
          core.InvalidArguments(
            "path must be a string, caption an optional string",
          )
        }),
      )
      use path <- result.try(
        workspace.checked_path(path)
        |> result.map_error(core.InvalidArguments),
      )
      send_photo(config, conversation, path, caption)
      |> result.map(fn(_) { "Sent " <> path })
      |> result.map_error(core.ToolFailed)
    },
  )
}

@target(erlang)
@external(erlang, "glanty_agent_ffi", "photo_body")
fn photo_body(
  fields: List(#(String, String)),
  path: String,
) -> Result(#(String, String), String)

/// How much of a quoted message reaches the model.
const quote_limit = 1000

/// A reply to an earlier message, with that message in front of it.
///
/// Replying to a particular answer is how a person says which one they mean
/// when several are on the screen, and the model sees only the text, so the
/// quoted message is put in front of the reply. A command is left alone: a
/// `/new` sent as a reply is still a command, and a quote would hide it.
pub fn with_quote(text: String, quoted: String) -> String {
  let quoted = string.trim(quoted)
  case quoted == "" || string.starts_with(string.trim(text), "/") {
    True -> text
    False ->
      "[In reply to this earlier message: \""
      <> string.slice(quoted, 0, quote_limit)
      <> "\"]\n"
      <> text
  }
}
