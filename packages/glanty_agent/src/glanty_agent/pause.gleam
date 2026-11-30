//// Waiting for a moment.
////
//// A polling frontend has to pace itself. The driver in `glanty_agent/serve` is
//// synchronous and asks for input again the instant a read returns, so an
//// endpoint that answers an empty long poll immediately — a proxy, a stub, a
//// bot whose webhook is still set — would be polled as fast as the process can
//// manage. Blocking is the only way to slow that down from inside a
//// synchronous loop.
////
//// This is the only place in the package that waits, kept in its own module so
//// the reason is written down once rather than at each call.

/// Block the current process for this many milliseconds.
@external(erlang, "glanty_agent_ffi", "pause")
@external(javascript, "./ffi.mjs", "pause")
pub fn milliseconds(count: Int) -> Nil
