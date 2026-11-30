//// Conversation history storage.
////
//// The CLI depends on this small function-based interface rather than on
//// a file format, so another backend can replace it without changing the
//// agent.

import filepath
import glanty/core
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile
import storail

pub type HistoryStore {
  HistoryStore(
    load: fn() -> Result(core.Session, String),
    save: fn(core.Session) -> Result(Nil, String),
    /// Writes only what `append` adds, leaving the rest of the stored
    /// conversation untouched, so a crash while writing can lose at most the
    /// line being written. `None` for a store that can only save the whole
    /// session.
    extend: Option(
      fn(List(core.Message), List(core.CompactionEntry), Option(String)) ->
        Result(Nil, String),
    ),
    /// Opens the journal of a turn that is about to start. `None` for a store
    /// that keeps nothing of a turn before it finishes.
    journal: Option(fn() -> Result(Journal, String)),
    /// A cheap token that changes whenever the stored conversation does, so a
    /// reader that keeps what it loaded can tell whether it is still current
    /// without reading it again. `None` for a store that cannot say, which is
    /// then loaded every time.
    revision: Option(fn() -> Result(String, String)),
    /// `hollow(load())`, read without ever holding the whole conversation at
    /// once. Parsing a 26 MB file in one piece takes over 100 MB for a moment,
    /// which the VM keeps long after it is freed. `None` for a store that can
    /// only do it the long way.
    recent: Option(fn() -> Result(core.Session, String)),
  )
}

/// What a turn has produced so far, kept apart from the conversation until the
/// turn finishes.
///
/// Turns of one conversation run side by side, so a turn's messages cannot go
/// into the conversation as they are made: another turn's would land between
/// a call and its result. They go here instead, and `append_turn` moves them
/// into the conversation in one piece, noting `id` so that a journal left
/// behind by a crash can be told from one whose turn was stored.
pub type Journal {
  Journal(
    id: String,
    /// Replaces what the journal holds with everything the turn has produced
    /// so far.
    save: fn(List(core.Message)) -> Result(Nil, String),
    /// Throws the journal away, once the turn is stored or given up.
    discard: fn() -> Nil,
  )
}

/// A store that can only load the whole conversation and save the whole of
/// it, such as one held in memory.
pub fn whole(
  load load: fn() -> Result(core.Session, String),
  save save: fn(core.Session) -> Result(Nil, String),
) -> HistoryStore {
  HistoryStore(
    load:,
    save:,
    extend: None,
    journal: None,
    revision: None,
    recent: None,
  )
}

/// A store for the one conversation of a single-chat frontend.
pub fn jsonl_store(storage_path: String) -> HistoryStore {
  jsonl_named(storage_path, "main")
}

/// A store for one named conversation, so a frontend serving many chats keeps
/// one transcript per chat rather than interleaving them.
///
/// The conversation is a file with one JSON object per line, each a message or
/// a summary, and a turn's messages are appended as the turn produces them. A
/// write that is cut short leaves a last line without its newline, which
/// `load` leaves out and the next append rewrites away. A conversation that
/// an earlier version stored as a Storail JSON file is read from there once
/// and written out as lines.
pub fn jsonl_named(storage_path: String, name: String) -> HistoryStore {
  let id = file_name(name)
  let directory = filepath.join(storage_path, "data/conversations")
  let path = filepath.join(directory, id <> ".jsonl")
  let legacy = legacy_load(storage_path, id)
  HistoryStore(
    load: fn() { load_lines(directory, path, legacy) },
    save: fn(session) { rewrite(directory, path, session) },
    extend: Some(fn(messages, compactions, turn) {
      extend_lines(directory, path, messages, compactions, turn)
    }),
    journal: Some(fn() { open_journal(directory, id) }),
    revision: Some(fn() { file_revision(path) }),
    recent: recent_reader(directory, path, legacy),
  )
}

