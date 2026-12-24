import glanty/core
import glanty/runtime
import glanty_agent/knowledge
import gleam/list
import gleam/string
import gleeunit
import simplifile

pub fn main() -> Nil {
  gleeunit.main()
}

fn find_tool(tools: List(runtime.Tool), name: String) -> runtime.Tool {
  let assert Ok(found) =
    list.find(tools, fn(tool) { tool.definition.name == name })
  found
}

pub fn index_find_and_read_okf_markdown_test() {
  let root = "build/knowledge-tool-test"
  let _ = simplifile.delete_all([root])
  let assert Ok(Nil) =
    simplifile.create_directory_all(root <> "/knowledge/guide")
  let assert Ok(Nil) =
    simplifile.write(
      to: root <> "/knowledge/guide/start.md",
      contents: "---\ntype: concept\ntitle: Getting Started\nstatus: active\nverified: 2026-12-01\nstale_after: 2027-01-01\nsources: [\"docs\"]\n---\nUse the safe setup procedure.",
    )
  let tools = knowledge.tools(root)
  let assert Ok(index) = find_tool(tools, "knowledge_index").run("{}")
  assert string.contains(index, "guide/start.md")
  assert string.contains(index, "Getting Started")
  let assert Ok(found) =
    find_tool(tools, "knowledge_find").run("{\"query\":\"safe setup\"}")
  assert string.contains(found, "guide/start.md")
  let assert Ok(read) =
    find_tool(tools, "knowledge_read").run("{\"id\":\"guide/start.md\"}")
  assert string.contains(read, "Verified: 2026-12-01")
  assert string.contains(read, "Use the safe setup procedure.")
  let _ = simplifile.delete_all([root])
}

pub fn read_refuses_traversal_and_symlinks_test() {
  let root = "build/knowledge-boundary-test"
  let outside = "build/knowledge-outside.md"
  let _ = simplifile.delete_all([root, outside])
  let assert Ok(Nil) = simplifile.create_directory_all(root <> "/knowledge")
  let assert Ok(Nil) = simplifile.write(to: outside, contents: "outside")
  let assert Ok(Nil) =
    simplifile.create_symlink(
      to: "../../knowledge-outside.md",
      from: root <> "/knowledge/escape.md",
    )
  let read = find_tool(knowledge.tools(root), "knowledge_read")
  let assert Error(core.InvalidArguments(_)) =
    read.run("{\"id\":\"../knowledge-outside.md\"}")
  let assert Error(core.ToolFailed(reason)) = read.run("{\"id\":\"escape.md\"}")
  assert string.contains(reason, "symlink")
  let _ = simplifile.delete_all([root, outside])
}
