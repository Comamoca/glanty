//// Tests for the input/output seam and the two frontends built on it.
////
//// The point of putting IO behind a type is that almost nothing here needs a
//// terminal, a bot token or a network: parsing a command, splitting a long
//// answer and reading a Telegram update are pure functions over data. The one
//// test that runs the driver end to end substitutes a scripted model and a
//// stub frontend whose output functions assert on the spot.

import glanty/core
@target(erlang)
import glanty/runtime
import glanty_agent/frontend
import glanty_agent/frontend/telegram
import glanty_agent/history
import glanty_agent/serve
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
@target(erlang)
import simplifile

// ---------------------------------------------------------------------------
// frontend: reading input
// ---------------------------------------------------------------------------

pub fn a_command_keeps_the_rest_of_the_line_test() {
  assert frontend.body_of("/say hello there")
    == frontend.Command("say", "hello there")
}

pub fn a_mentioned_command_loses_the_bot_name_test() {
  // In a group, Telegram delivers `/new@glanty_bot`.
  assert frontend.body_of("/New@glanty_bot") == frontend.Command("new", "")
}

// ---------------------------------------------------------------------------
// frontend: splitting output
// ---------------------------------------------------------------------------

pub fn short_text_is_one_chunk_test() {
  assert frontend.chunks("hello", 100) == ["hello"]
}

pub fn no_limit_means_one_chunk_test() {
  assert frontend.chunks("hello\nthere", 0) == ["hello\nthere"]
}

// ---------------------------------------------------------------------------
// frontend: which kind a reply is
// ---------------------------------------------------------------------------

pub fn a_streamed_reply_streams_and_has_no_limit_test() {
  let reply =
    frontend.Streamed(
      open: fn(_) { Nil },
      delta: fn(_, _) { Nil },
      close: fn(_) { Nil },
    )
  assert frontend.streams(reply)
  assert frontend.limit(reply) == 0
}

pub fn a_whole_reply_does_not_stream_and_carries_its_limit_test() {
  let reply =
    frontend.Whole(status: fn(_, _) { Nil }, send: fn(_, _) { Nil }, limit: 42)
  assert !frontend.streams(reply)
  assert frontend.limit(reply) == 42
}

// ---------------------------------------------------------------------------
// serve: what is left to send after a run
// ---------------------------------------------------------------------------

fn completed(content: String) -> core.Run {
  core.Run(history: [], stop: core.Completed(content), turns: 1)
}

pub fn a_streaming_frontend_is_not_sent_the_answer_again_test() {
  let reply =
    frontend.Streamed(
      open: fn(_) { Nil },
      delta: fn(_, _) { Nil },
      close: fn(_) { Nil },
    )
  assert serve.delivery(reply, completed("It is 3.")) == serve.AlreadyShown
}

pub fn a_whole_frontend_is_sent_the_answer_split_to_its_limit_test() {
  let reply =
    frontend.Whole(status: fn(_, _) { Nil }, send: fn(_, _) { Nil }, limit: 10)
  assert serve.delivery(reply, completed("aaaa\nbbbb\ncccc"))
    == serve.Messages(["aaaa\nbbbb", "cccc"])
}

pub fn a_turn_without_text_sends_nothing_test() {
  let reply =
    frontend.Whole(status: fn(_, _) { Nil }, send: fn(_, _) { Nil }, limit: 10)
  assert serve.delivery(reply, completed("")) == serve.Messages([])
  assert serve.delivery(
      reply,
      core.Run(history: [], stop: core.TurnLimit(4), turns: 4),
    )
    == serve.Messages([])
}

// ---------------------------------------------------------------------------
// serve: the driver, end to end, with no terminal and no network
// ---------------------------------------------------------------------------

@target(erlang)
fn stub_engine(
  model: runtime.Model,
  tools: List(runtime.Tool),
) -> serve.Engine {
  stub_engine_delegating(model, tools, [])
}

