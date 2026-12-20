//// The public data types of glanty.
////
//// This module holds only pure data types — no type here has a field that is a
//// function. No HTTP, no FFI, no execution functions, no agent loop. Anything
//// that is a function, such as a model invocation or a tool implementation,
//// belongs in `glanty/runtime`.

import gleam/option.{type Option}

/// A tool call requested by the model.
///
/// `id` is the id the model assigned; the matching `ToolResultMessage` always
/// carries the same value. `arguments` is kept as the raw JSON string, leaving
/// the parsing to each tool implementation. A call with `complete: False` had
/// its arguments cut off and must not be executed.
pub type ToolCall {
  ToolCall(id: String, name: String, arguments: String, complete: Bool)
}

/// One entry of the conversation history.
///
/// History invariant: every `ToolCall` in an `AssistantMessage` is followed by a
/// `ToolResultMessage` with the same `id`.
pub type Message {
  SystemMessage(content: String)
  UserMessage(content: String)
  AssistantMessage(content: String, tool_calls: List(ToolCall))
  ToolResultMessage(
    tool_call_id: String,
    name: String,
    content: String,
    failed: Bool,
  )
}

/// A tool as declared to the model. Holds no implementation.
///
/// `parameters` carries a JSON Schema as a string. Since core does not
/// interpret JSON, building and validating that schema is the caller's job.
pub type ToolDefinition {
  ToolDefinition(name: String, description: String, parameters: String)
}

/// An agent as declared to the model, for delegation. Holds no implementation.
///
/// Delegation is a tool call as far as the protocol is concerned, so this type
/// carries the same three fields as `ToolDefinition` and the result comes back
/// as an ordinary `ToolResultMessage`. It is a separate type because the
/// runtime has to route the call differently: a tool is invoked, an agent is a
/// loop of its own.
pub type AgentDefinition {
  AgentDefinition(name: String, description: String, parameters: String)
}

/// Why the model stopped producing output.
pub type StopReason {
  /// A completion. No tool call was requested.
  EndTurn
  /// Tool calls were requested.
  ToolUse
  /// The output hit the token ceiling and was cut off, so any tool call in it
  /// cannot be trusted.
  OutputTruncated
}

/// One response from the model.
pub type ModelOutput {
  ModelOutput(
    content: String,
    tool_calls: List(ToolCall),
    stop_reason: StopReason,
  )
}

/// A failure reported by a tool implementation. Both kinds go back to the model
/// as a `ToolResultMessage`.
pub type ToolFailure {
  /// The arguments could not be interpreted, or did not meet the requirements.
  InvalidArguments(reason: String)
  /// The arguments were fine but the execution failed.
  ToolFailed(reason: String)
}

/// Why the loop stopped.
pub type Stop {
  /// The model returned a completion.
  Completed(content: String)
  /// The output was cut off. `dropped` holds the tool calls that were not run.
  Truncated(dropped: List(ToolCall))
  /// The model invocation itself failed.
  ModelFailed(reason: String)
  /// The turn limit was reached.
  TurnLimit(turns: Int)
}

/// The result of one run. `history` is the whole history, including the input.
/// `turns` is the number of model invocations that actually happened.
pub type Run {
  Run(history: List(Message), stop: Stop, turns: Int)
}

/// Complete persisted conversation, independent of the context sent to a model.
pub type Session {
  Session(messages: List(Message), compactions: List(CompactionEntry))
}

/// A summary of messages before `first_kept_index` in `Session.messages`.
pub type CompactionEntry {
  CompactionEntry(summary: String, first_kept_index: Int, tokens_before: Int)
}

/// Budgets for constructing a model context.
pub type CompactionConfig {
  CompactionConfig(
    context_window: Int,
    reserve_tokens: Int,
    keep_recent_tokens: Int,
  )
}

/// The pure layer's request for a runtime to summarize older messages.
pub type CompactionRequest {
  CompactionRequest(
    previous_summary: Option(String),
    messages_to_summarize: List(Message),
    messages_to_keep: List(Message),
    first_kept_index: Int,
    tokens_before: Int,
  )
}

/// Which lifetime a piece of memory belongs to.
///
/// Memory is scoped so that knowledge lives as long as the thing it describes:
/// a conversation's working notes die with the conversation, a workspace's
/// decisions live as long as the directory, and a user's preferences outlive
/// every conversation. The three scopes are layered, not exclusive: a turn can
/// read and write all of them, and the projection shows each under its own
/// heading.
pub type MemoryScope {
  /// One conversation. Cleared with `/new`, like the conversation itself.
  Conversation(String)
  /// One workspace (a directory). Shared by every conversation working in it.
  Workspace(String)
  /// One user (a platform sender id). Outlives conversations and workspaces.
  User(String)
}

/// One named piece of memory: a `path` (a slash-separated key such as
/// `project/architecture.md`) and its `content`. `revision` is a monotonically
/// increasing number bumped on every write, so a reader can tell whether what
/// it holds is still current.
pub type MemoryEntry {
  MemoryEntry(scope: MemoryScope, path: String, content: String, revision: Int)
}

/// The editable memory of an agent: a set of named entries across scopes.
///
/// This is the "living" memory (CLM): the model reads, writes and deletes
/// entries through tools, and the result is projected into the context each
/// turn. It is a projection of the event log, never the event log itself, so
/// it can be rebuilt from the stored operations and never holds the raw
/// conversation.
pub type Memory {
  Memory(entries: List(MemoryEntry))
}

/// An empty memory.
pub fn empty_memory() -> Memory {
  Memory([])
}
