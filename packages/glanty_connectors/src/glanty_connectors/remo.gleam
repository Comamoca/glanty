//// Nature Remo: what the room is like, and what the house is doing.
////
//// All `State`. The Cloud API is rate limited (30 requests per five minutes),
//// so a poll is two requests and the agent should not poll faster than every
//// few minutes; the sensor values only change that often anyway.
////
//// Reading only. Sending a signal or changing the air conditioner is an action
//// in the world, and it is deliberately not in this module: it belongs behind
//// a tool the user has approved, not in something that runs on a timer.

import glanty_connectors.{
  type Observation, type Poll, High, Low, Normal, Observation, Poll, State,
}
import glanty_connectors/time
import glanty_connectors/web
import glanty_llm.{type HttpRequest, HttpRequest}
import gleam/bool
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// When a room is uncomfortable enough to mention, and when the house is
/// drawing enough power to mention.
pub type Thresholds {
  Thresholds(hot_above: Float, cold_below: Float, watts_above: Int)
}

pub fn default_thresholds() -> Thresholds {
  Thresholds(hot_above: 30.0, cold_below: 10.0, watts_above: 3000)
}

const base = "https://api.nature.global/1"

pub fn devices(token: String, thresholds: Thresholds) -> Poll {
  Poll(
    source: "remo",
    request: web.get(base <> "/devices", [], token, []),
    read: fn(response) { web.read(response, decode.list(device(thresholds))) },
  )
}

pub fn appliances(token: String, thresholds: Thresholds) -> Poll {
  Poll(
    source: "remo",
    request: web.get(base <> "/appliances", [], token, []),
    read: fn(response) {
      web.read(response, {
        use all <- decode.then(decode.list(appliance(thresholds)))
        decode.success(option.values(all))
      })
    },
  )
}

