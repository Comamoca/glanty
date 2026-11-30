import glanty_agent/connector_tools
import glanty_agent/describe.{Group, Off, On}
import glanty_connectors/config
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn loaded(document: String, getenv: fn(String) -> String) {
  let assert Ok(parsed) = config.parse(document, getenv)
  connector_tools.Loaded("c.json", parsed)
}

fn set(_: String) -> String {
  "x"
}

fn status(groups: List(describe.Group), name: String) -> describe.Status {
  let assert Ok(group) = list.find(groups, fn(g) { g.name == name })
  group.status
}

const spotify_section =
  "\"spotify\":{\"client_id_env\":\"SID\",\"client_secret_env\":\"SSEC\",\"refresh_token_env\":\"SREF\""

pub fn a_missing_file_turns_every_connector_group_off_with_the_path_test() {
  let groups =
    describe.connector_groups(connector_tools.Absent("x/connectors.json"), True)
  assert list.length(groups) == 6
  assert list.all(groups, fn(g) {
    case g.status {
      Off(reason) -> string.contains(reason, "x/connectors.json")
      On -> False
    }
  })
}

pub fn an_invalid_file_says_why_test() {
  let assert Error(reason) =
    config.parse("{\"sources\":[{\"type\":\"gws\"}]}", set)
  let groups =
    describe.connector_groups(connector_tools.Invalid("c.json", reason), True)
  let assert Off(why) = status(groups, "google (gws)")
  assert string.contains(why, "\"gws\": true at the top level")
}

pub fn gws_needs_the_switch_and_the_command_test() {
  let without = describe.connector_groups(loaded("{}", set), True)
  let assert Off(why) = status(without, "google (gws)")
  assert string.contains(why, "\"gws\": true is not set")
  let missing = describe.connector_groups(loaded("{\"gws\":true}", set), False)
  assert status(missing, "google (gws)")
    == Off("\"gws\" is true but the gws command is not on the PATH")
  let on = describe.connector_groups(loaded("{\"gws\":true}", set), True)
  assert status(on, "google (gws)") == On
  assert status(on, "status snapshot") == On
}

pub fn spotify_names_the_unset_variables_test() {
  let groups =
    describe.connector_groups(
      loaded("{" <> spotify_section <> "}}", fn(name) {
        case name {
          "SID" -> "id"
          _ -> ""
        }
      }),
      True,
    )
  assert status(groups, "spotify")
    == Off(
      "spotify is switched off: environment variable SSEC is not set; environment variable SREF is not set",
    )
  assert status(groups, "spotify playback")
    == Off("needs the spotify group, which is off")
}

pub fn spotify_playback_needs_control_test() {
  let plain =
    describe.connector_groups(loaded("{" <> spotify_section <> "}}", set), True)
  assert status(plain, "spotify") == On
  let assert Off(why) = status(plain, "spotify playback")
  assert string.contains(why, "\"control\"")
  let controlled =
    describe.connector_groups(
      loaded("{" <> spotify_section <> ",\"control\":{}}}", set),
      True,
    )
  assert status(controlled, "spotify playback") == On
}

pub fn remo_and_nitter_follow_their_sources_test() {
  let groups =
    describe.connector_groups(
      loaded(
        "{\"sources\":[{\"type\":\"remo\",\"token_env\":\"R\"},{\"type\":\"nitter\",\"instance\":\"https://n\",\"handles\":[\"a\"]}]}",
        set,
      ),
      True,
    )
  assert status(groups, "twitter (nitter)") == On
  let assert Off(why) = status(groups, "nature remo")
  assert string.contains(why, "no \"control\" section")
}

pub fn groups_carry_the_names_of_their_tools_test() {
  let groups = describe.connector_groups(connector_tools.Absent("c"), True)
  let assert Ok(gws) = list.find(groups, fn(g) { g.name == "google (gws)" })
  assert gws.tools == ["calendar_events", "tasks_list"]
  let assert Ok(remo) = list.find(groups, fn(g) { g.name == "nature remo" })
  assert list.contains(remo.tools, "remo_list")
}

pub fn mcp_servers_are_reported_one_by_one_test() {
  assert describe.mcp_groups(describe.McpListed("m.json", []))
    == [Group("mcp", [], Off("no servers configured in m.json"))]
  let assert [Group("mcp fs", [], Off(listed))] =
    describe.mcp_groups(describe.McpListed("m.json", ["fs"]))
  assert string.contains(listed, "--describe --mcp")
  assert describe.mcp_groups(
      describe.McpProbed(
        "m.json",
        ["fs", "web"],
        ["mcp__fs__read", "mcp__fs__write"],
        ["mcp server web is unavailable: connection refused"],
      ),
    )
    == [
      Group("mcp fs", ["mcp__fs__read", "mcp__fs__write"], On),
      Group("mcp web", [], Off("unreachable: connection refused")),
    ]
}

pub fn the_report_lists_tools_reasons_and_variables_test() {
  let text =
    describe.render(
      describe.Report(
        version: "1.0.0",
        build: Some("abc123"),
        exposed: ["sum", "run_shell"],
        builtin: ["sum", "run_shell"],
        groups: [Group("google (gws)", ["calendar_events"], Off("no switch"))],
        files: [#("c.json", "absent")],
        variables: [#("SID", True), #("SSEC", False)],
        warnings: ["connectors config c.json: bad"],
      ),
    )
  assert string.contains(text, "glanty_agent 1.0.0 (build abc123)")
  assert string.contains(text, "tools offered (2):\n  sum, run_shell")
  assert string.contains(
    text,
    "google (gws): off [calendar_events]\n    why: no switch",
  )
  assert string.contains(text, "c.json: absent")
  assert string.contains(text, "SID: set")
  assert string.contains(text, "SSEC: unset")
  assert string.contains(text, "startup warnings:\n  connectors config c.json")
  let bare =
    describe.render(
      describe.Report(
        version: "1.0.0",
        build: None,
        exposed: [],
        builtin: [],
        groups: [],
        files: [],
        variables: [],
        warnings: [],
      ),
    )
  assert !string.contains(bare, "build")
  assert !string.contains(bare, "startup warnings")
}

pub fn connector_warnings_are_surfaced_test() {
  assert connector_tools.warnings(connector_tools.Absent("c.json")) == []
  let assert [missing] =
    connector_tools.warnings(connector_tools.Missing(
      "c.json",
      "GLANTY_CONNECTORS_CONFIG",
    ))
  assert string.contains(missing, "not found")
  assert connector_tools.warnings(connector_tools.Invalid(
      "c.json",
      "missing field \"type\"",
    ))
    == [
      "connectors config c.json: missing field \"type\"; connector and service tools are off",
    ]
  assert connector_tools.warnings(
      loaded("{" <> spotify_section <> "}}", fn(_) { "" }),
    )
    == [
      "connectors config c.json: spotify is switched off: environment variable SID is not set; environment variable SSEC is not set; environment variable SREF is not set",
    ]
}
