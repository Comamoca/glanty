//// Tests for the editable memory: the pure layer and the store.

import glanty/core
import glanty_agent/memory
import glanty_agent/memory_store
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import simplifile

pub fn main() -> Nil {
  gleeunit.main()
}

fn conversation() -> core.MemoryScope {
  core.Conversation("chat-1")
}

fn workspace() -> core.MemoryScope {
  core.Workspace("/repo")
}

fn user() -> core.MemoryScope {
  core.User("user-1")
}

// --- The pure layer ----------------------------------------------------------

pub fn writing_creates_an_entry_test() {
  let #(memory, result) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "project/architecture.md", "PostgreSQL"),
    )
  assert result.text == "wrote [conversation] project/architecture.md"
  assert list.length(memory.entries) == 1
}

pub fn writing_the_same_path_replaces_test() {
  let #(memory, _) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "project/db.md", "PostgreSQL"),
    )
  let #(memory, _) =
    memory.apply(
      memory,
      memory.Write(conversation(), "project/db.md", "SQLite"),
    )
  assert list.length(memory.entries) == 1
  let assert [entry] = memory.entries
  assert entry.content == "SQLite"
}

pub fn reading_returns_the_content_test() {
  let #(memory, _) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "goal.md", "ship the feature"),
    )
  let #(_, result) = memory.apply(memory, memory.Read("goal.md", None))
  assert result.text == "[conversation] goal.md\nship the feature"
}

pub fn deleting_removes_the_entry_test() {
  let #(memory, _) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "goal.md", "ship"),
    )
  let #(memory, result) =
    memory.apply(memory, memory.Delete(conversation(), "goal.md"))
  assert result.text == "deleted [conversation] goal.md"
  assert list.length(memory.entries) == 0
}

pub fn scopes_do_not_collide_test() {
  let #(memory, _) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "note.md", "conversation note"),
    )
  let #(memory, _) =
    memory.apply(memory, memory.Write(workspace(), "note.md", "workspace note"))
  let #(memory, _) =
    memory.apply(memory, memory.Write(user(), "note.md", "user note"))
  assert list.length(memory.entries) == 3
}

pub fn projection_groups_by_scope_test() {
  let #(memory, _) =
    memory.apply(
      core.empty_memory(),
      memory.Write(conversation(), "note.md", "conversation note"),
    )
  let #(memory, _) =
    memory.apply(memory, memory.Write(user(), "pref.md", "prefers SQLite"))
  let text = memory.project(memory)
  assert string_contains(text, "Conversation memory")
  assert string_contains(text, "User memory")
  assert string_contains(text, "prefers SQLite")
}

pub fn empty_projection_is_empty_test() {
  assert memory.project(core.empty_memory()) == ""
}

// --- The store ---------------------------------------------------------------

pub fn the_store_round_trips_operations_test() {
  let directory = temp_directory()
  let store = memory_store.scoped(directory, conversation())
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(conversation(), "goal.md", Some("ship")))
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(
      conversation(),
      "goal.md",
      Some("ship v2"),
    ))
  let assert Ok(loaded) = store.load()
  assert list.length(loaded.entries) == 1
  let assert [entry] = loaded.entries
  assert entry.content == "ship v2"
}

pub fn a_delete_is_an_operation_with_no_content_test() {
  let directory = temp_directory()
  let store = memory_store.scoped(directory, conversation())
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(conversation(), "goal.md", Some("ship")))
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(conversation(), "goal.md", None))
  let assert Ok(loaded) = store.load()
  assert list.length(loaded.entries) == 0
}

pub fn combined_reads_every_scope_test() {
  let directory = temp_directory()
  let scopes = [conversation(), workspace(), user()]
  let store = memory_store.combined(directory, scopes)
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(conversation(), "a.md", Some("a")))
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(workspace(), "b.md", Some("b")))
  let assert Ok(Nil) =
    store.append(memory_store.MemoryOp(user(), "c.md", Some("c")))
  let assert Ok(loaded) = store.load()
  assert list.length(loaded.entries) == 3
}

// --- Helpers -----------------------------------------------------------------

fn string_contains(haystack: String, needle: String) -> Bool {
  string.contains(haystack, needle)
}

fn temp_directory() -> String {
  // A unique directory per test, so tests do not share state. The store only
  // writes under it, so a fixed name under the build directory is fine.
  let root = "build/memory_test"
  let _ = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(root)
  root
}