/// `stored` with every message before the latest cut emptied of its text.
///
/// Nothing a turn does reads those messages: `compaction.project` and
/// `compaction.prepare` start at the latest cut, and `search_history` reads
/// the store itself. What still matters about them is how many there are and
/// what kind each is, because cut points, `Addition.base` and `/continue`
/// count positions in the whole conversation. A blank keeps both, so the keeper
/// holds, and every turn is sent, the part the model sees rather than the whole
/// transcript. On a conversation of 36,000 messages that is the difference
/// between copying a few hundred kilobytes and copying 60 MB into every turn.
///
/// The result must never be saved whole: it is a view, not the conversation.
pub fn hollow(stored: core.Session) -> core.Session {
  case list.last(stored.compactions) {
    Error(Nil) -> stored
    Ok(latest) -> {
      let #(before, after) =
        list.split(stored.messages, latest.first_kept_index)
      core.Session(
        ..stored,
        messages: list.append(list.map(before, blank), after),
      )
    }
  }
}

fn blank(message: core.Message) -> core.Message {
  case message {
    core.SystemMessage(_) -> core.SystemMessage("")
    core.UserMessage(_) -> core.UserMessage("")
    core.AssistantMessage(_, calls) ->
      core.AssistantMessage(
        "",
        list.map(calls, fn(call) { core.ToolCall(..call, arguments: "") }),
      )
    core.ToolResultMessage(..) as result ->
      core.ToolResultMessage(..result, content: "")
  }
}

@target(javascript)
fn recent_reader(
  _directory: String,
  _path: String,
  _legacy: fn() -> Result(core.Session, String),
) -> Option(fn() -> Result(core.Session, String)) {
  None
}

@target(erlang)
fn recent_reader(
  directory: String,
  path: String,
  legacy: fn() -> Result(core.Session, String),
) -> Option(fn() -> Result(core.Session, String)) {
  Some(fn() {
    case read_recent(path) {
      Error(NoFile) -> load_lines(directory, path, legacy) |> result.map(hollow)
      Error(CannotRead(reason)) ->
        Error("could not read conversation history: " <> reason)
      Ok(session) -> session
    }
  })
}

@target(erlang)
/// Why the lines of a file could not be gone through. The FFI builds these.
type LineFailure {
  NoFile
  CannotRead(String)
}

@target(erlang)
/// Every complete line of the file at `path`, without its newline, fed to
/// `with` one at a time. A last line without a newline is a write that was cut
/// short and is left out, as `parse_lines` does.
@external(erlang, "glanty_agent_ffi", "fold_lines")
fn fold_lines(
  path: String,
  initial: a,
  with: fn(a, String) -> a,
) -> Result(a, LineFailure)

@target(erlang)
@external(erlang, "glanty_agent_keeper_ffi", "unshare")
fn unshare(message: core.Message) -> core.Message

@target(erlang)
/// `hollow(parse_lines(file))` in two passes over the file. The first finds the
/// summaries, and so the latest cut; the second decodes one message at a time
/// and blanks it at once when it lies before the cut. What is held at any
/// moment is the hollow conversation and one line, never the whole file.
fn read_recent(
  path: String,
) -> Result(Result(core.Session, String), LineFailure) {
  use summaries <- result.try(fold_lines(path, Ok([]), summary_line))
  case summaries {
    Error(reason) -> Ok(Error(reason))
    Ok(reversed) -> {
      let compactions = list.reverse(reversed)
      let cut = latest_cut(compactions)
      use read <- result.map(
        fold_lines(path, Ok(#(0, [])), fn(acc, line) {
          message_line(acc, line, cut)
        }),
      )
      use #(_, messages) <- result.map(read)
      core.Session(messages: list.reverse(messages), compactions:)
    }
  }
}

@target(erlang)
/// A line this module writes for a message starts like this, so the first
/// pass can pass over it without decoding it. Any other line is decoded.
const message_prefix = "{\"kind\":\"message\""

@target(erlang)
fn summary_line(
  acc: Result(List(core.CompactionEntry), String),
  line: String,
) -> Result(List(core.CompactionEntry), String) {
  use found <- result.try(acc)
  use <- bool.guard(string.starts_with(line, message_prefix), Ok(found))
  case decode_line(line) {
    Ok(EntryCompaction(compaction)) -> Ok([compaction, ..found])
    Ok(_) -> Ok(found)
    Error(reason) -> Error(reason)
  }
}

