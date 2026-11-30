//// The watcher's standing instructions: the configured brief, which may sit
//// in a read-only store, and the workspace's own, which the agent can fix.
//// Erlang only, like the watcher.

@target(erlang)
import glanty_agent/watch
@target(erlang)
import gleam/string

@target(erlang)
pub fn the_workspace_brief_follows_the_configured_one_and_wins_test() {
  let assert [configured, local, hint] =
    watch.briefing("never post\n", "report in Japanese")
  assert configured == "Standing instructions for the watcher:\nnever post"
  assert string.starts_with(local, "Standing instructions from the workspace")
  assert string.contains(local, "these win")
  assert string.ends_with(local, "\nreport in Japanese")
  assert string.contains(hint, watch.workspace_brief)
}
