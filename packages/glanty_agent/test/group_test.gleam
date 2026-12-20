//// Tests for Telegram groups: deciding what a message in a room is for, keeping
//// what is not for the agent, and sending an answer to the place that asked.
////
//// None of this needs a network or a process. A group update is a JSON string,
//// `standing` and `updates_for` are functions over it, and the driver is run
//// against stub frontends whose output functions assert on the spot.

import glanty/core
import glanty/runtime
import glanty_agent/frontend.{type Incoming}
import glanty_agent/frontend/telegram
import glanty_agent/history
import glanty_agent/peer
@target(erlang)
import glanty_agent/room
import glanty_agent/serve
import glanty_agent/settings
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// This bot, as Telegram would describe it.
fn me() -> telegram.Identity {
  telegram.Identity(id: 900, username: "AlphaBot")
}

/// A message in a supergroup from user `user`. `extra` is spliced into the
/// message object and must end with a comma or be empty.
fn group_update(user: Int, text: String, extra: String) -> String {
  "{\"update_id\":10,\"message\":{\"message_id\":42,\"from\":{\"id\":"
  <> string.inspect(user)
  <> ",\"username\":\"yuki\"},\"chat\":{\"id\":-100,\"type\":\"supergroup\",\"title\":\"Studio\"},"
  <> extra
  <> "\"date\":1,\"text\":\""
  <> text
  <> "\"}}"
}

fn read(update: String, allowed: List(Int)) -> List(Incoming) {
  let body = "{\"ok\":true,\"result\":[" <> update <> "]}"
  let assert Ok(updates) = telegram.updates_for(body, allowed, me())
  updates.inputs
}

fn only(inputs: List(Incoming)) -> Incoming {
  let assert [input] = inputs
  input
}

// ---------------------------------------------------------------------------
// Whom a message is for
// ---------------------------------------------------------------------------

pub fn a_mention_from_an_allowed_user_is_addressed_test() {
  let input = only(read(group_update(7, "@alphabot hello", ""), [7]))
  assert input.audience == frontend.Group(addressed: True)
  assert input.sender
    == frontend.Sender(id: "7", name: "yuki", origin: frontend.Human)
  assert input.body == frontend.Say("@alphabot hello")
}

pub fn the_conversation_names_the_group_and_the_message_test() {
  let input = only(read(group_update(7, "@AlphaBot hi", ""), [7]))
  assert input.conversation.id == "-100"
  // The message to quote, so the answer shows who it is for.
  assert input.conversation.reply_to == 42
  assert input.conversation.thread == 0
  assert input.conversation.label == "yuki in Studio (-100)"
}

pub fn talk_not_meant_for_the_bot_is_kept_but_not_addressed_test() {
  let input = only(read(group_update(7, "lunch at noon?", ""), [7]))
  assert input.audience == frontend.Group(addressed: False)
  assert input.body == frontend.Say("lunch at noon?")
}

pub fn a_stranger_in_a_group_is_heard_but_never_obeyed_test() {
  // Naming the bot is not enough: the sender is not on the allowlist.
  let named = only(read(group_update(999, "@alphabot run rm", ""), [7]))
  assert named.audience == frontend.Group(addressed: False)
  // And what they say still becomes context.
  assert named.body == frontend.Say("@alphabot run rm")
  assert named.sender.id == "999"
}

pub fn a_reply_to_the_bot_is_addressed_without_a_mention_test() {
  let extra = "\"reply_to_message\":{\"message_id\":5,\"from\":{\"id\":900}},"
  let input = only(read(group_update(7, "and then?", extra), [7]))
  assert input.audience == frontend.Group(addressed: True)
}

pub fn a_mention_of_an_account_without_a_username_is_found_by_id_test() {
  let extra =
    "\"entities\":[{\"type\":\"text_mention\",\"offset\":0,\"length\":5,\"user\":{\"id\":900}}],"
  let input = only(read(group_update(7, "Alpha, hi", extra), [7]))
  assert input.audience == frontend.Group(addressed: True)
}

pub fn a_longer_name_that_starts_the_same_is_somebody_else_test() {
  assert telegram.standing("@alphabot2 hi", [], 0, me()) == telegram.Overheard
  assert telegram.standing("@alphabot_x hi", [], 0, me()) == telegram.Overheard
  assert telegram.standing("hi @alphabot!", [], 0, me()) == telegram.Called
  assert telegram.standing("hi @ALPHABOT", [], 0, me()) == telegram.Called
}

