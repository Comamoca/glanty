//// The input and output seam.
////
//// The agent used to read from stdin and write to stdout directly. This module
//// is the type that took that place, so a Telegram bot, a Slack app or an HTTP
//// handler can drive the same loop. It holds pure data and function values
//// only: no IO, no HTTP, no JSON. `glanty_agent/serve` interprets it, and the
//// implementations live under `glanty_agent/frontend/`.
////
//// Whether a frontend can stream is decided by the constructor of `Reply`, not
//// by a flag:
////
//// - `Streamed` gets the answer piece by piece, the way a terminal wants it
//// - `Whole` gets one finished message, the way a messaging app needs it, and
////   in exchange it is told about progress through `Status` — a typing
////   indicator stands in for the text that is not arriving yet
////
//// The driver cannot forget to send status updates to a `Whole` frontend or
//// accidentally buffer for a `Streamed` one, because there is no code path in
//// which the wrong pair of functions is available.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Which conversation an input belongs to and where its answer goes.
///
/// `id` keys the stored history, so it must be stable across restarts: a
/// Telegram chat id, a Slack channel, `"cli"` for the terminal. `label` is for
/// logs and is never used to address anything.
///
/// The rest says where in that conversation the answer belongs, and is `0` or
/// `""` when the platform has no such idea:
///
/// - `thread` is the topic of a forum group, so an answer lands in the topic
///   that asked
/// - `reply_to` is the message being answered, which in a group is what tells
///   people who the answer is for. In a conversation of two the driver keeps
///   it only once another turn of the same conversation runs beside it, or
///   for a turn that only answers late results, so that two answers on their
///   way at once each quote their own question
/// - `route` is opaque to everything but the frontend that wrote it. A frontend
///   that can send an answer somewhere other than the chat — to another agent,
///   say — puts the destination here, because `send` receives only the
///   conversation.
pub type Conversation {
  Conversation(
    id: String,
    label: String,
    thread: Int,
    reply_to: Int,
    route: String,
  )
}

/// A conversation with nowhere in particular to put the answer: the whole chat.
pub fn conversation(id id: String, label label: String) -> Conversation {
  Conversation(id: id, label: label, thread: 0, reply_to: 0, route: "")
}

/// Whether a sender is a person, another agent, or the agent's own timer.
///
/// The difference is authority, not manners: a person who is allowed to use the
/// agent may ask it to run commands, and another agent's message is a request
/// to weigh. The driver hands this to whoever decides which tools a turn gets.
///
/// `Heartbeat` is a message the driver made up itself on a schedule
/// (`glanty_agent/heartbeat`). It has the owner's authority, since the owner
/// wrote the checklist it carries, but nobody is waiting on the screen: its
/// turn shows no progress, and an answer that only acknowledges it is not
/// sent.
pub type Origin {
  Human
  Peer
  Heartbeat
}

/// Who said it. `id` is the platform's own identifier and the only thing to
/// authorize on; `name` is what the sender calls themselves, can change, and
/// is for reading.
pub type Sender {
  Sender(id: String, name: String, origin: Origin)
}

/// A sender nobody needs to tell apart, such as the one person at a terminal.
pub const anonymous = Sender(id: "", name: "", origin: Human)

/// Who an input is meant for.
pub type Audience {
  /// A conversation of two: whatever is said is said to the agent.
  Direct
  /// A room with other people in it. `addressed` is whether this message is
  /// for the agent; the rest is overheard, kept for context, and never
  /// answered.
  Group(addressed: Bool)
}

/// What a user sent.
pub type Body {
  /// Something to answer.
  Say(text: String)
  /// A slash command. `name` has no leading slash; `argument` is the rest of
  /// the line, which is `""` for a bare command.
  Command(name: String, argument: String)
}

/// One input, with the conversation it came from and who sent it.
pub type Incoming {
  Incoming(
    conversation: Conversation,
    body: Body,
    sender: Sender,
    audience: Audience,
  )
}

/// An input in a conversation of two, from a sender who needs no name.
pub fn incoming(
  conversation conversation: Conversation,
  body body: Body,
) -> Incoming {
  Incoming(
    conversation: conversation,
    body: body,
    sender: anonymous,
    audience: Direct,
  )
}

/// What to store in the history for something said in a group.
///
/// Several people share one transcript, and the model only ever sees roles, so
/// the speaker is put in the text. A conversation of two is stored as typed.
pub fn attributed(incoming: Incoming, text: String) -> String {
  case incoming.audience, incoming.sender.name {
    Direct, _ -> text
    Group(..), "" -> text
    Group(..), name -> "[" <> name <> "] " <> text
  }
}