@target(erlang)
fn stub_engine_delegating(
  model: runtime.Model,
  tools: List(runtime.Tool),
  agents: List(runtime.Agent),
) -> serve.Engine {
  serve.Engine(
    whole: model,
    streamed: fn(on_delta, on_end) {
      fn(history, declared) {
        let answer = model(history, declared)
        case answer {
          Ok(output) ->
            case output.content {
              "" -> on_end(False)
              content -> {
                on_delta(content, True)
                on_end(True)
              }
            }
          Error(_) -> on_end(False)
        }
        answer
      }
    },
    tools: tools,
    agents: agents,
    driver: serve.synchronous,
    max_turns: 4,
    // A window this wide never triggers a summary, so the test is about
    // delivery rather than about compaction.
    compaction: core.CompactionConfig(
      context_window: 1_000_000,
      reserve_tokens: 0,
      keep_recent_tokens: 1_000_000,
    ),
    memory_enabled: False,
  )
}

@target(erlang)
/// A frontend that hands over one message and then closes, with output
/// functions that assert as they are called. It stands in for Telegram: it
/// cannot stream, so it must be sent the finished answer.
fn one_message_frontend(
  expect_answer: String,
) -> frontend.Frontend(List(String)) {
  frontend.Frontend(
    name: "stub",
    receive: fn(queue) {
      case queue {
        [] -> #([], frontend.Closed)
        [line, ..rest] -> #(
          rest,
          frontend.Received(frontend.incoming(
            conversation: frontend.conversation(id: "stub", label: "stub"),
            body: frontend.body_of(line),
          )),
        )
      }
    },
    reply: frontend.Whole(
      status: fn(_conversation, status) {
        // Only the documented statuses ever reach a frontend. `Working` names
        // the tool, or the agent when the work was delegated.
        assert list.contains(
          [
            frontend.Thinking,
            frontend.Working("sum"),
            frontend.Working("researcher"),
            frontend.Settled,
          ],
          status,
        )
        Nil
      },
      send: fn(_conversation, sent) {
        // Progress comes ahead of the answer; the tests below that collect
        // every message check its order.
        assert list.contains(
          [
            expect_answer,
            "working on: sum",
            "working on: researcher",
          ],
          sent,
        )
        Nil
      },
      limit: 100,
    ),
    notify: fn(_conversation, notice) {
      // A clean turn has nothing to report, so a problem here is the driver
      // hitting something this test did not arrange.
      case notice {
        frontend.Note(_) -> Nil
        frontend.Problem(reason) -> panic as reason
      }
    },
  )
}

// ---------------------------------------------------------------------------
// serve: delegation, through a frontend
// ---------------------------------------------------------------------------
//
// A frontend is attached to the top of a tree, not to one loop, so the point of
// these is that a child's work reaches the user as one tool result and that the
// frontend is told the child is working while it does.

// ---------------------------------------------------------------------------
// serve: the driver seam
// ---------------------------------------------------------------------------
//
// `Engine.driver` decides where a run is performed. The frontend's view must
// not depend on that choice, and what the process driver adds — a process per
// child, a deadline per request — must actually be there.

@target(erlang)
/// A model that walks a script, one output per invocation.
///
/// `runtime.Model` is a plain function and the loop calls it repeatedly, so the
/// script is advanced by counting the assistant messages already in the history
/// rather than by mutating anything.
fn replaying(outputs: List(core.ModelOutput)) -> runtime.Model {
  fn(history, _tools) {
    let answered =
      list.count(history, fn(message) {
        case message {
          core.AssistantMessage(..) -> True
          _ -> False
        }
      })
    case list.drop(outputs, answered) {
      [output, ..] -> Ok(output)
      [] -> Error("the script ran out")
    }
  }
}

@target(erlang)
fn sum_tool() -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "sum",
      description: "Add numbers.",
      parameters: "{\"type\":\"object\"}",
    ),
    run: fn(_arguments) { Ok("3") },
  )
}

@target(erlang)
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

// ---------------------------------------------------------------------------
// history: one file per conversation
// ---------------------------------------------------------------------------

pub fn a_conversation_id_becomes_a_safe_file_name_test() {
  assert history.file_name("main") == "main"
  // A Telegram group id is negative.
  assert history.file_name("-1001234567890") == "-1001234567890"
  // A dot is replaced too, so no id can climb out of the history directory.
  assert history.file_name("../../etc/passwd") == "______etc_passwd"
  assert history.file_name("") == "main"
}

// ---------------------------------------------------------------------------
// telegram: building requests
// ---------------------------------------------------------------------------

fn bot() -> telegram.Config {
  telegram.Config(
    token: "123:AA",
    api_base: "https://api.telegram.org",
    poll_seconds: 25,
    allowed_users: [7],
    identity: telegram.unknown,
  )
}

