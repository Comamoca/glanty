//// Local workspace tools used by the interactive agent.
////
//// A workspace is a directory, its root. Every function has a form that takes
//// the root (`read_file_in` and so on), which is how agents in one VM each get
//// a directory of their own. The plain forms use `current`, the directory the
//// VM was started in, as a single agent always has. A path the model names
//// stays relative to the root and is checked by `checked_path`; the root is
//// chosen by the host and is not checked.

import filepath
import glanty_agent/bytes
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// The root of a workspace that is the current working directory.
pub const current = "."

/// Where a path the model named lies on disk, in the workspace at `root`.
pub fn resolve(root: String, path: String) -> String {
  case root {
    "." -> path
    _ -> string.remove_suffix(root, "/") <> "/" <> path
  }
}

/// Read a UTF-8 file below the current working directory.
pub fn read_file(path: String) -> Result(String, String) {
  read_file_in(current, path)
}

/// Read a UTF-8 file below the workspace at `root`.
pub fn read_file_in(root: String, path: String) -> Result(String, String) {
  use path <- result.try(checked_path(path))
  use contents <- result.try(
    simplifile.read(from: resolve(root, path))
    |> result.map_error(simplifile.describe_error),
  )
  case string.length(contents) > 65_536 {
    True -> Error("file is larger than 64 KiB")
    False -> Ok(contents)
  }
}

/// Write a UTF-8 file below the current working directory, creating parents.
pub fn write_file(path: String, contents: String) -> Result(String, String) {
  write_file_in(current, path, contents)
}

/// Write a UTF-8 file below the workspace at `root`, creating parents. The
/// answer names the path as the model gave it, not where it lies on disk.
pub fn write_file_in(
  root: String,
  path: String,
  contents: String,
) -> Result(String, String) {
  use path <- result.try(checked_path(path))
  let on_disk = resolve(root, path)
  use _ <- result.try(
    simplifile.create_directory_all(filepath.directory_name(on_disk))
    |> result.map_error(simplifile.describe_error),
  )
  simplifile.write(to: on_disk, contents: contents)
  |> result.map(fn(_) { "Wrote " <> path })
  |> result.map_error(simplifile.describe_error)
}

/// List names in a directory below the current working directory.
pub fn list_files(path: String) -> Result(String, String) {
  list_files_in(current, path)
}

/// List names in a directory below the workspace at `root`.
pub fn list_files_in(root: String, path: String) -> Result(String, String) {
  use path <- result.try(checked_path(path))
  simplifile.read_directory(resolve(root, path))
  |> result.map(string.join(_, "\n"))
  |> result.map_error(simplifile.describe_error)
}

/// Run a shell command from the current working directory, stopping it when
/// it has been silent for `limit` milliseconds.
pub fn run_shell(command: String, limit: Int) -> Result(String, String) {
  run_shell_in(current, command, limit)
}

/// Run a shell command from the workspace at `root`, stopping it when it has
/// been silent for `limit` milliseconds. The directory has to exist. With
/// `GLANTY_SHELL_WRAPPER` it is the wrapper that is started there, and whether
/// the command runs there too is up to the wrapper.
pub fn run_shell_in(
  root: String,
  command: String,
  limit: Int,
) -> Result(String, String) {
  use #(status, raw) <- result.try(run_shell_raw(root, command, limit))
  // A command is free to write bytes that are not text, and this is where
  // that stops being someone else's problem. See `glanty_agent/bytes`.
  let output = bytes.to_text(raw)
  case status {
    0 -> Ok(output)
    _ ->
      Error(
        "command exited with status " <> int.to_string(status) <> "\n" <> output,
      )
  }
}

/// Where scratch directories live, relative to the workspace root.
///
/// Runs that share a workspace (scheduled tasks, chat turns) used to share
/// `/tmp` too, and a model reaches for the same fixed names there every time,
/// so parallel runs overwrote each other's files. Each run gets a directory
/// here instead, named by `new_scratch`, and every command it starts is told
/// where by `scratch_prelude`.
pub const scratch_directory = ".glanty/scratch"