fn reading(
  name: String,
  next: fn(Option(#(Float, String))) -> decode.Decoder(b),
) -> decode.Decoder(b) {
  web.at(
    ["newest_events", name],
    None,
    decode.optional({
      use value <- decode.field("val", number())
      use created <- decode.optional_field("created_at", "", decode.string)
      decode.success(#(value, created))
    }),
    next,
  )
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [decode.map(decode.int, int.to_float)])
}

fn device(thresholds: Thresholds) -> decode.Decoder(Observation) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use temperature <- reading("te")
  use humidity <- reading("hu")
  use light <- reading("il")
  let at = case temperature {
    Some(#(_, created)) -> option.from_result(time.parse(created))
    None -> None
  }
  let urgency = case temperature {
    Some(#(t, _)) ->
      case t >=. thresholds.hot_above || t <=. thresholds.cold_below {
        True -> High
        False -> Low
      }
    None -> Low
  }
  let parts =
    list.filter_map(
      [
        #("temperature", temperature, "°C"),
        #("humidity", humidity, "%"),
        #("light", light, ""),
      ],
      fn(part) {
        case part.1 {
          Some(#(value, _)) ->
            Ok(part.0 <> " " <> float.to_string(value) <> part.2)
          None -> Error(Nil)
        }
      },
    )
  decode.success(Observation(
    source: "remo",
    id: "device:" <> id,
    title: name <> ": " <> join(parts),
    detail: case urgency {
      High -> "outside the comfortable range"
      _ -> ""
    },
    url: "",
    at: at,
    urgency: urgency,
    mode: State,
  ))
}

fn join(parts: List(String)) -> String {
  case parts {
    [] -> "no reading"
    _ ->
      list.fold(list.drop(parts, 1), first(parts), fn(a, b) { a <> ", " <> b })
  }
}

fn first(parts: List(String)) -> String {
  case parts {
    [head, ..] -> head
    [] -> ""
  }
}

fn appliance(thresholds: Thresholds) -> decode.Decoder(Option(Observation)) {
  use id <- decode.field("id", decode.string)
  use nickname <- decode.field("nickname", decode.string)
  use kind <- decode.field("type", decode.string)
  case kind {
    "AC" -> aircon(id, nickname)
    "EL_SMART_METER" -> meter(id, nickname, thresholds)
    _ -> decode.success(None)
  }
}

fn aircon(id: String, nickname: String) -> decode.Decoder(Option(Observation)) {
  use button <- web.at(["settings", "button"], "", decode.string)
  use mode <- web.at(["settings", "mode"], "", decode.string)
  use temp <- web.at(["settings", "temp"], "", decode.string)
  let on = button != "power-off"
  decode.success(
    Some(Observation(
      source: "remo",
      id: "ac:" <> id,
      title: nickname
        <> ": "
        <> case on {
        True -> "on (" <> mode <> " " <> temp <> ")"
        False -> "off"
      },
      detail: "",
      url: "",
      at: None,
      urgency: Low,
      mode: State,
    )),
  )
}

fn meter(
  id: String,
  nickname: String,
  thresholds: Thresholds,
) -> decode.Decoder(Option(Observation)) {
  use properties <- web.at(
    ["smart_meter", "echonetlite_properties"],
    [],
    decode.list({
      use name <- decode.field("name", decode.string)
      use value <- decode.field(
        "val",
        decode.one_of(decode.string, [
          decode.map(decode.int, int.to_string),
        ]),
      )
      decode.success(#(name, value))
    }),
  )
  list.key_find(properties, "measured_instantaneous")
  |> result.try(int.parse)
  |> result.map(fn(watts) {
    Some(Observation(
      source: "remo",
      id: "meter:" <> id,
      title: nickname <> ": " <> int.to_string(watts) <> " W now",
      detail: "",
      url: "",
      at: None,
      urgency: case watts > thresholds.watts_above {
        True -> Normal
        False -> Low
      },
      mode: State,
    ))
  })
  |> result.unwrap(None)
  |> decode.success
}

// --- Control -----------------------------------------------------------------
//
// Everything above only looks. What follows changes the house, so it is fenced:
// nothing can be operated unless the configuration names it. `appliances` and
// `signals` are allowlists of ids (an empty list allows nothing), and an air
// conditioner's temperature is held to a range, so a model that talks itself
// into 40°C is refused in code rather than trusted not to.

pub type Control {
  Control(
    appliances: List(String),
    signals: List(String),
    min_temp: Int,
    max_temp: Int,
  )
}

pub type Aircon {
  /// Turn it on with these settings. `None` keeps what the unit had.
  AirconOn(
    mode: Option(String),
    temperature: Option(Int),
    volume: Option(String),
  )
  AirconOff
}

fn post(
  token: String,
  path: String,
  form: List(#(String, String)),
) -> HttpRequest {
  HttpRequest(
    method: "POST",
    url: base <> path,
    headers: [
      #("authorization", "Bearer " <> token),
      #("content-type", "application/x-www-form-urlencoded"),
      #("user-agent", "glanty-connectors"),
    ],
    body: uri.query_to_string(form),
  )
}

fn allowed(
  id: String,
  list: List(String),
  what: String,
) -> Result(Nil, String) {
  use <- bool.guard(when: list.contains(list, id), return: Ok(Nil))
  Error(what <> " " <> id <> " is not allowed by the configuration")
}

/// Send one of the remote's learned signals (a light, a TV, a fan).
pub fn send_signal(
  token: String,
  control: Control,
  signal_id: String,
) -> Result(HttpRequest, String) {
  use _ <- result.try(allowed(signal_id, control.signals, "signal"))
  Ok(post(token, "/signals/" <> uri.percent_encode(signal_id) <> "/send", []))
}

const modes = ["cool", "warm", "dry", "blow", "auto"]

const volumes = ["auto", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10"]

/// Change an air conditioner. The temperature must be inside the configured
/// range, the mode and volume must be ones Remo knows.
pub fn set_aircon(
  token: String,
  control: Control,
  appliance_id: String,
  change: Aircon,
) -> Result(HttpRequest, String) {
  use _ <- result.try(allowed(appliance_id, control.appliances, "appliance"))
  let path =
    "/appliances/" <> uri.percent_encode(appliance_id) <> "/aircon_settings"
  case change {
    AirconOff -> Ok(post(token, path, [#("button", "power-off")]))
    AirconOn(mode, temperature, volume) -> {
      use mode_param <- result.try(member(mode, modes, "mode"))
      use volume_param <- result.try(member(volume, volumes, "air volume"))
      use temp_param <- result.try(case temperature {
        None -> Ok([])
        Some(t) ->
          case t >= control.min_temp && t <= control.max_temp {
            True -> Ok([#("temperature", int.to_string(t))])
            False ->
              Error(
                "temperature "
                <> int.to_string(t)
                <> " is outside the allowed "
                <> int.to_string(control.min_temp)
                <> "-"
                <> int.to_string(control.max_temp),
              )
          }
      })
      Ok(post(
        token,
        path,
        list.flatten([
          [#("button", "")],
          list.map(mode_param, fn(m) { #("operation_mode", m) }),
          temp_param,
          list.map(volume_param, fn(v) { #("air_volume", v) }),
        ]),
      ))
    }
  }
}

fn member(
  value: Option(String),
  allowed: List(String),
  what: String,
) -> Result(List(String), String) {
  case value {
    None -> Ok([])
    Some(v) ->
      case list.contains(allowed, v) {
        True -> Ok([v])
        False -> Error(what <> " must be one of " <> string.join(allowed, ", "))
      }
  }
}

/// Press a button on a Remo light appliance (`on`, `off`, `on-100`, ...).
pub fn light(
  token: String,
  control: Control,
  appliance_id: String,
  button: String,
) -> Result(HttpRequest, String) {
  use _ <- result.try(allowed(appliance_id, control.appliances, "appliance"))
  case button {
    "on"
    | "off"
    | "on-100"
    | "on-favorite"
    | "night"
    | "bright-up"
    | "bright-down" ->
      Ok(
        post(
          token,
          "/appliances/" <> uri.percent_encode(appliance_id) <> "/light",
          [#("button", button)],
        ),
      )
    _ ->
      Error(
        "button must be on, off, on-100, on-favorite, night, bright-up or bright-down",
      )
  }
}

/// What the model needs to choose a target: each appliance with its id, kind
/// and signals, marked with whether the configuration lets it be operated.
pub fn controls_request(token: String) -> HttpRequest {
  web.get(base <> "/appliances", [], token, [])
}

pub fn read_controls(
  response: glanty_llm.HttpResponse,
  control: Control,
) -> Result(String, String) {
  web.read(
    response,
    decode.list({
      use id <- decode.field("id", decode.string)
      use nickname <- decode.field("nickname", decode.string)
      use kind <- decode.field("type", decode.string)
      use signals <- decode.optional_field(
        "signals",
        [],
        decode.list({
          use id <- decode.field("id", decode.string)
          use name <- decode.field("name", decode.string)
          decode.success(#(id, name))
        }),
      )
      let usable = list.contains(control.appliances, id)
      let signal_lines =
        list.map(signals, fn(s) {
          "    signal "
          <> s.0
          <> " \""
          <> s.1
          <> "\""
          <> case list.contains(control.signals, s.0) {
            True -> " [allowed]"
            False -> ""
          }
        })
      decode.success(string.join(
        [
          "- "
            <> kind
            <> " \""
            <> nickname
            <> "\" id="
            <> id
            <> case usable {
            True -> " [allowed]"
            False -> ""
          },
          ..signal_lines
        ],
        "\n",
      ))
    }),
  )
  |> result.map(fn(lines) { string.join(lines, "\n") })
}