pub fn the_token_goes_in_the_path_test() {
  let request = telegram.get_updates(bot(), 0)
  assert request.method == "POST"
  assert request.url == "https://api.telegram.org/bot123:AA/getUpdates"
}

pub fn a_trailing_slash_on_the_api_base_is_not_doubled_test() {
  let request =
    telegram.get_updates(
      telegram.Config(..bot(), api_base: "http://localhost:8081/"),
      0,
    )
  assert request.url == "http://localhost:8081/bot123:AA/getUpdates"
}

pub fn the_first_poll_asks_without_an_offset_test() {
  let request = telegram.get_updates(bot(), 0)
  assert !string.contains(request.body, "offset")
  assert string.contains(request.body, "\"timeout\":25")
}

pub fn a_later_poll_acknowledges_what_came_before_test() {
  let request = telegram.get_updates(bot(), 42)
  assert string.contains(request.body, "\"offset\":42")
}

pub fn a_message_is_sent_as_plain_text_test() {
  let request = telegram.send_message(bot(), "-100", "*not* markdown")
  assert request.url == "https://api.telegram.org/bot123:AA/sendMessage"
  assert string.contains(request.body, "\"chat_id\":\"-100\"")
  assert string.contains(request.body, "*not* markdown")
  // No parse_mode: an unbalanced asterisk would fail the whole request.
  assert !string.contains(request.body, "parse_mode")
}

pub fn a_chat_action_names_the_chat_and_the_action_test() {
  let request = telegram.chat_action(bot(), "7", "typing")
  assert request.url == "https://api.telegram.org/bot123:AA/sendChatAction"
  assert string.contains(request.body, "\"action\":\"typing\"")
}

// ---------------------------------------------------------------------------
// telegram: reading responses
// ---------------------------------------------------------------------------

fn update(id: Int, user: Int, text: String) -> String {
  "{\"update_id\":"
  <> int_string(id)
  <> ",\"message\":{\"message_id\":1,\"from\":{\"id\":"
  <> int_string(user)
  <> ",\"username\":\"someone\"},\"chat\":{\"id\":"
  <> int_string(user)
  <> ",\"type\":\"private\"},\"date\":1,\"text\":\""
  <> text
  <> "\"}}"
}

fn int_string(value: Int) -> String {
  case value < 0 {
    True -> "-" <> string.inspect(0 - value)
    False -> string.inspect(value)
  }
}

fn envelope(updates: List(String)) -> String {
  "{\"ok\":true,\"result\":[" <> string.join(updates, ",") <> "]}"
}

pub fn an_allowed_message_becomes_an_input_test() {
  let assert Ok(updates) =
    telegram.updates_of(envelope([update(10, 7, "hello")]), [7])
  assert updates.offset == Some(11)
  assert updates.inputs
    == [
      frontend.Incoming(
        // The message id, so that an answer can quote it when two turns of
        // this chat overlap.
        conversation: frontend.Conversation(
          ..frontend.conversation(id: "7", label: "someone (7)"),
          reply_to: 1,
        ),
        body: frontend.Say("hello"),
        sender: frontend.Sender(
          id: "7",
          name: "someone",
          origin: frontend.Human,
        ),
        audience: frontend.Direct,
      ),
    ]
}

pub fn an_empty_poll_leaves_the_cursor_alone_test() {
  let assert Ok(updates) = telegram.updates_of(envelope([]), [7])
  assert updates.offset == None
  assert updates.inputs == []
}

pub fn a_command_arrives_as_a_command_test() {
  let assert Ok(updates) =
    telegram.updates_of(envelope([update(10, 7, "/new")]), [7])
  assert list.map(updates.inputs, fn(incoming) { incoming.body })
    == [frontend.Command("new", "")]
}

pub fn an_update_without_text_is_only_acknowledged_test() {
  // A sticker, a photo, someone joining: nothing this agent can answer.
  let body =
    "{\"ok\":true,\"result\":[{\"update_id\":4,\"message\":{\"message_id\":1,"
    <> "\"from\":{\"id\":7},\"chat\":{\"id\":7},\"date\":1,"
    <> "\"sticker\":{\"file_id\":\"x\"}}}]}"
  let assert Ok(updates) = telegram.updates_of(body, [7])
  assert updates.inputs == []
  assert updates.offset == Some(5)
}