/// How long a scratch directory is kept after it was named: three days, in
/// milliseconds. Long enough for any one run; anything meant to last longer
/// belongs in the workspace proper.
pub const scratch_lifetime = 259_200_000

/// Name a new scratch directory for the workspace at `root`, and remove the
/// ones that have outlived `scratch_lifetime` while at it. The name is the
/// time in milliseconds, a dash and a random part, so it sorts by age and two
/// runs started in the same millisecond still differ. The directory itself is
/// made by the first command that runs (see `scratch_prelude`), which is where
/// it has to exist when `GLANTY_SHELL_WRAPPER` runs commands elsewhere.
pub fn new_scratch(root: String) -> String {
  let now = now_ms()
  sweep_scratch(root, now)
  int.to_string(now)
  <> "-"
  <> string.lowercase(int.to_base36(int.random(2_176_782_336)))
}

/// Remove the scratch directories below the workspace at `root` named more
/// than `scratch_lifetime` before `now`. Best effort: what cannot be read or
/// removed is left, and a name that does not start with a time is not
/// touched.
pub fn sweep_scratch(root: String, now: Int) -> Nil {
  let directory = resolve(root, scratch_directory)
  case simplifile.read_directory(directory) {
    Error(_) -> Nil
    Ok(names) ->
      list.each(names, fn(name) {
        let made = case string.split_once(name, "-") {
          Ok(#(stamp, _)) -> int.parse(stamp)
          Error(Nil) -> Error(Nil)
        }
        case made {
          Ok(made) if now - made > scratch_lifetime -> {
            let _ = simplifile.delete(directory <> "/" <> name)
            Nil
          }
          _ -> Nil
        }
      })
  }
}

/// The shell lines put in front of every command of a run whose scratch
/// directory is `scratch`: they make the directory and export it as
/// `GLANTY_SCRATCH` and `TMPDIR`, so `mktemp` and most tools use it unasked.
///
/// The path is built from `$PWD` when the command starts, which is the
/// workspace root, rather than from the root as this process sees it: a
/// `GLANTY_SHELL_WRAPPER` may run the command in a sandbox where the
/// workspace is mounted somewhere else.
///
/// When the command exits, the scratch directory is removed if it is still
/// empty, and so is `scratch_directory` itself: a command that never used it
/// leaves nothing behind. `rmdir` only removes empty directories, so files a
/// command kept there stay for the next command of the run. The exit status
/// of the command is not changed by this.
pub fn scratch_prelude(scratch: String) -> String {
  "GLANTY_SCRATCH=\"$PWD/"
  <> scratch_directory
  <> "/"
  <> scratch
  <> "\"; mkdir -p \"$GLANTY_SCRATCH\"; TMPDIR=\"$GLANTY_SCRATCH\"; export GLANTY_SCRATCH TMPDIR; trap 'rmdir \"$GLANTY_SCRATCH\" \"$PWD/"
  <> scratch_directory
  <> "\" 2>/dev/null' EXIT\n"
}

/// Milliseconds since the epoch.
@external(erlang, "glanty_agent_ffi", "wall_ms")
@external(javascript, "./ffi.mjs", "wallMs")
fn now_ms() -> Int

/// A path the agent may name: relative, and inside the workspace.
pub fn checked_path(path: String) -> Result(String, String) {
  let path = string.trim(path)
  let segments = string.split(path, "/")
  case
    path == ""
    || filepath.is_absolute(path)
    || list.contains(segments, "..")
    || string.contains(path, "\\")
  {
    True -> Error("path must stay inside the current working directory")
    False -> Ok(path)
  }
}

@external(erlang, "glanty_agent_ffi", "run_shell_in")
@external(javascript, "./ffi.mjs", "runShell")
fn run_shell_raw(
  root: String,
  command: String,
  limit: Int,
) -> Result(#(Int, BitArray), String)
