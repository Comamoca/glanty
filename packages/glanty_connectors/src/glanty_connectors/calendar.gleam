//// Google Calendar: what the next day holds.
////
//// This is a `State`: the schedule is true until it changes, so it is shown
//// every time something else wakes the model and never "used up". Only an
//// event that is about to start is urgent enough to wake it by itself.

import glanty_connectors.{
  type Observation, type Poll, High, Low, Normal, Observation, Poll, State,
}
import glanty_connectors/time
import glanty_connectors/web
import glanty_llm
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/uri

/// Events from `now` to `now + hours`, recurring ones expanded and in order.
pub fn poll(token: String, calendar_id: String, now: Int, hours: Int) -> Poll {
  Poll(
    source: "calendar",
    request: web.get(
      "https://www.googleapis.com/calendar/v3/calendars/"
        <> uri.percent_encode(calendar_id)
        <> "/events",
      [
        #("timeMin", time.format(now)),
        #("timeMax", time.format(now + hours * 3600)),
        #("singleEvents", "true"),
        #("orderBy", "startTime"),
        #("maxResults", "50"),
      ],
      token,
      [],
    ),
    read: reader(now),
  )
}

/// Read an answer to this request without sending it, for a host that got the
/// same JSON some other way (the `gws` CLI prints the API's body as it is).
pub fn reader(
  now: Int,
) -> fn(glanty_llm.HttpResponse) -> Result(List(Observation), String) {
  fn(response) { web.read(response, events(now)) }
}

fn events(now: Int) -> decode.Decoder(List(Observation)) {
  use items <- decode.field("items", decode.list(event(now)))
  decode.success(option.values(items))
}

fn event(now: Int) -> decode.Decoder(Option(Observation)) {
  use id <- decode.field("id", decode.string)
  use status <- decode.optional_field("status", "confirmed", decode.string)
  use title <- decode.optional_field("summary", "(no title)", decode.string)
  use place <- decode.optional_field("location", "", decode.string)
  use link <- decode.optional_field("htmlLink", "", decode.string)
  use start <- decode.field("start", when())
  case status, start {
    "cancelled", _ -> decode.success(None)
    _, None -> decode.success(None)
    _, Some(at) ->
      decode.success(
        Some(Observation(
          source: "calendar",
          id: id <> "@" <> time.format(at),
          title: title,
          detail: web.clip(web.one_line(place), 80),
          url: link,
          at: Some(at),
          urgency: urgency(time.minutes_until(at, now)),
          mode: State,
        )),
      )
  }
}

fn when() -> decode.Decoder(Option(Int)) {
  use date_time <- decode.optional_field("dateTime", "", decode.string)
  use date <- decode.optional_field("date", "", decode.string)
  let text = case date_time {
    "" -> date
    other -> other
  }
  decode.success(option.from_result(time.parse(text)))
}

/// Starting within two hours is urgent; within a day, worth mentioning.
pub fn urgency(minutes_until: Int) -> glanty_connectors.Urgency {
  case minutes_until {
    m if m < -30 -> Low
    m if m <= 120 -> High
    m if m <= 24 * 60 -> Normal
    _ -> Low
  }
}
