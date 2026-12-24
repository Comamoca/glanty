//// Read-only reader for a small Open Knowledge Format bundle in `knowledge/`.
////
//// This implements the useful Markdown/frontmatter subset without treating
//// frontmatter as executable configuration. Bundle paths are IDs relative to
//// the bundle root, and symlinks are refused at every traversed component.

import glanty/core
import glanty/runtime
import glanty_value
import gleam/list
import gleam/result
import gleam/string
import simplifile

const max_documents = 200

const max_file_size = 65_536

/// Read-only OKF tools over `root/knowledge`.
pub fn tools(root: String) -> List(runtime.Tool) {
  [index_tool(root), find_tool(root), read_tool(root)]
}

fn index_tool(root: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "knowledge_index",
      description: "List the Markdown knowledge documents in the read-only OKF bundle under knowledge/, with their IDs and short metadata.",
      parameters: "{\"type\":\"object\",\"properties\":{},\"required\":[]}",
    ),
    run: fn(_arguments) {
      case documents(root) {
        Ok(docs) -> Ok(render_index(docs))
        Error(reason) -> Error(core.ToolFailed(reason))
      }
    },
  )
}

fn find_tool(root: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "knowledge_find",
      description: "Search titles, frontmatter and Markdown text in the read-only OKF bundle under knowledge/. Returns matching document IDs and excerpts; read a document for full content.",
      parameters: "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}},\"required\":[\"query\"]}",
    ),
    run: fn(arguments) {
      use query <- result.try(string_field(arguments, "query"))
      case documents(root) {
        Ok(docs) -> Ok(render_matches(docs, query))
        Error(reason) -> Error(core.ToolFailed(reason))
      }
    },
  )
}

fn read_tool(root: String) -> runtime.Tool {
  runtime.Tool(
    definition: core.ToolDefinition(
      name: "knowledge_read",
      description: "Read one Markdown document from the read-only OKF bundle under knowledge/. The id is relative to knowledge/ and ends in .md.",
      parameters: "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"}},\"required\":[\"id\"]}",
    ),
    run: fn(arguments) {
      use id <- result.try(string_field(arguments, "id"))
      use path <- result.try(
        checked_id(id) |> result.map_error(core.InvalidArguments),
      )
      use full_path <- result.try(
        safe_path(root, "knowledge/" <> path)
        |> result.map_error(core.ToolFailed),
      )
      case simplifile.read(full_path) {
        Error(error) -> Error(core.ToolFailed(simplifile.describe_error(error)))
        Ok(contents) ->
          case string.length(contents) > max_file_size {
            True -> Error(core.ToolFailed("knowledge document exceeds 64 KiB"))
            False -> Ok(render_document(id, parse_document(id, contents)))
          }
      }
    },
  )
}

type Document {
  Document(
    id: String,
    title: String,
    kind: String,
    status: String,
    verified: String,
    stale_after: String,
    sources: String,
    content: String,
  )
}

fn documents(root: String) -> Result(List(Document), String) {
  let bundle = root <> "/knowledge"
  case simplifile.is_directory(bundle) {
    Ok(False) -> Ok([])
    Error(simplifile.Enoent) -> Ok([])
    Error(error) -> Error(simplifile.describe_error(error))
    Ok(True) ->
      case simplifile.is_symlink(bundle) {
        Ok(True) -> Error("symlinks are not allowed in the knowledge bundle")
        Error(error) -> Error(simplifile.describe_error(error))
        Ok(False) -> collect_files(root, "knowledge", max_documents)
      }
  }
}

fn collect_files(
  root: String,
  relative: String,
  remaining: Int,
) -> Result(List(Document), String) {
  case remaining <= 0 {
    True -> Ok([])
    False -> {
      use full_directory <- result.try(safe_path(root, relative))
      use names <- result.try(
        simplifile.read_directory(full_directory)
        |> result.map_error(fn(error) { simplifile.describe_error(error) }),
      )
      collect_names(root, relative, names, remaining, [])
    }
  }
}

