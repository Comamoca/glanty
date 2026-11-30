//// A JSON value tree.
////
//// It exists for one reason: a tool's JSON Schema reaches this package as a raw
//// string (that is how `glanty/core` carries it), and embedding that string in
//// a request body must not escape it as a string literal. Parsing it into a
//// tree and encoding the tree back gives a body that is JSON all the way down,
//// and rejects an invalid schema before any request is sent.

import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/string

pub type Value {
  Text(String)
  Integer(Int)
  Number(Float)
  Boolean(Bool)
  Null
  Array(List(Value))
  Object(List(#(String, Value)))
}

/// Parse a JSON document into a value tree.
pub fn parse(from document: String) -> Result(Value, String) {
  json.parse(document, decoder())
  |> result.map_error(describe)
}

/// Render a value tree back into JSON.
pub fn to_json(value: Value) -> json.Json {
  case value {
    Text(text) -> json.string(text)
    Integer(int) -> json.int(int)
    Number(float) -> json.float(float)
    Boolean(bool) -> json.bool(bool)
    Null -> json.null()
    Array(values) -> json.preprocessed_array(list.map(values, to_json))
    Object(entries) ->
      json.object(list.map(entries, fn(entry) { #(entry.0, to_json(entry.1)) }))
  }
}

/// Whether a document parses as JSON at all. Used to tell a tool call whose
/// arguments arrived whole from one that was cut off mid-stream.
pub fn is_json(document: String) -> Bool {
  result.is_ok(parse(from: document))
}

/// A decoder for any JSON value at all.
///
/// Exported for callers that read a JSON tree out of a larger document, where
/// `parse` on the whole document is not what is wanted.
pub fn decoder() -> decode.Decoder(Value) {
  decode.one_of(decode.map(decode.string, Text), [
    // Integer before Number: on both targets `float` refuses an integer and
    // `int` refuses a float, so the order only decides which is tried first.
    decode.map(decode.int, Integer),
    decode.map(decode.float, Number),
    decode.map(decode.bool, Boolean),
    null_decoder(),
    decode.map(decode.list(decode.recursive(decoder)), Array),
    // Objects arrive as a Dict, so key order is not preserved. JSON objects are
    // unordered, and the providers do not care.
    decode.map(
      decode.dict(decode.string, decode.recursive(decoder)),
      fn(entries) { Object(dict.to_list(entries)) },
    ),
  ])
}

/// Succeeds only on JSON null: `decode.optional` returns `None` for null and
/// fails for anything that is not a string.
fn null_decoder() -> decode.Decoder(Value) {
  decode.new_primitive_decoder("Null", fn(data) {
    case decode.run(data, decode.optional(decode.string)) {
      Ok(option.None) -> Ok(Null)
      _ -> Error(Null)
    }
  })
}

/// Render a gleam_json decode failure as one line.
pub fn describe(error: json.DecodeError) -> String {
  case error {
    json.UnexpectedEndOfInput -> "unexpected end of input"
    json.UnexpectedByte(byte) -> "unexpected byte " <> byte
    json.UnexpectedSequence(sequence) -> "unexpected sequence " <> sequence
    json.UnableToDecode(errors) ->
      "unable to decode: "
      <> string.join(
        list.map(errors, fn(error) {
          let decode.DecodeError(expected:, found:, path:) = error
          "expected "
          <> expected
          <> ", found "
          <> found
          <> " at "
          <> string.join(path, ".")
        }),
        "; ",
      )
  }
}

/// Render a value tree as a JSON document.
pub fn to_string(value: Value) -> String {
  json.to_string(to_json(value))
}