@target(erlang)
fn message_line(
  acc: Result(#(Int, List(core.Message)), String),
  line: String,
  cut: Int,
) -> Result(#(Int, List(core.Message)), String) {
  use #(index, messages) <- result.try(acc)
  case decode_line(line) {
    Ok(EntryMessage(message)) -> {
      // A blank still names its tool calls, and those names are slices of the
      // line; copied out, the line can go.
      let kept = case index < cut {
        True -> unshare(blank(message))
        False -> message
      }
      Ok(#(index + 1, [kept, ..messages]))
    }
    Ok(_) -> Ok(#(index, messages))
    Error(reason) -> Error(reason)
  }
}

@target(erlang)
fn decode_line(line: String) -> Result(Entry, String) {
  case string.trim(line) {
    "" -> Ok(EntryOther)
    trimmed ->
      json.parse(trimmed, entry_decoder())
      |> result.replace_error("the conversation history is damaged")
  }
}

/// The size, modification time and inode of the conversation file. Every
/// append changes the size and every rewrite goes through a rename, so the
/// token changes with each write.
fn file_revision(path: String) -> Result(String, String) {
  case simplifile.file_info(path) {
    Ok(info) ->
      Ok(
        int.to_string(info.size)
        <> ":"
        <> int.to_string(info.mtime_seconds)
        <> ":"
        <> int.to_string(info.inode),
      )
    Error(simplifile.Enoent) -> Ok("absent")
    Error(reason) -> Error(file_failure("read", reason))
  }
}

/// Read the Storail JSON file an earlier version wrote.
fn legacy_load(
  storage_path: String,
  id: String,
) -> fn() -> Result(core.Session, String) {
  let collection =
    storail.Collection(
      name: "conversations",
      to_json: encode_session,
      decoder: session_decoder(),
      config: storail.Config(storage_path: storage_path),
    )
  let key = storail.key(collection, id)
  fn() {
    case storail.optional_read(key) {
      Ok(Some(history)) -> Ok(history)
      Ok(None) -> Ok(core.Session([], []))
      Error(_) -> Error("could not load conversation history")
    }
  }
}

fn load_lines(
  directory: String,
  path: String,
  legacy: fn() -> Result(core.Session, String),
) -> Result(core.Session, String) {
  case simplifile.read(path) {
    Ok(text) -> parse_lines(text)
    Error(simplifile.Enoent) -> {
      use old <- result.try(legacy())
      case old.messages, old.compactions {
        [], [] -> Ok(old)
        _, _ -> {
          use Nil <- result.try(rewrite(directory, path, old))
          Ok(old)
        }
      }
    }
    Error(reason) -> Error(file_failure("read", reason))
  }
}

/// Every complete line of `text`. What follows the last newline is a write
/// that was cut short, or nothing, and is left out. A complete line that is
/// not understood is an error rather than skipped, since the messages after
/// it would change their positions; only a line of a kind this version does
/// not know is passed over.
fn parse_lines(text: String) -> Result(core.Session, String) {
  let complete = case list.reverse(string.split(text, "\n")) {
    [_unfinished, ..before] -> list.reverse(before)
    [] -> []
  }
  use entries <- result.try(
    list.try_map(complete, fn(line) {
      case string.trim(line) {
        "" -> Ok(EntryOther)
        trimmed ->
          json.parse(trimmed, entry_decoder())
          |> result.replace_error("the conversation history is damaged")
      }
    }),
  )
  Ok(core.Session(
    messages: list.filter_map(entries, fn(entry) {
      case entry {
        EntryMessage(message) -> Ok(message)
        _ -> Error(Nil)
      }
    }),
    compactions: list.filter_map(entries, fn(entry) {
      case entry {
        EntryCompaction(compaction) -> Ok(compaction)
        _ -> Error(Nil)
      }
    }),
  ))
}

/// Replace the file with `session`, through a temporary file so that a crash
/// leaves either the old conversation or the new one.
fn rewrite(
  directory: String,
  path: String,
  session: core.Session,
) -> Result(Nil, String) {
  use Nil <- result.try(make_directory(directory))
  let temporary = path <> ".tmp"
  use Nil <- result.try(
    simplifile.write(
      temporary,
      encode_lines(session.messages, session.compactions),
    )
    |> result.map_error(file_failure("write", _)),
  )
  simplifile.rename(temporary, path)
  |> result.map_error(file_failure("write", _))
}

fn extend_lines(
  directory: String,
  path: String,
  messages: List(core.Message),
  compactions: List(core.CompactionEntry),
  turn: Option(String),
) -> Result(Nil, String) {
  use Nil <- result.try(make_directory(directory))
  // Only the last byte says whether the last write finished, so a long
  // conversation is not read in full on every append.
  use Nil <- result.try(case last_byte(path) {
    Ok(<<>>) | Ok(<<"\n">>) | Error(Nil) -> Ok(Nil)
    Ok(_) -> {
      // The last write was cut short; appending to it would glue the new
      // line onto the half-written one.
      use text <- result.try(
        simplifile.read(path) |> result.map_error(file_failure("read", _)),
      )
      use kept <- result.try(parse_lines(text))
      rewrite(directory, path, kept)
    }
  })
  let marker = case turn {
    Some(id) -> turn_line(id)
    None -> ""
  }
  simplifile.append(path, encode_lines(messages, compactions) <> marker)
  |> result.map_error(file_failure("write", _))
}

fn make_directory(directory: String) -> Result(Nil, String) {
  simplifile.create_directory_all(directory)
  |> result.map_error(file_failure("write", _))
}

fn file_failure(action: String, reason: simplifile.FileError) -> String {
  "could not "
  <> action
  <> " conversation history: "
  <> simplifile.describe_error(reason)
}

fn encode_lines(
  messages: List(core.Message),
  compactions: List(core.CompactionEntry),
) -> String {
  let lines =
    list.append(
      list.map(messages, fn(message) {
        json.object([
          #("kind", json.string("message")),
          #("message", encode_message(message)),
        ])
      }),
      list.map(compactions, fn(compaction) {
        json.object([
          #("kind", json.string("compaction")),
          #("compaction", encode_compaction(compaction)),
        ])
      }),
    )
  list.map(lines, fn(line) { json.to_string(line) <> "\n" })
  |> string.concat
}

type Entry {
  EntryMessage(core.Message)
  EntryCompaction(core.CompactionEntry)
  EntryOther
}

fn entry_decoder() -> decode.Decoder(Entry) {
  use kind <- decode.field("kind", decode.string)
  case kind {
    "message" -> {
      use message <- decode.field("message", message_decoder())
      decode.success(EntryMessage(message))
    }
    "compaction" -> {
      use compaction <- decode.field("compaction", compaction_decoder())
      decode.success(EntryCompaction(compaction))
    }
    _ -> decode.success(EntryOther)
  }
}

/// What one turn adds to a conversation, relative to the history it started
/// from.
///
/// Turns of one conversation can run side by side, each on the history as it
/// was when it started. None of them may save that history back, because it
/// would erase whatever another turn appended in the meantime. A turn hands
/// over only what it produced, and `append` puts that after everything stored.
pub type Addition {
  Addition(
    /// How many messages the history the turn started from had. That history
    /// is a prefix of the stored one: nothing but appending happens to it.
    base: Int,
    /// The turn's own messages, in order, with every call followed by its
    /// results. They stay together at the end of the stored history.
    messages: List(core.Message),
    /// Summaries the turn made of its starting history. Their cut points index
    /// that history, so they index the stored one the same way.
    compactions: List(core.CompactionEntry),
  )
}

/// The stored history with `addition` put after everything in it.
///
/// A summary is kept only when its cut point lies inside the history the turn
/// started from and after the stored history's latest cut. Behind the latest
/// cut it would summarize less than the one already kept, and past `base` it
/// would hide messages it never saw: another turn's, appended after the
/// snapshot was taken.
pub fn merge(
  stored: core.Session,
  addition: Addition,
) -> Result(core.Session, String) {
  use <- bool.guard(
    when: list.length(stored.messages) < addition.base,
    return: Error(
      "the stored conversation is shorter than the one this turn started from",
    ),
  )
  Ok(core.Session(
    messages: list.append(stored.messages, addition.messages),
    compactions: list.fold(
      addition.compactions,
      stored.compactions,
      fn(kept, entry) {
        case
          entry.first_kept_index <= addition.base
          && entry.first_kept_index > latest_cut(kept)
        {
          True -> list.append(kept, [entry])
          False -> kept
        }
      },
    ),
  ))
}

/// Put what a turn produced at the end of the stored conversation, and return
/// the conversation as stored.
///
/// It reads the store, merges, and writes only what the merge added when the
/// store can extend, or the whole conversation otherwise. It is atomic only
/// when every write to this conversation goes through one process;
/// `glanty_agent/keeper` is that process.
pub fn append(
  store: HistoryStore,
  addition: Addition,
) -> Result(core.Session, String) {
  append_turn(store, addition, None)
}

/// `append` for what the turn behind `journal` produced: the same lines, then
/// one saying that this turn is now in the conversation.
pub fn append_turn(
  store: HistoryStore,
  addition: Addition,
  turn: Option(String),
) -> Result(core.Session, String) {
  use stored <- result.try(store.load())
  append_onto(store, stored, addition, turn)
}

/// `append_turn` for a caller that already holds what is stored, such as a
/// keeper that checked `revision` and found nothing changed since it loaded.
pub fn append_onto(
  store: HistoryStore,
  stored: core.Session,
  addition: Addition,
  turn: Option(String),
) -> Result(core.Session, String) {
  use merged <- result.try(merge(stored, addition))
  use Nil <- result.try(case store.extend {
    Some(extend) ->
      extend(
        addition.messages,
        list.drop(merged.compactions, list.length(stored.compactions)),
        turn,
      )
    None -> store.save(merged)
  })
  Ok(merged)
}

fn latest_cut(compactions: List(core.CompactionEntry)) -> Int {
  case list.last(compactions) {
    Ok(entry) -> entry.first_kept_index
    Error(Nil) -> 0
  }
}

/// A conversation name reduced to something safe to put in a path.
///
/// Conversation ids come from whatever platform produced them — a Telegram
/// group id is negative, a Slack channel is mixed case — and they end up as a
/// file name, so anything that is not a letter, a digit, a dash or an
/// underscore is replaced rather than escaped.
pub fn file_name(name: String) -> String {
  let cleaned =
    name
    |> string.to_graphemes
    |> list.map(fn(character) {
      case is_plain(character) {
        True -> character
        False -> "_"
      }
    })
    |> string.concat
  case cleaned {
    "" -> "main"
    safe -> safe
  }
}

fn is_plain(character: String) -> Bool {
  case character {
    "-" | "_" -> True
    _ ->
      string.contains(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
        character,
      )
  }
}

fn encode_session(session: core.Session) -> json.Json {
  json.object([
    #("version", json.int(2)),
    #("messages", json.array(session.messages, encode_message)),
    #("compactions", json.array(session.compactions, encode_compaction)),
  ])
}

fn session_decoder() -> decode.Decoder(core.Session) {
  decode.one_of(
    decode.list(message_decoder())
      |> decode.map(fn(messages) { core.Session(messages, []) }),
    or: [
      {
        use messages <- decode.field("messages", decode.list(message_decoder()))
        use compactions <- decode.field(
          "compactions",
          decode.list(compaction_decoder()),
        )
        decode.success(core.Session(messages, compactions))
      },
    ],
  )
}

fn encode_compaction(entry: core.CompactionEntry) -> json.Json {
  json.object([
    #("summary", json.string(entry.summary)),
    #("first_kept_index", json.int(entry.first_kept_index)),
    #("tokens_before", json.int(entry.tokens_before)),
  ])
}

fn compaction_decoder() -> decode.Decoder(core.CompactionEntry) {
  use summary <- decode.field("summary", decode.string)
  use first_kept_index <- decode.field("first_kept_index", decode.int)
  use tokens_before <- decode.field("tokens_before", decode.int)
  decode.success(core.CompactionEntry(summary, first_kept_index, tokens_before))
}

fn encode_message(message: core.Message) -> json.Json {
  case message {
    core.SystemMessage(content) ->
      json.object([
        #("role", json.string("system")),
        #("content", json.string(content)),
      ])
    core.UserMessage(content) ->
      json.object([
        #("role", json.string("user")),
        #("content", json.string(content)),
      ])
    core.AssistantMessage(content, calls) ->
      json.object([
        #("role", json.string("assistant")),
        #("content", json.string(content)),
        #("tool_calls", json.array(calls, encode_tool_call)),
      ])
    core.ToolResultMessage(tool_call_id:, name:, content:, failed:) ->
      json.object([
        #("role", json.string("tool")),
        #("tool_call_id", json.string(tool_call_id)),
        #("name", json.string(name)),
        #("content", json.string(content)),
        #("failed", json.bool(failed)),
      ])
  }
}

fn encode_tool_call(call: core.ToolCall) -> json.Json {
  json.object([
    #("id", json.string(call.id)),
    #("name", json.string(call.name)),
    #("arguments", json.string(call.arguments)),
    #("complete", json.bool(call.complete)),
  ])
}

fn message_decoder() -> decode.Decoder(core.Message) {
  use role <- decode.field("role", decode.string)
  case role {
    "system" -> {
      use content <- decode.field("content", decode.string)
      decode.success(core.SystemMessage(content))
    }
    "user" -> {
      use content <- decode.field("content", decode.string)
      decode.success(core.UserMessage(content))
    }
    "assistant" -> {
      use content <- decode.field("content", decode.string)
      use calls <- decode.field("tool_calls", decode.list(tool_call_decoder()))
      decode.success(core.AssistantMessage(content, calls))
    }
    "tool" -> {
      use tool_call_id <- decode.field("tool_call_id", decode.string)
      use name <- decode.field("name", decode.string)
      use content <- decode.field("content", decode.string)
      use failed <- decode.field("failed", decode.bool)
      decode.success(core.ToolResultMessage(
        tool_call_id:,
        name:,
        content:,
        failed:,
      ))
    }
    _ -> decode.failure(core.UserMessage(""), expected: "conversation message")
  }
}

fn tool_call_decoder() -> decode.Decoder(core.ToolCall) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use arguments <- decode.field("arguments", decode.string)
  use complete <- decode.field("complete", decode.bool)
  decode.success(core.ToolCall(id:, name:, arguments:, complete:))
}

/// The line that says the turn `id` is stored, written in the same append as
/// its messages.
fn turn_line(id: String) -> String {
  json.to_string(
    json.object([#("kind", json.string("turn")), #("id", json.string(id))]),
  )
  <> "\n"
}

/// A journal for one new turn of the conversation `name`, in a file beside
/// the conversation's own. It exists only while the turn runs, so one that is
/// found later belongs to a turn that did not finish.
fn open_journal(directory: String, name: String) -> Result(Journal, String) {
  use Nil <- result.try(make_directory(directory))
  let id =
    crypto.strong_random_bytes(12)
    |> bit_array.base16_encode
    |> string.lowercase
  let path = filepath.join(directory, name <> ".turn-" <> id <> ".jsonl")
  Ok(
    Journal(
      id: id,
      save: fn(messages) {
        let temporary = path <> ".tmp"
        use Nil <- result.try(
          simplifile.write(
            temporary,
            turn_line(id) <> encode_lines(messages, []),
          )
          |> result.map_error(file_failure("write", _)),
        )
        simplifile.rename(temporary, path)
        |> result.map_error(file_failure("write", _))
      },
      discard: fn() {
        let _ = simplifile.delete(path)
        let _ = simplifile.delete(path <> ".tmp")
        Nil
      },
    ),
  )
}

/// The last byte of the file at `path`: empty for an empty file, `Error(Nil)`
/// when there is no file or it cannot be read.
@external(erlang, "glanty_agent_ffi", "last_byte")
@external(javascript, "./ffi.mjs", "lastByte")
fn last_byte(path: String) -> Result(BitArray, Nil)
