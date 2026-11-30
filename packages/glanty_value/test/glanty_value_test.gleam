import glanty_value
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn parse_and_render_preserve_the_value_test() {
  let document =
    "{\"text\":\"hi\",\"int\":3,\"float\":3.5,\"bool\":true,\"null\":null,\"list\":[1,\"two\"]}"
  let assert Ok(tree) = glanty_value.parse(document)
  // Object keys come from a Dict, so their order is not preserved — the value
  // is. Rendering and parsing again has to give the same tree.
  let assert Ok(again) = glanty_value.parse(glanty_value.to_string(tree))
  assert same(tree, again)
}

pub fn parse_reads_every_shape_test() {
  let assert Ok(entries) =
    glanty_value.parse(
      "{\"text\":\"hi\",\"int\":3,\"float\":3.5,\"bool\":true,\"null\":null,\"list\":[1,\"two\"]}",
    )
    |> result.map(as_entries)
  assert lookup(entries, "text") == glanty_value.Text("hi")
  assert lookup(entries, "int") == glanty_value.Integer(3)
  assert lookup(entries, "float") == glanty_value.Number(3.5)
  assert lookup(entries, "bool") == glanty_value.Boolean(True)
  assert lookup(entries, "null") == glanty_value.Null
  assert lookup(entries, "list")
    == glanty_value.Array([glanty_value.Integer(1), glanty_value.Text("two")])
}

pub fn parse_rejects_a_document_that_is_not_json_test() {
  assert result.is_error(glanty_value.parse("{\"type\":\"object\""))
  assert result.is_error(glanty_value.parse("{type: object}"))
  assert result.is_error(glanty_value.parse(""))
  assert !glanty_value.is_json("{\"type\":\"object\"")
}

pub fn describe_renders_a_decode_failure_on_one_line_test() {
  assert glanty_value.describe(json.UnexpectedEndOfInput)
    == "unexpected end of input"
  assert glanty_value.describe(json.UnexpectedByte("0x74"))
    == "unexpected byte 0x74"
  assert glanty_value.describe(json.UnexpectedSequence("<["))
    == "unexpected sequence <["
  assert glanty_value.describe(
      json.UnableToDecode([
        decode.DecodeError(expected: "String", found: "Float", path: [
          "messages",
          "content",
        ]),
      ]),
    )
    == "unable to decode: expected String, found Float at messages.content"
}

// --- Reading a tree without asserting on key order ---------------------------

fn as_entries(tree: glanty_value.Value) -> List(#(String, glanty_value.Value)) {
  case tree {
    glanty_value.Object(entries) -> entries
    _ -> []
  }
}

fn lookup(
  entries: List(#(String, glanty_value.Value)),
  name: String,
) -> glanty_value.Value {
  case entries {
    [] -> glanty_value.Null
    [#(key, value), ..rest] ->
      case key == name {
        True -> value
        False -> lookup(rest, name)
      }
  }
}

/// Value equality that does not depend on the order of object keys.
fn same(left: glanty_value.Value, right: glanty_value.Value) -> Bool {
  case left, right {
    glanty_value.Text(a), glanty_value.Text(b) -> a == b
    glanty_value.Integer(a), glanty_value.Integer(b) -> a == b
    glanty_value.Number(a), glanty_value.Number(b) -> a == b
    glanty_value.Boolean(a), glanty_value.Boolean(b) -> a == b
    glanty_value.Null, glanty_value.Null -> True
    glanty_value.Array(a), glanty_value.Array(b) -> all_same(a, b)
    glanty_value.Object(a), glanty_value.Object(b) ->
      list.length(a) == list.length(b)
      && list.all(a, fn(entry) { same(entry.1, lookup(b, entry.0)) })
    _, _ -> False
  }
}

fn all_same(
  left: List(glanty_value.Value),
  right: List(glanty_value.Value),
) -> Bool {
  case left, right {
    [], [] -> True
    [a, ..rest_a], [b, ..rest_b] -> same(a, b) && all_same(rest_a, rest_b)
    _, _ -> False
  }
}
