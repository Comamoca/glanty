//// Tests for workspaces that agents in one VM do not share.

import glanty/core
import glanty/runtime
import glanty_agent/tools
import glanty_agent/workspace
import gleam/int
import gleam/list
import gleam/string
import simplifile

fn fresh(name: String) -> String {
  let root = "build/workspace_test/" <> name
  let _ = simplifile.delete(root)
  let assert Ok(Nil) = simplifile.create_directory_all(root)
  root
}

pub fn resolve_keeps_the_current_directory_as_it_was_test() {
  assert workspace.resolve(".", "a/b.txt") == "a/b.txt"
  assert workspace.resolve("rooms/alpha", "a.txt") == "rooms/alpha/a.txt"
  assert workspace.resolve("rooms/alpha/", "a.txt") == "rooms/alpha/a.txt"
}

pub fn a_file_written_in_one_workspace_is_not_in_another_test() {
  let alpha = fresh("alpha")
  let beta = fresh("beta")
  assert workspace.write_file_in(alpha, "notes/a.txt", "mine")
    == Ok("Wrote notes/a.txt")
  assert workspace.read_file_in(alpha, "notes/a.txt") == Ok("mine")
  let assert Error(_) = workspace.read_file_in(beta, "notes/a.txt")
  assert workspace.list_files_in(beta, ".") == Ok("")
  assert workspace.list_files_in(alpha, ".") == Ok("notes")
}

pub fn a_path_cannot_leave_its_workspace_test() {
  let alpha = fresh("escape")
  let assert Error(_) = workspace.read_file_in(alpha, "../alpha/a.txt")
  let assert Error(_) = workspace.write_file_in(alpha, "/tmp/x", "no")
}

pub fn a_shell_command_starts_in_its_workspace_test() {
  let alpha = fresh("shell")
  let assert Ok(_) = workspace.write_file_in(alpha, "marker.txt", "here")
  assert workspace.run_shell_in(alpha, "cat marker.txt", 30_000) == Ok("here")
  let assert Ok(listing) = workspace.run_shell_in(alpha, "ls", 30_000)
  assert string.trim(listing) == "marker.txt"
}

pub fn a_shell_in_a_missing_directory_fails_the_call_test() {
  let assert Error(_) =
    workspace.run_shell_in("build/workspace_test/missing", "true", 30_000)
}

pub fn the_tools_of_two_agents_work_in_their_own_workspaces_test() {
  let alpha = fresh("tools_alpha")
  let beta = fresh("tools_beta")
  let assert Ok(write) = find(tools.base_in(alpha), "write_file")
  let assert Ok(_) = write.run("{\"path\":\"a.txt\",\"contents\":\"alpha\"}")
  let assert Ok(read) = find(tools.base_in(beta), "read_file")
  let assert Error(_) = read.run("{\"path\":\"a.txt\"}")
  let assert Ok(read) = find(tools.base_in(alpha), "read_file")
  assert read.run("{\"path\":\"a.txt\"}") == Ok("alpha")
}

fn find(
  available: List(runtime.Tool),
  name: String,
) -> Result(runtime.Tool, Nil) {
  case available {
    [] -> Error(Nil)
    [tool, ..rest] ->
      case tool.definition.name == name {
        True -> Ok(tool)
        False -> find(rest, name)
      }
  }
}

pub fn write_file_takes_content_or_contents_test() {
  let root = fresh("write_alias")
  let assert Ok(write) = find(tools.base_in(root), "write_file")
  assert string.contains(write.definition.parameters, "\"content\"")
  let assert Ok(_) = write.run("{\"path\":\"a.txt\",\"content\":\"one\"}")
  assert workspace.read_file_in(root, "a.txt") == Ok("one")
  let assert Ok(_) = write.run("{\"path\":\"b.txt\",\"contents\":\"two\"}")
  assert workspace.read_file_in(root, "b.txt") == Ok("two")
  let assert Error(core.InvalidArguments(reason)) =
    write.run("{\"path\":\"c.txt\"}")
  assert reason == "missing field content"
  let assert Error(core.InvalidArguments(_)) =
    write.run("{\"path\":\"c.txt\",\"content\":1}")
}

