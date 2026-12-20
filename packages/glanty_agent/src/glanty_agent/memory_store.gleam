//// Editable memory storage: an append-only operation log.
////
//// Memory is stored as one JSON object per line, each an operation (write or
//// delete) applied to the memory. The current memory is the fold of those
//// operations, so it can always be rebuilt from the log, and a write that is
//// cut short loses at most the line being written. This mirrors the
//// conversation store (`glanty_agent/history`): the log is the source of truth,
//// and the in-memory `core.Memory` is a projection of it.
////
//// The store is keyed by scope, so conversation, workspace and user memory each
//// live in their own file and never collide.

import filepath
import glanty/core
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import simplifile

/// A memory store: load the whole memory, and append one operation.
pub type MemoryStore {
  MemoryStore(
    load: fn() -> Result(core.Memory, String),
    /// Append one operation to the log. The caller has already applied it to
    /// its in-memory copy; this only makes it durable.
    append: fn(MemoryOp) -> Result(Nil, String),
  )
}

/// One operation as it is written to the log.
pub type MemoryOp {
  MemoryOp(scope: core.MemoryScope, path: String, content: Option(String))
}

/// A store that keeps nothing: every load returns empty and every append
/// succeeds. For a run that does not want memory persisted.
pub fn ephemeral() -> MemoryStore {
  MemoryStore(load: fn() { Ok(core.empty_memory()) }, append: fn(_op) {
    Ok(Nil)
  })
}

/// A store for one scope, in a file under `storage_path`.
pub fn scoped(storage_path: String, scope: core.MemoryScope) -> MemoryStore {
  let directory = filepath.join(storage_path, "data/memory")
  let path = filepath.join(directory, file_name(scope))
  MemoryStore(load: fn() { load_lines(directory, path) }, append: fn(op) {
    append_line(directory, path, op)
  })
}

/// A store that reads and writes every scope, for a turn that may touch all
/// three. Each scope keeps its own file; the combined memory is the fold of
/// all of them.
pub fn combined(
  storage_path: String,
  scopes: List(core.MemoryScope),
) -> MemoryStore {
  let stores = list.map(scopes, fn(scope) { scoped(storage_path, scope) })
  MemoryStore(
    load: fn() {
      list.try_fold(stores, core.empty_memory(), fn(memory, store) {
        use loaded <- result.try(store.load())
        Ok(merge(memory, loaded))
      })
    },
    append: fn(op) {
      // The operation names its scope, so it goes to that scope's file.
      let target = scoped(storage_path, op.scope)
      target.append(op)
    },
  )
}

/// Merge two memories: entries from `b` win over `a` on the same scope and
/// path, since `b` is later.
fn merge(a: core.Memory, b: core.Memory) -> core.Memory {
  list.fold(b.entries, a, fn(memory, entry) {
    let entries =
      memory.entries
      |> list.filter(fn(existing) {
        !{
          existing.path == entry.path && same_scope(existing.scope, entry.scope)
        }
      })
      |> list.append([entry])
    core.Memory(entries:)
  })
}

fn same_scope(a: core.MemoryScope, b: core.MemoryScope) -> Bool {
  case a, b {
    core.Conversation(x), core.Conversation(y) -> x == y
    core.Workspace(x), core.Workspace(y) -> x == y
    core.User(x), core.User(y) -> x == y
    _, _ -> False
  }
}

/// A scope reduced to a safe file name.
fn file_name(scope: core.MemoryScope) -> String {
  let raw = case scope {
    core.Conversation(id) -> "conversation-" <> id
    core.Workspace(path) -> "workspace-" <> path
    core.User(id) -> "user-" <> id
  }
  raw
  |> string.to_graphemes
  |> list.map(fn(character) {
    case is_plain(character) {
      True -> character
      False -> "_"
    }
  })
  |> string.concat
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

fn load_lines(_directory: String, path: String) -> Result(core.Memory, String) {
  case simplifile.read(path) {
    Ok(text) -> parse_lines(text)
    Error(simplifile.Enoent) -> Ok(core.empty_memory())
    Error(reason) ->
      Error("could not read memory: " <> simplifile.describe_error(reason))
  }
}

/// Every complete line of `text`, folded into a memory. A last line without a
/// newline is a write that was cut short and is left out.
fn parse_lines(text: String) -> Result(core.Memory, String) {
  let complete = case list.reverse(string.split(text, "\n")) {
    [_unfinished, ..before] -> list.reverse(before)
    [] -> []
  }
  list.try_fold(complete, core.empty_memory(), fn(memory, line) {
    case string.trim(line) {
      "" -> Ok(memory)
      trimmed ->
        result.try(
          json.parse(trimmed, op_decoder())
            |> result.replace_error("the memory log is damaged"),
          fn(op) { Ok(apply_op(memory, op)) },
        )
    }
  })
}

/// Apply one logged operation to the memory. A write with `None` content is a
/// delete.
fn apply_op(memory: core.Memory, op: MemoryOp) -> core.Memory {
  case op.content {
    Some(content) -> {
      let revision = next_revision(memory)
      let entry =
        core.MemoryEntry(scope: op.scope, path: op.path, content:, revision:)
      let entries =
        memory.entries
        |> list.filter(fn(existing) {
          !{ existing.path == op.path && same_scope(existing.scope, op.scope) }
        })
        |> list.append([entry])
      core.Memory(entries:)
    }
    None -> {
      let entries =
        list.filter(memory.entries, fn(existing) {
          !{ existing.path == op.path && same_scope(existing.scope, op.scope) }
        })
      core.Memory(entries:)
    }
  }
}

fn next_revision(memory: core.Memory) -> Int {
  list.fold(memory.entries, 0, fn(highest, entry) {
    case entry.revision > highest {
      True -> entry.revision
      False -> highest
    }
  })
  + 1
}

fn append_line(
  directory: String,
  path: String,
  op: MemoryOp,
) -> Result(Nil, String) {
  use Nil <- result.try(
    simplifile.create_directory_all(directory)
    |> result.map_error(fn(reason) {
      "could not write memory: " <> simplifile.describe_error(reason)
    }),
  )
  simplifile.append(path, encode_op(op) <> "\n")
  |> result.map_error(fn(reason) {
    "could not write memory: " <> simplifile.describe_error(reason)
  })
}

fn encode_op(op: MemoryOp) -> String {
  let scope = case op.scope {
    core.Conversation(id) -> #("conversation", id)
    core.Workspace(path) -> #("workspace", path)
    core.User(id) -> #("user", id)
  }
  let #(kind, name) = scope
  let content = json.nullable(op.content, json.string)
  json.to_string(
    json.object([
      #("scope", json.string(kind)),
      #("scope_id", json.string(name)),
      #("path", json.string(op.path)),
      #("content", content),
    ]),
  )
}

fn op_decoder() -> decode.Decoder(MemoryOp) {
  use scope <- decode.field("scope", decode.string)
  use scope_id <- decode.field("scope_id", decode.string)
  use path <- decode.field("path", decode.string)
  use content <- decode.field("content", decode.optional(decode.string))
  let memory_scope = case scope {
    "conversation" -> core.Conversation(scope_id)
    "workspace" -> core.Workspace(scope_id)
    "user" -> core.User(scope_id)
    _ -> core.Conversation(scope_id)
  }
  decode.success(MemoryOp(scope: memory_scope, path:, content:))
}
