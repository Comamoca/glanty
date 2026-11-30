//// Keeping a busy indicator alive while the agent is blocked.
////
//// Some platforms show "working on it" with something that expires on its own:
//// Telegram's `sendChatAction` lasts at most five seconds and has to be sent
//// again. That is awkward here, because the agent spends most of a turn inside
//// a blocking model call, and the process that would refresh the indicator is
//// the one that is blocked.
////
//// So the refreshing moves off that process. `start` hands a request to
//// something that repeats it until `stop` is called, and `stop` returns only
//// once the repeating has actually finished — a refresh that landed after the
//// answer would leave the indicator on with nothing behind it.
////
//// Each process repeats at most one request, and the repeating belongs to the
//// process that started it. The driver runs every turn in a process of its
//// own, so two turns of one chat each keep the indicator alive, and it stops
//// only when the last of them has answered. A turn that crashes takes its
//// repeating with it.

import glanty_llm.{type HttpRequest}
@target(javascript)
import glanty_llm/host
@target(javascript)
import gleam/result

@target(erlang)
/// Begin repeating `request` every `every` milliseconds, or do nothing if it is
/// already being repeated.
///
/// The first send happens immediately, so the indicator appears as soon as the
/// agent starts working rather than one interval later.
pub fn start(request: HttpRequest, every: Int) -> Nil {
  start_raw(
    request.method,
    request.url,
    glanty_llm.header_lines(request),
    request.body,
    every,
  )
}

@target(erlang)
/// Stop repeating, and wait for the repeating to have stopped.
pub fn stop() -> Nil {
  stop_raw()
}

@target(erlang)
/// Whether this target can refresh the indicator on its own.
///
/// Callers do not need this to be correct — `start` and `stop` work on both
/// targets — but a frontend may want to say so in its log.
pub fn repeats() -> Bool {
  True
}

@target(erlang)
@external(erlang, "glanty_agent_ffi", "start_typing")
fn start_raw(
  method: String,
  url: String,
  headers: String,
  body: String,
  every: Int,
) -> Nil

@target(erlang)
@external(erlang, "glanty_agent_ffi", "stop_typing")
fn stop_raw() -> Nil

@target(javascript)
/// Send the request once.
///
/// Node's synchronous driver owns the only thread: while it waits for a model,
/// no timer can fire and nothing can send a refresh. One send is all this
/// target can manage, so a long wait lets the indicator lapse. The promise
/// driver in `glanty_llm/async` does not have this problem, but it runs its own
/// loop and does not come through here.
pub fn start(request: HttpRequest, _every: Int) -> Nil {
  // A refresh that failed is only a lapsed indicator.
  let _sent = result.is_ok(host.send(request))
  Nil
}

@target(javascript)
/// Nothing is repeating, so there is nothing to wait for.
pub fn stop() -> Nil {
  Nil
}

@target(javascript)
pub fn repeats() -> Bool {
  False
}