// ---------------------------------------------------------------------------
// telegram: the allowlist
// ---------------------------------------------------------------------------

pub fn anything_that_is_not_a_user_id_is_dropped_test() {
  assert telegram.user_ids("7,@someone,") == [7]
  assert telegram.user_ids("") == []
}

// ---------------------------------------------------------------------------
// frontend: an input as the user typed it
// ---------------------------------------------------------------------------

pub fn speech_comes_back_unchanged_test() {
  assert frontend.text_of(frontend.Say("add one and two")) == "add one and two"
}

pub fn every_body_survives_a_round_trip_test() {
  // What is logged is what was parsed, so the two have to agree.
  list.each(["hello", "/new", "/say hello there"], fn(typed) {
    assert frontend.text_of(frontend.body_of(typed)) == typed
  })
}

// ---------------------------------------------------------------------------
// telegram: the log of an exchange
// ---------------------------------------------------------------------------

pub fn an_answer_is_labelled_once_and_indented_after_test() {
  assert telegram.transcript("coma (7)", telegram.answered, "55 だよ。\n内訳は…")
    == ["coma (7) < 55 だよ。", "  内訳は…"]
}

pub fn surrounding_blank_space_is_not_logged_test() {
  assert telegram.transcript("x", telegram.asked, "  hi  \n") == ["x > hi"]
}

// ---------------------------------------------------------------------------
// telegram: sending an image
// ---------------------------------------------------------------------------

@target(erlang)
fn image(name: String) -> String {
  let path = "build/" <> name
  let assert Ok(Nil) =
    simplifile.write_bits(path, <<137, 80, 78, 71, 255, 0, 1>>)
  path
}