pub fn a_shell_command_gets_a_scratch_directory_of_its_run_test() {
  let root = fresh("scratch")
  let assert Ok(shell) = find(tools.base_in(root), "run_shell")
  let assert Ok(first) =
    shell.run(
      "{\"command\":\"printf '%s|%s' \\\"$GLANTY_SCRATCH\\\" \\\"$TMPDIR\\\"\"}",
    )
  let assert [scratch, tmpdir] = string.split(first, "|")
  assert scratch == tmpdir
  assert string.contains(scratch, "/.glanty/scratch/")
  // The directory exists, and the next command of the run sees the same one.
  let assert Ok(_) =
    shell.run("{\"command\":\"echo kept > \\\"$TMPDIR/f\\\"\"}")
  let assert Ok(again) =
    shell.run("{\"command\":\"cat \\\"$GLANTY_SCRATCH/f\\\"\"}")
  assert string.trim(again) == "kept"
  // Another run in the same workspace has a directory of its own.
  let assert Ok(other) = find(tools.base_in(root), "run_shell")
  let assert Ok(elsewhere) =
    other.run("{\"command\":\"printf %s \\\"$GLANTY_SCRATCH\\\"\"}")
  assert elsewhere != scratch
  let assert Error(_) =
    other.run("{\"command\":\"cat \\\"$GLANTY_SCRATCH/f\\\"\"}")
}

pub fn an_unused_scratch_directory_leaves_nothing_behind_test() {
  let root = fresh("scratch_unused")
  let assert Ok(shell) = find(tools.base_in(root), "run_shell")
  let assert Ok(_) = shell.run("{\"command\":\"echo hi\"}")
  assert simplifile.is_directory(root <> "/" <> workspace.scratch_directory)
    == Ok(False)
  // Removing it does not change how the command ended.
  let assert Error(_) = shell.run("{\"command\":\"exit 3\"}")
  assert simplifile.is_directory(root <> "/" <> workspace.scratch_directory)
    == Ok(False)
}

pub fn a_fresh_scratch_replaces_run_shell_in_place_test() {
  let root = fresh("fresh_scratch")
  let base = tools.base_in(root)
  let names = fn(available: List(runtime.Tool)) {
    list.map(available, fn(tool) { tool.definition.name })
  }
  let turned = tools.with_fresh_scratch(base, root)
  assert names(turned) == names(base)
  let assert Ok(before) = find(base, "run_shell")
  let assert Ok(after) = find(turned, "run_shell")
  let command = "{\"command\":\"printf %s \\\"$GLANTY_SCRATCH\\\"\"}"
  assert before.run(command) != after.run(command)
  // A tool set without a shell is left alone.
  let reading = [tools.sum()]
  assert names(tools.with_fresh_scratch(reading, root)) == ["sum"]
}

pub fn old_scratch_directories_are_swept_test() {
  let root = fresh("sweep")
  let directory = root <> "/" <> workspace.scratch_directory
  let now = 1_000_000_000_000
  let old = int.to_string(now - workspace.scratch_lifetime - 1) <> "-a"
  let young = int.to_string(now - 1000) <> "-b"
  let assert Ok(Nil) = simplifile.create_directory_all(directory <> "/" <> old)
  let assert Ok(Nil) =
    simplifile.create_directory_all(directory <> "/" <> young)
  let assert Ok(Nil) =
    simplifile.create_directory_all(directory <> "/not-a-time")
  workspace.sweep_scratch(root, now)
  let assert Ok(left) = simplifile.read_directory(directory)
  assert list.sort(left, string.compare) == [young, "not-a-time"]
}