fn collect_names(
  root: String,
  relative: String,
  names: List(String),
  remaining: Int,
  found: List(Document),
) -> Result(List(Document), String) {
  case remaining <= 0 || names == [] {
    True -> Ok(found)
    False -> {
      let assert [name, ..rest] = names
      let child = join_path(relative, name)
      use full_path <- result.try(safe_path(root, child))
      case simplifile.is_symlink(full_path) {
        Ok(True) -> collect_names(root, relative, rest, remaining, found)
        Error(error) -> Error(simplifile.describe_error(error))
        Ok(False) ->
          case simplifile.is_directory(full_path) {
            Ok(True) -> {
              use nested <- result.try(collect_files(root, child, remaining))
              collect_names(
                root,
                relative,
                rest,
                remaining - list.length(nested),
                list.append(found, nested),
              )
            }
            Error(error) -> Error(simplifile.describe_error(error))
            Ok(False) ->
              case string.ends_with(name, ".md") {
                False -> collect_names(root, relative, rest, remaining, found)
                True -> {
                  let id = string.drop_start(child, string.length("knowledge/"))
                  case simplifile.read(full_path) {
                    Error(error) -> Error(simplifile.describe_error(error))
                    Ok(contents) ->
                      case string.length(contents) > max_file_size {
                        True ->
                          Error("knowledge document exceeds 64 KiB: " <> id)
                        False -> {
                          let document = parse_document(id, contents)
                          collect_names(
                            root,
                            relative,
                            rest,
                            remaining - 1,
                            list.append(found, [document]),
                          )
                        }
                      }
                  }
                }
              }
          }
      }
    }
  }
}

fn parse_document(id: String, raw: String) -> Document {
  let #(metadata, content) = frontmatter(raw)
  Document(
    id:,
    title: metadata_value(metadata, "title")
      |> default(string.remove_suffix(id, ".md")),
    kind: metadata_value(metadata, "type") |> default("unspecified"),
    status: metadata_value(metadata, "status") |> default("unspecified"),
    verified: metadata_value(metadata, "verified") |> default("unspecified"),
    stale_after: metadata_value(metadata, "stale_after")
      |> default("unspecified"),
    sources: metadata_value(metadata, "sources") |> default("unspecified"),
    content:,
  )
}

fn frontmatter(raw: String) -> #(List(#(String, String)), String) {
  let lines = string.split(raw, "\n")
  case lines {
    ["---", ..rest] -> take_frontmatter(rest, [], [])
    _ -> #([], raw)
  }
}