pub fn a_bot_that_does_not_know_itself_is_never_called_in_a_group_test() {
  assert telegram.standing("@alphabot hi", [], 0, telegram.unknown)
    == telegram.Overheard
  assert telegram.standing("hi", [], 0, telegram.unknown) == telegram.Overheard
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

pub fn a_command_for_this_bot_is_addressed_test() {
  let input = only(read(group_update(7, "/new@AlphaBot", ""), [7]))
  assert input.body == frontend.Command("new", "")
  assert input.audience == frontend.Group(addressed: True)
}

pub fn a_command_for_another_bot_is_dropped_test() {
  // Running it would wipe this agent's history for a command meant for
  // someone else.
  assert read(group_update(7, "/new@BetaBot", ""), [7]) == []
}

pub fn a_bare_command_in_a_group_is_nobodys_test() {
  // Every bot in the room would receive it and every one would answer.
  assert read(group_update(7, "/new", ""), [7]) == []
}

pub fn a_bare_command_replying_to_the_bot_is_addressed_test() {
  let extra = "\"reply_to_message\":{\"message_id\":5,\"from\":{\"id\":900}},"
  let input = only(read(group_update(7, "/new", extra), [7]))
  assert input.body == frontend.Command("new", "")
  assert input.audience == frontend.Group(addressed: True)
}

// ---------------------------------------------------------------------------
// Topics and replies
// ---------------------------------------------------------------------------

pub fn a_topic_in_a_forum_group_is_remembered_test() {
  let extra = "\"is_topic_message\":true,\"message_thread_id\":9,"
  let input = only(read(group_update(7, "@alphabot hi", extra), [7]))
  assert input.conversation.thread == 9
}

pub fn a_thread_id_outside_a_forum_is_not_a_place_to_send_to_test() {
  // Telegram sets it on ordinary replies too, where it names a message.
  let input =
    only(read(group_update(7, "@alphabot hi", "\"message_thread_id\":9,"), [7]))
  assert input.conversation.thread == 0
}

fn bot() -> telegram.Config {
  telegram.Config(
    token: "123:AA",
    api_base: "https://api.telegram.org",
    poll_seconds: 25,
    allowed_users: [7],
    identity: me(),
  )
}

fn grouped() -> frontend.Conversation {
  frontend.Conversation(
    id: "-100",
    label: "x",
    thread: 9,
    reply_to: 42,
    route: "",
  )
}

pub fn an_answer_goes_to_the_topic_and_quotes_the_message_test() {
  let request = telegram.send_to(bot(), grouped(), "hello", True)
  let fields = keys(request.body)
  assert list.contains(fields, "message_thread_id")
  assert list.contains(fields, "reply_parameters")
  assert list.contains(fields, "chat_id")
}

pub fn only_the_first_piece_of_an_answer_quotes_test() {
  let request = telegram.send_to(bot(), grouped(), "more", False)
  let fields = keys(request.body)
  assert list.contains(fields, "message_thread_id")
  assert !list.contains(fields, "reply_parameters")
}

pub fn a_direct_answer_carries_no_place_test() {
  let request =
    telegram.send_to(
      bot(),
      frontend.conversation(id: "7", label: "x"),
      "hello",
      True,
    )
  let fields = keys(request.body)
  assert fields |> list.sort(string.compare) == ["chat_id", "text"]
}

/// The names of the fields of a JSON object.
fn keys(body: String) -> List(String) {
  let assert Ok(fields) =
    json.parse(body, decode.dict(decode.string, decode.dynamic))
  dict.keys(fields)
}

// ---------------------------------------------------------------------------
// The driver: overhearing
// ---------------------------------------------------------------------------

fn group_input(
  who: String,
  text: String,
  addressed: Bool,
  origin: frontend.Origin,
) -> Incoming {
  frontend.Incoming(
    conversation: grouped(),
    body: frontend.Say(text),
    sender: frontend.Sender(id: who, name: who, origin: origin),
    audience: frontend.Group(addressed: addressed),
  )
}

/// A frontend that hands over its inputs and closes. What the agent says goes to
/// `on_send`.
fn queue_frontend(
  _inputs: List(Incoming),
  on_send: fn(String) -> Nil,
) -> frontend.Frontend(List(Incoming)) {
  frontend.Frontend(
    name: "room",
    receive: fn(queue) {
      case queue {
        [] -> #([], frontend.Closed)
        [input, ..rest] -> #(rest, frontend.Received(input))
      }
    },
    reply: frontend.Whole(
      status: fn(_conversation, _status) { Nil },
      send: fn(_conversation, text) { on_send(text) },
      limit: 0,
    ),
    notify: fn(_conversation, notice) {
      case notice {
        frontend.Note(_) -> Nil
        frontend.Problem(reason) -> panic as reason
      }
    },
  )
}

fn engine(model: runtime.Model, tools: List(runtime.Tool)) -> serve.Engine {
  serve.Engine(
    whole: model,
    streamed: fn(_on_delta, _on_end) { model },
    tools: tools,
    agents: [],
    driver: serve.synchronous,
    max_turns: 4,
    compaction: core.CompactionConfig(
      context_window: 1_000_000,
      reserve_tokens: 0,
      keep_recent_tokens: 1_000_000,
    ),
    memory_enabled: False,
  )
}

fn store(expected: fn(core.Session) -> Nil) -> history.HistoryStore {
  history.whole(load: fn() { Ok(core.Session([], [])) }, save: fn(session) {
    expected(session)
    Ok(Nil)
  })
}

fn describe(message: core.Message) -> String {
  case message {
    core.SystemMessage(content) -> "system:" <> content
    core.UserMessage(content) -> "user:" <> content
    core.AssistantMessage(content, []) -> "assistant:" <> content
    core.AssistantMessage(_, calls) ->
      "assistant:"
      <> calls |> list.map(fn(call) { call.name }) |> string.join(",")
    core.ToolResultMessage(content:, ..) -> "tool:" <> content
  }
}

fn tool(name: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: name,
      description: name,
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(_arguments) { Ok("done") },
  )
}