@target(erlang)
pub fn a_photo_goes_as_multipart_with_the_file_bytes_test() {
  let conversation =
    frontend.Conversation(
      id: "42",
      label: "x",
      thread: 9,
      reply_to: 0,
      route: "",
    )
  let assert Ok(request) =
    telegram.photo_request(bot(), conversation, image("shot.png"), "hello")
  assert request.url == "https://api.telegram.org/bot123:AA/sendPhoto"
  let assert [#("content-type", kind)] = request.headers
  assert string.starts_with(kind, "multipart/form-data; boundary=")
  assert string.contains(request.body, "name=\"chat_id\"\r\n\r\n42")
  assert string.contains(request.body, "name=\"message_thread_id\"\r\n\r\n9")
  assert string.contains(request.body, "name=\"caption\"\r\n\r\nhello")
  assert string.contains(request.body, "Content-Type: image/png")
}

@target(erlang)
pub fn only_images_are_sent_test() {
  let conversation = frontend.conversation(id: "42", label: "x")
  let assert Error(_) =
    telegram.photo_request(bot(), conversation, "gleam.toml", "")
  let assert Error(_) =
    telegram.photo_request(bot(), conversation, "build/missing.png", "")
}

// ---------------------------------------------------------------------------
// telegram: replying to a particular message
// ---------------------------------------------------------------------------

fn reply(text: String, to: String) -> String {
  "{\"update_id\":10,\"message\":{\"message_id\":2,\"from\":{\"id\":7,\"username\":\"someone\"},\"chat\":{\"id\":7,\"type\":\"private\"},\"date\":1,\"text\":\""
  <> text
  <> "\",\"reply_to_message\":{\"message_id\":1,\"from\":{\"id\":99},\"text\":\""
  <> to
  <> "\"}}}"
}

pub fn a_reply_carries_the_message_it_answers_test() {
  let assert Ok(updates) =
    telegram.updates_of(envelope([reply("and the second?", "first answer")]), [
      7,
    ])
  let assert [input] = updates.inputs
  assert input.body
    == frontend.Say(
      "[In reply to this earlier message: \"first answer\"]\nand the second?",
    )
}

pub fn a_reply_that_is_a_command_stays_a_command_test() {
  assert telegram.with_quote("/new", "something") == "/new"
  assert telegram.with_quote("hi", "") == "hi"
  let long = string.repeat("a", 3000)
  assert string.length(telegram.with_quote("x", long)) < 1100
}

@target(erlang)
pub fn a_turn_is_journaled_while_it_runs_and_stored_once_it_ends_test() {
  // Until the turn ends, what it has produced is in a journal beside the
  // conversation, not in the conversation: another turn's messages could
  // otherwise land between a call and its result. Afterwards the journal is
  // gone and the conversation holds the turn in one piece.
  let directory = "build/test-journal-serve"
  let conversations = directory <> "/data/conversations"
  let _ = simplifile.delete(directory)
  let script =
    replaying([
      core.ModelOutput(
        content: "",
        tool_calls: [
          core.ToolCall(
            id: "call_1",
            name: "sum",
            arguments: "{\"numbers\":[1,2]}",
            complete: True,
          ),
        ],
        stop_reason: core.ToolUse,
      ),
      core.ModelOutput(
        content: "It is 3.",
        tool_calls: [],
        stop_reason: core.EndTurn,
      ),
    ])
  let model = fn(history, declared) {
    case list.length(history) > 3 {
      // The second invocation: the first call and its result are already in
      // the journal, though the turn is not over.
      True -> {
        let assert Ok(files) = simplifile.read_directory(conversations)
        let assert [journal] =
          list.filter(files, fn(file) { string.contains(file, ".turn-") })
        let assert Ok(text) = simplifile.read(conversations <> "/" <> journal)
        assert string.contains(text, "add one and two")
        assert string.contains(text, "call_1")
        assert string.contains(text, "\"content\":\"3\"")
        // And the conversation does not have them yet.
        let stored =
          result.unwrap(simplifile.read(conversations <> "/main.jsonl"), "")
        assert !string.contains(stored, "call_1")
        Nil
      }
      False -> Nil
    }
    script(history, declared)
  }
  serve.run(
    serve.Options(
      engine: stub_engine(model, [sum_tool()]),
      history: fn(_conversation) { history.jsonl_store(directory) },
      memory: fn(_conversation) { "" },
      prompt: "you are a test",
      max_failures: 1,
    ),
    one_message_frontend("It is 3."),
    ["add one and two"],
  )
  let assert Ok(files) = simplifile.read_directory(conversations)
  assert list.filter(files, fn(file) { string.contains(file, ".turn-") }) == []
  let assert Ok(text) = simplifile.read(conversations <> "/main.jsonl")
  assert string.contains(text, "\"kind\":\"turn\"")
  let assert Ok(session) = history.jsonl_store(directory).load()
  assert list.map(session.messages, describe)
    == ["user:add one and two", "assistant:sum", "tool:3", "assistant:It is 3."]
}

// ---- extra bots ----

fn no_files(path: String) -> Result(String, String) {
  case path {
    "/secrets/helper" -> Ok("  111:BBB\n")
    _ -> Error("no such file " <> path)
  }
}

pub fn extra_bots_take_defaults_and_read_token_files_test() {
  let defaults = telegram.Config(..bot(), token: "", allowed_users: [7])
  let assert Ok([first, second]) =
    telegram.bots_from(
      "[{\"name\":\"helper\",\"token_file\":\"/secrets/helper\"},"
        <> "{\"name\":\"scout-2\",\"token\":\"222:CCC\",\"allowed_users\":[8,9],\"poll_seconds\":3}]",
      defaults,
      no_files,
    )
  assert first.name == "helper"
  assert first.config.token == "111:BBB"
  assert first.config.allowed_users == [7]
  assert second.config.token == "222:CCC"
  assert second.config.allowed_users == [8, 9]
  assert second.config.poll_seconds == 3
}

pub fn extra_bots_refuse_unusable_entries_test() {
  let defaults = telegram.Config(..bot(), token: "", allowed_users: [])
  let parse = fn(text) { telegram.bots_from(text, defaults, no_files) }
  // No allowed users anywhere: the bot would be open to anyone.
  let assert Error(_) = parse("[{\"name\":\"a\",\"token\":\"1:A\"}]")
  let assert Error(_) = parse("[{\"name\":\"a\",\"allowed_users\":[1]}]")
  let assert Error(_) =
    parse("[{\"name\":\"../x\",\"token\":\"1:A\",\"allowed_users\":[1]}]")
  let assert Error(_) =
    parse(
      "[{\"name\":\"a\",\"token\":\"1:A\",\"allowed_users\":[1]},"
      <> "{\"name\":\"a\",\"token\":\"2:B\",\"allowed_users\":[1]}]",
    )
  let assert Error(_) = parse("{\"name\":\"a\"}")
}