/// The result of asking a frontend for input.
///
/// `Waiting` exists for frontends that poll: an empty long poll is not an
/// error and not the end, so the driver simply asks again.
pub type Poll {
  Received(incoming: Incoming)
  Waiting
  /// No further input will arrive; the driver stops.
  Closed
  /// Reading input failed. The driver reports it and keeps going, up to a
  /// limit of consecutive failures.
  Failed(reason: String)
}

/// Progress reported to a frontend that cannot stream.
///
/// This is the substitute for streaming, not a log: it says what the agent is
/// doing right now so the frontend can show it the way its platform does.
pub type Status {
  /// A model invocation is in flight.
  Thinking
  /// A tool is running.
  Working(tool: String)
  /// The turn is over; nothing more is coming.
  Settled
}

/// Something to tell the user that is not the model's answer.
pub type Notice {
  /// A failure: a model error, a turn limit, an unknown command.
  Problem(reason: String)
  /// A remark: the help text, a confirmation that history was cleared.
  Note(text: String)
}

/// Something that happened in the middle of a turn that the user is told about
/// as a message of its own, appended after the ones before it.
///
/// Tools run in the background, so a turn no longer goes quiet until its
/// answer: the user hears that work started, then each result as it lands,
/// then the answer.
pub type Progress {
  /// The model asked for tools. `text` is what it said alongside them, which
  /// is shown instead of the tool names when there is any.
  Started(text: String, tools: List(String))
  /// One tool came back. `ok` is whether it succeeded, and `output` is its
  /// result or the reason it failed.
  Landed(tool: String, ok: Bool, output: String)
  /// The turn stopped waiting for a tool that is still running. Its result
  /// will arrive later, as a `Landed` and an answer of its own.
  StillRunning(tool: String)
}

/// The longest stretch of a tool's output repeated to the user. The model gets
/// all of it; the user gets enough to see what happened.
pub const progress_preview = 300

/// A progress message as text.
pub fn progress_text(progress: Progress) -> String {
  case progress {
    Started("", tools) -> "working on: " <> string.join(tools, ", ")
    Started(text, _) -> text
    Landed(tool, True, "") -> tool <> " finished"
    Landed(tool, True, output) -> tool <> " finished:\n" <> preview(output)
    Landed(tool, False, reason) -> tool <> " failed: " <> preview(reason)
    StillRunning(tool) ->
      tool
      <> " is still running in the background; its result will follow when it finishes"
  }
}

fn preview(text: String) -> String {
  let text = string.trim(text)
  case string.length(text) > progress_preview {
    False -> text
    True -> string.slice(text, 0, progress_preview) <> "…"
  }
}

/// How answers are delivered. Streaming ability is the choice of constructor.
pub type Reply {
  /// A frontend that can show text as it arrives.
  ///
  /// `open` runs once before the first piece of an answer, `delta` for each
  /// piece, and `close` once after the last one — and only when at least one
  /// piece was sent, so a turn that produced no text leaves no empty line
  /// behind. The pieces of one turn always spell out the whole answer, which
  /// is why the driver never sends it a second time.
  Streamed(
    open: fn(Conversation) -> Nil,
    delta: fn(Conversation, String) -> Nil,
    close: fn(Conversation) -> Nil,
  )
  /// A frontend that can only send finished messages.
  ///
  /// `status` is called whenever the agent starts waiting on something, which
  /// is what a messaging app turns into a typing indicator. `limit` is the
  /// longest message the platform accepts, in characters; the driver splits
  /// longer answers with `chunks`, and `0` means no limit.
  Whole(
    status: fn(Conversation, Status) -> Nil,
    send: fn(Conversation, String) -> Nil,
    limit: Int,
  )
}

/// One way of talking to users.
///
/// `state` is whatever the frontend needs to carry between reads — a long poll
/// offset, a queue of buffered inputs — and the driver threads it through
/// without looking inside. A frontend that needs nothing uses `Nil`.
///
/// `receive` is called from the serving process, and is called again as soon
/// as an input has been handed out, not once it has been answered: on Erlang
/// every turn runs in a process of its own. `reply` and `notify` are called
/// from those turn processes as well as the serving one, several at once, so they must not depend on
/// which process calls them — no process dictionary, no receiving on a subject
/// the serving process owns. Whatever a frontend collects through them is
/// complete only once `serve.run` has returned.
pub type Frontend(state) {
  Frontend(
    /// For logs and error messages.
    name: String,
    receive: fn(state) -> #(state, Poll),
    reply: Reply,
    notify: fn(Conversation, Notice) -> Nil,
  )
}

/// The conversation to use for a problem that happened before any real
/// conversation was known — a failed poll has no chat to answer in.
///
/// It carries the frontend's name so a log line says where it came from, and an
/// empty id so nothing tries to address it.
pub fn nowhere(name: String) -> Conversation {
  conversation(id: "", label: name)
}

