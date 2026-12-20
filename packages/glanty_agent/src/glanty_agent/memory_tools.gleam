//// The `memory.*` tools the model uses to read and edit its own memory.
////
//// These are the "self-managed context" seam: the model decides what to keep,
//// what to drop and what to look up, rather than the runtime deciding for it.
////
//// Reads are answered from the snapshot the turn started with. Writes and
//// deletes are applied to that snapshot and appended to the store at once, so
//// the edit is durable and the memory can be rebuilt from the log. A later
//// turn reads the store again and sees the edit, exactly as a later turn reads
//// the conversation again and sees what an earlier one appended.

import glanty/core
import glanty/runtime
import glanty_agent/memory
import glanty_agent/memory_store
import glanty_value
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The memory tools for one turn, over the memory as it was when the turn
/// started. `scopes` are the scopes the turn may read and write; `default` is
/// the scope a write goes to when the model does not name one. `store` makes
/// writes and deletes durable. `resolve` turns a scope name the model wrote
/// ("conversation", "workspace", "user") into the concrete scope of this turn.
pub fn tools(
  memory: core.Memory,
  scopes: List(core.MemoryScope),
  default: core.MemoryScope,
  store: memory_store.MemoryStore,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> List(runtime.Tool) {
  [
    read_tool(memory, resolve),
    write_tool(memory, scopes, default, store, resolve),
    delete_tool(memory, scopes, store, resolve),
    list_tool(memory),
  ]
}

fn read_tool(
  memory: core.Memory,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "memory_read",
      description: "Read one entry of your memory by path. Returns the entry's scope and content. Use it to recall a fact, decision or preference you stored earlier.",
      parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"scope\":{\"type\":\"string\",\"enum\":[\"conversation\",\"workspace\",\"user\"]}},\"required\":[\"path\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(
        glanty_value.parse(arguments)
        |> result.map_error(core.InvalidArguments),
      )
      use path <- result.try(path_of(arguments))
      let scope = scope_of(arguments, resolve)
      let #(_memory, result) = memory.apply(memory, memory.Read(path, scope))
      Ok(result.text)
    },
  )
}

fn write_tool(
  memory: core.Memory,
  scopes: List(core.MemoryScope),
  default: core.MemoryScope,
  store: memory_store.MemoryStore,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "memory_write",
      description: "Write (create or replace) one entry of your memory. `path` is a slash-separated key such as `project/architecture.md`; `content` is the text to store. `scope` is conversation, workspace or user (default: conversation). Use it to record a decision, a preference, or a fact worth keeping across turns.",
      parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"},\"scope\":{\"type\":\"string\",\"enum\":[\"conversation\",\"workspace\",\"user\"]}},\"required\":[\"path\",\"content\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(
        glanty_value.parse(arguments)
        |> result.map_error(core.InvalidArguments),
      )
      use path <- result.try(path_of(arguments))
      use content <- result.try(content_of(arguments))
      let scope = case scope_of(arguments, resolve) {
        Some(named) -> named
        None -> default
      }
      use Nil <- result.try(check_scope(scope, scopes))
      use Nil <- result.try(
        store.append(memory_store.MemoryOp(
          scope:,
          path:,
          content: Some(content),
        ))
        |> result.map_error(core.ToolFailed),
      )
      let #(_memory, result) =
        memory.apply(memory, memory.Write(scope, path, content))
      Ok(result.text)
    },
  )
}

fn delete_tool(
  memory: core.Memory,
  scopes: List(core.MemoryScope),
  store: memory_store.MemoryStore,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "memory_delete",
      description: "Delete one entry of your memory by path and scope. Use it to remove a fact that is no longer true or no longer needed.",
      parameters: "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"scope\":{\"type\":\"string\",\"enum\":[\"conversation\",\"workspace\",\"user\"]}},\"required\":[\"path\",\"scope\"]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(
        glanty_value.parse(arguments)
        |> result.map_error(core.InvalidArguments),
      )
      use path <- result.try(path_of(arguments))
      use scope <- result.try(required_scope_of(arguments, resolve))
      use Nil <- result.try(check_scope(scope, scopes))
      use Nil <- result.try(
        store.append(memory_store.MemoryOp(scope:, path:, content: None))
        |> result.map_error(core.ToolFailed),
      )
      let #(_memory, result) = memory.apply(memory, memory.Delete(scope, path))
      Ok(result.text)
    },
  )
}

fn list_tool(memory: core.Memory) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "memory_list",
      description: "List the paths of your memory entries under a prefix, across every scope. Use it to see what you have stored before reading or editing.",
      parameters: "{\"type\":\"object\",\"properties\":{\"prefix\":{\"type\":\"string\"}},\"required\":[]}",
    ),
    run: fn(arguments) {
      use arguments <- result.try(
        glanty_value.parse(arguments)
        |> result.map_error(core.InvalidArguments),
      )
      let prefix = prefix_of(arguments)
      let #(_memory, result) = memory.apply(memory, memory.List(prefix))
      Ok(result.text)
    },
  )
}

/// Whether a scope is one the turn may write to.
fn check_scope(
  scope: core.MemoryScope,
  scopes: List(core.MemoryScope),
) -> Result(Nil, core.ToolFailure) {
  use <- bool.guard(
    when: !list.any(scopes, fn(allowed) { memory.same_scope(scope, allowed) }),
    return: Error(core.InvalidArguments(
      "scope " <> memory.scope_name(scope) <> " is not available this turn",
    )),
  )
  Ok(Nil)
}

fn path_of(arguments: glanty_value.Value) -> Result(String, core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "path") {
        Ok(glanty_value.Text(path)) ->
          case string.trim(path) {
            "" -> Error(core.InvalidArguments("path must not be empty"))
            _ -> Ok(path)
          }
        Ok(_) -> Error(core.InvalidArguments("path must be a string"))
        Error(_) -> Error(core.InvalidArguments("missing field path"))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

fn content_of(
  arguments: glanty_value.Value,
) -> Result(String, core.ToolFailure) {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "content") {
        Ok(glanty_value.Text(content)) -> Ok(content)
        Ok(_) -> Error(core.InvalidArguments("content must be a string"))
        Error(_) -> Error(core.InvalidArguments("missing field content"))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}

fn scope_of(
  arguments: glanty_value.Value,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> Option(core.MemoryScope) {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "scope") {
        Ok(glanty_value.Text(name)) -> resolve(name)
        _ -> None
      }
    _ -> None
  }
}

fn required_scope_of(
  arguments: glanty_value.Value,
  resolve: fn(String) -> Option(core.MemoryScope),
) -> Result(core.MemoryScope, core.ToolFailure) {
  case scope_of(arguments, resolve) {
    Some(scope) -> Ok(scope)
    None -> Error(core.InvalidArguments("missing or unknown field scope"))
  }
}

fn prefix_of(arguments: glanty_value.Value) -> String {
  case arguments {
    glanty_value.Object(entries) ->
      case list.key_find(entries, "prefix") {
        Ok(glanty_value.Text(prefix)) -> prefix
        _ -> ""
      }
    _ -> ""
  }
}