fn take_frontmatter(
  lines: List(String),
  metadata: List(#(String, String)),
  body: List(String),
) -> #(List(#(String, String)), String) {
  case lines {
    [] -> #([], string.join(["---", ..list.reverse(body)], "\n"))
    ["---", ..rest] -> #(list.reverse(metadata), string.join(rest, "\n"))
    [line, ..rest] ->
      case string.split_once(line, ":") {
        Ok(#(key, value)) -> {
          let key = string.trim(key)
          let value = clean_value(value)
          take_frontmatter(rest, [#(key, value), ..metadata], [line, ..body])
        }
        Error(Nil) -> take_frontmatter(rest, metadata, [line, ..body])
      }
  }
}

fn metadata_value(metadata: List(#(String, String)), key: String) -> String {
  case list.key_find(metadata, key) {
    Ok(value) -> value
    Error(_) -> ""
  }
}

fn clean_value(value: String) -> String {
  let value = string.trim(value)
  case string.length(value) >= 2 {
    True -> {
      let first = string.slice(value, 0, 1)
      let last = string.slice(value, string.length(value) - 1, 1)
      case
        { { first == "\"" && last == "\"" } || { first == "'" && last == "'" } }
      {
        True -> string.slice(value, 1, string.length(value) - 2)
        False -> value
      }
    }
    False -> value
  }
}

fn render_index(docs: List(Document)) -> String {
  case docs {
    [] ->
      "OKF bundle is empty (or knowledge/ does not exist). Add reviewed Markdown documents with YAML frontmatter."
    _ ->
      "Read-only OKF bundle. IDs are relative to knowledge/. Status and dates are declared metadata, not independently verified.\n\n"
      <> string.join(
        list.map(docs, fn(doc) {
          "- "
          <> doc.id
          <> " — "
          <> doc.title
          <> " (type: "
          <> doc.kind
          <> ", status: "
          <> doc.status
          <> ", verified: "
          <> doc.verified
          <> ", stale_after: "
          <> doc.stale_after
          <> ", sources: "
          <> doc.sources
          <> ")"
        }),
        "\n",
      )
  }
}

fn render_matches(docs: List(Document), query: String) -> String {
  let needle = string.lowercase(string.trim(query))
  case needle {
    "" -> "Provide a non-empty search query."
    _ -> {
      let matches =
        list.filter(docs, fn(doc) {
          string.contains(
            string.lowercase(
              doc.title
              <> "\n"
              <> doc.kind
              <> "\n"
              <> doc.status
              <> "\n"
              <> doc.verified
              <> "\n"
              <> doc.stale_after
              <> "\n"
              <> doc.sources
              <> "\n"
              <> doc.content,
            ),
            needle,
          )
        })
      case matches {
        [] -> "No matching knowledge documents."
        _ ->
          string.join(
            list.map(matches, fn(doc) {
              "- "
              <> doc.id
              <> " — "
              <> doc.title
              <> "\n  "
              <> excerpt(doc.content)
            }),
            "\n",
          )
      }
    }
  }
}

fn render_document(id: String, doc: Document) -> String {
  "ID: "
  <> id
  <> "\nTitle: "
  <> doc.title
  <> "\nType: "
  <> doc.kind
  <> "\nStatus: "
  <> doc.status
  <> "\nVerified: "
  <> doc.verified
  <> "\nStale after: "
  <> doc.stale_after
  <> "\nSources: "
  <> doc.sources
  <> "\n\n"
  <> doc.content
}

fn excerpt(content: String) -> String {
  let compact = content |> string.replace("\n", " ") |> string.trim()
  case string.length(compact) > 240 {
    True -> string.slice(compact, 0, 240) <> "…"
    False -> compact
  }
}

fn checked_id(id: String) -> Result(String, String) {
  let id = string.trim(id)
  let segments = string.split(id, "/")
  case
    id == ""
    || !string.ends_with(id, ".md")
    || list.contains(segments, "..")
    || list.contains(segments, "")
    || string.contains(id, "\\")
    || string.starts_with(id, "/")
  {
    True ->
      Error(
        "id must be a Markdown path relative to knowledge/ and stay inside the bundle",
      )
    False -> Ok(id)
  }
}

fn safe_path(root: String, relative: String) -> Result(String, String) {
  let segments = string.split(relative, "/")
  safe_segments(root, [], segments)
}

fn safe_segments(
  root: String,
  built: List(String),
  segments: List(String),
) -> Result(String, String) {
  case segments {
    [] -> Ok(root <> "/" <> string.join(list.reverse(built), "/"))
    [segment, ..rest] -> {
      let next = [segment, ..built] |> list.reverse |> string.join("/")
      let candidate = root <> "/" <> next
      case simplifile.is_symlink(candidate) {
        Ok(True) -> Error("symlinks are not allowed in the knowledge bundle")
        Error(simplifile.Enoent) -> Error("knowledge path does not exist")
        Error(error) -> Error(simplifile.describe_error(error))
        Ok(False) -> safe_segments(root, [segment, ..built], rest)
      }
    }
  }
}

fn join_path(left: String, right: String) -> String {
  case left {
    "" -> right
    _ -> left <> "/" <> right
  }
}

fn default(value: String, fallback: String) -> String {
  case value {
    "" -> fallback
    _ -> value
  }
}

fn string_field(
  arguments: String,
  name: String,
) -> Result(String, core.ToolFailure) {
  use parsed <- result.try(
    glanty_value.parse(arguments) |> result.map_error(core.InvalidArguments),
  )
  case parsed {
    glanty_value.Object(entries) ->
      case list.key_find(entries, name) {
        Ok(glanty_value.Text(value)) -> Ok(value)
        Ok(_) -> Error(core.InvalidArguments(name <> " must be a string"))
        Error(_) -> Error(core.InvalidArguments("missing field " <> name))
      }
    _ -> Error(core.InvalidArguments("arguments must be a JSON object"))
  }
}