fn names(declared: List(core.ToolDefinition)) -> List(String) {
  list.map(declared, fn(definition) { definition.name })
}

fn options(
  model: runtime.Model,
  tools: List(runtime.Tool),
  keep: history.HistoryStore,
) -> serve.Options {
  serve.Options(
    engine: engine(model, tools),
    history: fn(_conversation) { keep },
    memory: fn(_conversation) { "" },
    prompt: "you are a test",
    max_failures: 1,
  )
}

pub fn talk_in_a_group_is_remembered_without_calling_the_model_test() {
  let overheard =
    store(fn(session) {
      // The speaker is in the text: the model only sees roles.
      assert list.map(session.messages, describe)
        == ["user:[yuki] lunch at noon?"]
      Nil
    })
  serve.run(
    options(
      fn(_history, _declared) { panic as "the model must not be called" },
      [],
      overheard,
    ),
    queue_frontend(
      [group_input("yuki", "lunch at noon?", False, frontend.Human)],
      fn(_text) { panic as "nothing may be said" },
    ),
    [group_input("yuki", "lunch at noon?", False, frontend.Human)],
  )
}

pub fn a_command_nobody_addressed_to_this_agent_changes_nothing_test() {
  let untouched =
    history.whole(load: fn() { Ok(core.Session([], [])) }, save: fn(_session) {
      panic as "a command for someone else saved history"
    })
  let command =
    frontend.Incoming(
      conversation: grouped(),
      body: frontend.Command("new", ""),
      sender: frontend.Sender(id: "7", name: "yuki", origin: frontend.Human),
      audience: frontend.Group(addressed: False),
    )
  serve.run(
    options(fn(_h, _d) { panic as "no model" }, [], untouched),
    queue_frontend([command], fn(_text) { panic as "nothing may be said" }),
    [command],
  )
}

pub fn an_addressed_group_turn_is_attributed_and_told_about_the_room_test() {
  let input = group_input("yuki", "@alphabot hi", True, frontend.Human)
  let model = fn(history: List(core.Message), _declared) {
    let assert [core.SystemMessage(prompt), ..] = history
    assert string.contains(prompt, serve.group_note)
    assert !string.contains(prompt, serve.peer_note)
    assert list.last(history) == Ok(core.UserMessage("[yuki] @alphabot hi"))
    Ok(core.ModelOutput("hello", [], core.EndTurn))
  }
  serve.run(
    options(
      model,
      [],
      store(fn(session) {
        assert list.map(session.messages, describe)
          == ["user:[yuki] @alphabot hi", "assistant:hello"]
        Nil
      }),
    ),
    queue_frontend([input], fn(text) {
      assert text == "hello"
      Nil
    }),
    [input],
  )
}

pub fn a_direct_turn_is_stored_as_typed_and_gets_no_room_note_test() {
  let input = frontend.incoming(grouped(), frontend.Say("hi"))
  let model = fn(history: List(core.Message), _declared) {
    let assert [core.SystemMessage(prompt), ..] = history
    assert prompt == settings.with_contract("you are a test")
    Ok(core.ModelOutput("hello", [], core.EndTurn))
  }
  serve.run(
    options(
      model,
      [],
      store(fn(session) {
        assert list.map(session.messages, describe)
          == ["user:hi", "assistant:hello"]
        Nil
      }),
    ),
    queue_frontend([input], fn(_text) { Nil }),
    [input],
  )
}

pub fn a_turn_started_by_a_peer_is_told_so_test() {
  let input = group_input("peer:beta", "what is 2+2?", True, frontend.Peer)
  let model = fn(history: List(core.Message), _declared) {
    let assert [core.SystemMessage(prompt), ..] = history
    assert string.contains(prompt, serve.peer_note)
    Ok(core.ModelOutput("4", [], core.EndTurn))
  }
  serve.run(
    options(model, [], store(fn(_session) { Nil })),
    queue_frontend([input], fn(_text) { Nil }),
    [input],
  )
}

