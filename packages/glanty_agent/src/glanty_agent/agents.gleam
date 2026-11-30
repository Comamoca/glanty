//// The agents this one may delegate to.
////
//// An agent tree is a Gleam value, not a configuration file: a child carries
//// its own model endpoint, its own subset of tools and its own turn limit, and
//// none of that is expressible in an environment variable. Writing it here also
//// keeps it type checked.
////
//// The point of giving each child its own tool subset is the division of
//// labour. The researcher can read and run commands but cannot write, so a
//// delegated investigation cannot change the workspace; the scribe can write
//// but has no shell. The parent sees both as ordinary tools.
////
//// Nothing in this module performs IO. Which driver runs the tree decides
//// whether a child gets a process of its own: `glanty_otp` gives it one,
//// `glanty/runtime.run` runs it in place.

import glanty/core
import glanty/runtime
import glanty_agent/settings.{type Settings, model_of}
import glanty_agent/tools

/// The agents declared to the top level agent.
pub fn all(settings: Settings) -> List(runtime.Agent) {
  [researcher(settings), scribe(settings)]
}

/// A config that delegates to `all`, with every tool still available to the
/// parent itself.
pub fn supervising(settings: Settings) -> runtime.Config {
  runtime.Config(
    model: model_of(settings),
    tools: tools.all(),
    agents: all(settings),
    max_turns: settings.max_turns,
  )
}

/// Reads and inspects, and cannot write: `write_file` is not in its list, so
/// the loop refuses the call even if the model asks for it by name.
fn researcher(settings: Settings) -> runtime.Agent {
  runtime.Agent(
    definition: core.AgentDefinition(
      name: "researcher",
      description: "Investigate a question against the workspace and report back in prose. It can list files, read them and run shell commands, but cannot write. Give it one self-contained task; it does not see this conversation.",
      parameters: "{\"type\":\"object\",\"properties\":{\"task\":{\"type\":\"string\",\"description\":\"The question to investigate, in full.\"}},\"required\":[\"task\"]}",
    ),
    config: runtime.Config(
      model: model_of(settings),
      tools: [tools.list_files(), tools.read_file(), tools.run_shell()],
      agents: [],
      // Its own budget. An investigation that has not converged by here comes
      // back as a failure, which the parent is free to work around.
      max_turns: settings.sub_max_turns,
    ),
  )
}

/// Writes files and does arithmetic, with no shell.
fn scribe(settings: Settings) -> runtime.Agent {
  runtime.Agent(
    definition: core.AgentDefinition(
      name: "scribe",
      description: "Write files in the workspace. Say what to write and where, in full; it has no shell and does not see this conversation.",
      parameters: "{\"type\":\"object\",\"properties\":{\"task\":{\"type\":\"string\",\"description\":\"What to write and where, in full.\"}},\"required\":[\"task\"]}",
    ),
    config: runtime.Config(
      model: model_of(settings),
      tools: [
        tools.read_file(),
        tools.write_file(),
        tools.sum(),
        tools.word_count(),
      ],
      agents: [],
      max_turns: settings.sub_max_turns,
    ),
  )
}