/// Whether a conversation can actually be written to.
///
/// A frontend that can only send to a real chat — Telegram cannot invent one —
/// should log an unaddressed notice instead of trying to deliver it.
pub fn addressed(conversation: Conversation) -> Bool {
  conversation.id != ""
}

/// Whether this frontend receives answers as they are produced.
pub fn streams(reply: Reply) -> Bool {
  case reply {
    Streamed(..) -> True
    Whole(..) -> False
  }
}

/// The longest message a frontend accepts, or `0` when it does not care.
pub fn limit(reply: Reply) -> Int {
  case reply {
    Streamed(..) -> 0
    Whole(limit:, ..) -> limit
  }
}

/// Read one line of user input as a body.
///
/// A leading slash makes it a command, so `"/new"` and `"/model gpt"` are
/// commands and everything else — including a line that merely contains a
/// slash — is speech. Telegram's `"/new@some_bot"` form has the mention
/// stripped, since the bot already knows it is itself.
pub fn body_of(text: String) -> Body {
  let trimmed = string.trim(text)
  case string.starts_with(trimmed, "/") {
    False -> Say(trimmed)
    True -> {
      let #(word, argument) = case string.split_once(trimmed, " ") {
        Ok(#(word, rest)) -> #(word, string.trim(rest))
        Error(Nil) -> #(trimmed, "")
      }
      let name = string.drop_start(word, 1)
      let name = case string.split_once(name, "@") {
        Ok(#(bare, _mention)) -> bare
        Error(Nil) -> name
      }
      Command(string.lowercase(name), argument)
    }
  }
}

/// Whom a command line is addressed to: the `bot` of `"/new@bot"`, lowercased,
/// or `None` for a bare `"/new"` and for anything that is not a command.
///
/// `body_of` throws this away, because a bot in a chat of two knows the command
/// is for it. In a group the same line may be for a different bot, so a
/// frontend asks here first.
pub fn command_target(text: String) -> Option(String) {
  let trimmed = string.trim(text)
  case string.starts_with(trimmed, "/") {
    False -> None
    True -> {
      let word = case string.split_once(trimmed, " ") {
        Ok(#(word, _)) -> word
        Error(Nil) -> trimmed
      }
      case string.split_once(word, "@") {
        Ok(#(_, target)) -> Some(string.lowercase(target))
        Error(Nil) -> None
      }
    }
  }
}

/// What the user actually typed, reconstructed from the parsed body.
///
/// The counterpart to `body_of`, for a frontend that wants to log an input the
/// way it arrived rather than the way it was classified.
pub fn text_of(body: Body) -> String {
  case body {
    Say(text) -> text
    Command(name, "") -> "/" <> name
    Command(name, argument) -> "/" <> name <> " " <> argument
  }
}

/// Split text into pieces no longer than `limit` characters.
///
/// Breaks at line ends where it can, so a chunked answer does not lose its
/// shape, and cuts mid-line only when a single line is itself too long. A
/// `limit` of `0` or less means everything fits.
pub fn chunks(text: String, limit: Int) -> List(String) {
  case limit <= 0 || string.length(text) <= limit {
    True -> [text]
    False ->
      string.split(text, "\n")
      |> list.flat_map(fn(line) { cut(line, limit) })
      |> pack(limit, "", [])
  }
}

/// Split one line that may be longer than the limit into pieces that fit.
fn cut(line: String, limit: Int) -> List(String) {
  case string.length(line) <= limit {
    True -> [line]
    False -> [
      string.slice(line, 0, limit),
      ..cut(string.drop_start(line, limit), limit)
    ]
  }
}

/// Greedily join lines that already fit into as few messages as possible.
fn pack(
  lines: List(String),
  limit: Int,
  current: String,
  done: List(String),
) -> List(String) {
  case lines {
    [] ->
      list.reverse(case current {
        "" -> done
        _ -> [current, ..done]
      })
    [line, ..rest] -> {
      let joined = case current {
        "" -> line
        _ -> current <> "\n" <> line
      }
      case string.length(joined) <= limit {
        True -> pack(rest, limit, joined, done)
        False ->
          case current {
            "" -> pack(rest, limit, line, done)
            _ -> pack(rest, limit, line, [current, ..done])
          }
      }
    }
  }
}

/// A one line rendering of a notice, for frontends that have one text channel.
pub fn notice_text(notice: Notice) -> String {
  case notice {
    Problem(reason) -> "error: " <> reason
    Note(text) -> text
  }
}

/// A short description of a status, for logs and for platforms that can show
/// words rather than an indicator.
pub fn status_text(status: Status) -> String {
  case status {
    Thinking -> "thinking"
    Working(tool) -> "running " <> tool
    Settled -> "done"
  }
}