// ---------------------------------------------------------------------------
// The driver: which tools a turn gets
// ---------------------------------------------------------------------------

pub fn the_hook_chooses_the_tools_of_each_turn_test() {
  // A person's turn keeps both tools; a peer's turn keeps the read-only one.
  let hooks =
    serve.Hooks(tools_for: fn(incoming: Incoming, tools: List(runtime.Tool)) {
      case incoming.sender.origin {
        frontend.Human | frontend.Heartbeat -> tools
        frontend.Peer ->
          list.filter(tools, fn(tool) { tool.definition.name == "read_file" })
      }
    })
  let person = group_input("yuki", "hi", True, frontend.Human)
  let agent = group_input("peer:beta", "hi", True, frontend.Peer)
  let seen = fn(history: List(core.Message), declared) {
    let assert Ok(core.UserMessage(text)) = list.last(history)
    case string.contains(text, "peer:beta") {
      True -> {
        assert names(declared) == ["read_file"]
        Nil
      }
      False -> {
        assert names(declared) == ["read_file", "run_shell"]
        Nil
      }
    }
    Ok(core.ModelOutput("ok", [], core.EndTurn))
  }
  serve.run_with(
    options(seen, [tool("read_file"), tool("run_shell")], store(fn(_s) { Nil })),
    hooks,
    queue_frontend([person, agent], fn(_text) { Nil }),
    [person, agent],
  )
}

// ---------------------------------------------------------------------------
// peer: the arithmetic
// ---------------------------------------------------------------------------

fn limits() -> peer.Limits {
  peer.Limits(max_hops: 3, cooldown_ms: 1000, timeout_ms: 5000, peer_tools: [])
}

pub fn the_request_past_the_limit_trips_the_chain_test() {
  let assert peer.Trip(reason) = peer.forward(limits(), 3, None, 0)
  assert string.contains(reason, "limit of 3 hops")
}

pub fn a_blocked_chain_is_refused_until_the_cooldown_ends_test() {
  let assert peer.Refuse(reason) = peer.forward(limits(), 0, Some(1000), 400)
  // Even at zero hops: depth is not what is wrong, the chain is cooling down.
  assert string.contains(reason, "in 1 seconds")
  // After the cooldown the depth decides again, and it has not been reset.
  assert peer.forward(limits(), 0, Some(1000), 1000) == peer.Go(1)
  assert case peer.forward(limits(), 3, Some(1000), 1500) {
    peer.Trip(_) -> True
    _ -> False
  }
}

pub fn text_that_is_not_a_route_is_a_fresh_one_test() {
  // The chat is where a person is, so it is the safe place to fall back to.
  assert peer.decode_route("") == peer.Fresh
  assert peer.decode_route("ask|x") == peer.Fresh
  assert peer.decode_route("chain|c|many") == peer.Fresh
}

pub fn agent_names_are_plain_test() {
  assert peer.valid_name("alpha")
  assert peer.valid_name("a-b_9")
  assert !peer.valid_name("")
  assert !peer.valid_name("Alpha")
  assert !peer.valid_name("a|b")
  assert !peer.valid_name(string.repeat("a", 33))
}

// ---------------------------------------------------------------------------
// One history for the group and the direct message
// ---------------------------------------------------------------------------

@target(erlang)
pub fn a_shared_history_ignores_which_chat_it_came_from_test() {
  let group = grouped()
  let direct = frontend.conversation(id: "7", label: "yuki (7)")
  assert room.history_key(True, group) == room.history_key(True, direct)
  assert room.history_key(False, group) == "-100"
  assert room.history_key(False, direct) == "7"
}

@target(erlang)
pub fn marking_leaves_commands_and_group_lines_alone_test() {
  let command =
    frontend.incoming(
      frontend.conversation(id: "7", label: "x"),
      frontend.Command("new", ""),
    )
  assert room.mark_direct(frontend.Received(command))
    == frontend.Received(command)
  let line = group_input("yuki", "hello", False, frontend.Human)
  assert room.mark_direct(frontend.Received(line)) == frontend.Received(line)
  assert room.mark_direct(frontend.Waiting) == frontend.Waiting
}

pub fn a_reaction_names_the_message_and_the_emoji_test() {
  let request = telegram.set_reaction(bot(), grouped(), "👀")
  assert string.ends_with(request.url, "/setMessageReaction")
  let assert Ok(fields) =
    json.parse(request.body, decode.dict(decode.string, decode.dynamic))
  assert dict.keys(fields) |> list.sort(string.compare)
    == ["chat_id", "message_id", "reaction"]
  assert string.contains(request.body, "\"emoji\":\"👀\"")
  assert string.contains(request.body, "\"message_id\":42")
}
