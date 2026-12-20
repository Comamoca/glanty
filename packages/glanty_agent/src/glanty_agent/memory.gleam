//// Editable memory: the pure layer.
////
//// Memory is the "living" context (CLM): a set of named entries the model
//// reads, writes and deletes through tools, projected into the context each
//// turn. This module holds only the pure state transitions and projections;
//// storage and the model-facing tools live elsewhere (`memory_store`,
//// `memory_tools`), exactly as `compaction` keeps planning pure and leaves the
//// model calls and storage to the driver.
////
//// The event log stays the source of truth. Memory is a projection of it: an
//// entry can be rewritten or removed without touching the conversation, and the
//// whole memory can be rebuilt by folding the stored operations.

import glanty/core
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// One operation the model (or a caller) asks of the memory.
pub type MemoryOp {
  /// Read one entry by path. `None` scope means "any scope": the first match
  /// in scope order (conversation, workspace, user) wins.
  Read(path: String, scope: Option(core.MemoryScope))
  /// Write (create or replace) one entry.
  Write(scope: core.MemoryScope, path: String, content: String)
  /// Remove one entry.
  Delete(scope: core.MemoryScope, path: String)
  /// List the paths under a prefix, across every scope.
  List(prefix: String)
}

/// The result of one operation, as text for the model.
pub type MemoryResult {
  MemoryResult(text: String)
}

/// Apply one operation to the memory, returning the new memory and the text to
/// hand back to the model. The operation is deterministic: the same memory and
/// operation always give the same result.
pub fn apply(
  memory: core.Memory,
  op: MemoryOp,
) -> #(core.Memory, MemoryResult) {
  case op {
    Read(path, scope) -> read(memory, path, scope)
    Write(scope, path, content) -> write(memory, scope, path, content)
    Delete(scope, path) -> delete(memory, scope, path)
    List(prefix) -> list_entries(memory, prefix)
  }
}

/// The next revision number for a write: one past the highest in the memory.
fn next_revision(memory: core.Memory) -> Int {
  list.fold(memory.entries, 0, fn(highest, entry) {
    int.max(highest, entry.revision)
  })
  + 1
}

fn read(
  memory: core.Memory,
  path: String,
  scope: Option(core.MemoryScope),
) -> #(core.Memory, MemoryResult) {
  let matches =
    memory.entries
    |> list.filter(fn(entry) { entry.path == path })
    |> list.filter(fn(entry) {
      case scope {
        Some(wanted) -> same_scope(entry.scope, wanted)
        None -> True
      }
    })
  case matches {
    [] -> #(memory, MemoryResult("no memory entry at \"" <> path <> "\""))
    [entry, ..] -> #(
      memory,
      MemoryResult(
        "[" <> scope_name(entry.scope) <> "] " <> path <> "\n" <> entry.content,
      ),
    )
  }
}

fn write(
  memory: core.Memory,
  scope: core.MemoryScope,
  path: String,
  content: String,
) -> #(core.Memory, MemoryResult) {
  let revision = next_revision(memory)
  let entry = core.MemoryEntry(scope:, path:, content:, revision:)
  let entries =
    memory.entries
    |> list.filter(fn(existing) {
      !{ existing.path == path && same_scope(existing.scope, scope) }
    })
    |> list.append([entry])
  #(
    core.Memory(entries:),
    MemoryResult("wrote [" <> scope_name(scope) <> "] " <> path),
  )
}

fn delete(
  memory: core.Memory,
  scope: core.MemoryScope,
  path: String,
) -> #(core.Memory, MemoryResult) {
  let before = list.length(memory.entries)
  let entries =
    list.filter(memory.entries, fn(existing) {
      !{ existing.path == path && same_scope(existing.scope, scope) }
    })
  case list.length(entries) == before {
    True -> #(
      memory,
      MemoryResult("no memory entry at \"" <> path <> "\" to delete"),
    )
    False -> #(
      core.Memory(entries:),
      MemoryResult("deleted [" <> scope_name(scope) <> "] " <> path),
    )
  }
}

fn list_entries(
  memory: core.Memory,
  prefix: String,
) -> #(core.Memory, MemoryResult) {
  let matches =
    memory.entries
    |> list.filter(fn(entry) { string.starts_with(entry.path, prefix) })
    |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
  case matches {
    [] -> #(
      memory,
      MemoryResult("no memory entries under \"" <> prefix <> "\""),
    )
    entries -> {
      let lines =
        list.map(entries, fn(entry) {
          "[" <> scope_name(entry.scope) <> "] " <> entry.path
        })
      #(memory, MemoryResult(string.join(lines, "\n")))
    }
  }
}

/// The memory as text for the model's context, grouped by scope and ordered so
/// the most specific scope (conversation) comes first. Entries are shown as
/// `path` followed by their content, so the model can read them without a tool
/// call and knows which scope each belongs to.
pub fn project(memory: core.Memory) -> String {
  let conversation =
    entries_in(memory, fn(scope) {
      case scope {
        core.Conversation(_) -> True
        _ -> False
      }
    })
  let workspace =
    entries_in(memory, fn(scope) {
      case scope {
        core.Workspace(_) -> True
        _ -> False
      }
    })
  let user =
    entries_in(memory, fn(scope) {
      case scope {
        core.User(_) -> True
        _ -> False
      }
    })
  let sections =
    [
      section("Conversation memory", conversation),
      section("Workspace memory", workspace),
      section("User memory", user),
    ]
    |> list.filter(fn(text) { text != "" })
  case sections {
    [] -> ""
    _ -> string.join(sections, "\n\n")
  }
}

fn section(title: String, entries: List(core.MemoryEntry)) -> String {
  case entries {
    [] -> ""
    _ -> {
      let body =
        entries
        |> list.map(fn(entry) { entry.path <> ":\n" <> entry.content })
        |> string.join("\n\n")
      title <> ":\n" <> body
    }
  }
}

fn entries_in(
  memory: core.Memory,
  matches: fn(core.MemoryScope) -> Bool,
) -> List(core.MemoryEntry) {
  memory.entries
  |> list.filter(fn(entry) { matches(entry.scope) })
  |> list.sort(fn(a, b) {
    case string.compare(a.path, b.path) {
      order -> order
    }
  })
}

/// Whether two scopes name the same place.
pub fn same_scope(a: core.MemoryScope, b: core.MemoryScope) -> Bool {
  case a, b {
    core.Conversation(x), core.Conversation(y) -> x == y
    core.Workspace(x), core.Workspace(y) -> x == y
    core.User(x), core.User(y) -> x == y
    _, _ -> False
  }
}

/// A short name for a scope, for messages to the model.
pub fn scope_name(scope: core.MemoryScope) -> String {
  case scope {
    core.Conversation(_) -> "conversation"
    core.Workspace(_) -> "workspace"
    core.User(_) -> "user"
  }
}

/// The scope a turn writes to by default when the model does not say: the
/// conversation it is running in.
pub fn default_scope(conversation_id: String) -> core.MemoryScope {
  core.Conversation(conversation_id)
}
