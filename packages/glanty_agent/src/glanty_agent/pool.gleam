//// The turns in flight, each in a process of its own.
////
//// The serving loop only reads input and hands it out; every turn it starts
//// runs here, beside the others. A pool holds at most `limit` turns. Starting
//// one more waits until one ends, so a burst of input slows the loop down
//// rather than being dropped.
////
//// A turn is two processes. The worker does the work. Its shell starts it,
//// unlinked, waits for it to end, and reports a crash through `crashed`, so
//// the conversation hears about it at once and no other turn notices. The
//// loop monitors only the shell, which ends normally whatever the worker did.
//// A shell that does not end normally means `crashed` itself failed, which is
//// a broken frontend rather than a broken turn, and the loop calls `crashed`
//// again from its own process, where the failure is the loop's.
////
//// On JavaScript there are no processes, and a turn runs where it is started.

@target(erlang)
import gleam/dict.{type Dict}
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/list
@target(erlang)
import gleam/string

@target(erlang)
pub opaque type Pool {
  Pool(limit: Int, running: Dict(process.Monitor, String))
}

@target(javascript)
pub opaque type Pool {
  Pool
}

@target(erlang)
/// A pool that runs at most `limit` turns at once. A limit below one is one.
pub fn new(limit: Int) -> Pool {
  Pool(
    limit: case limit < 1 {
      True -> 1
      False -> limit
    },
    running: dict.new(),
  )
}

@target(javascript)
pub fn new(_limit: Int) -> Pool {
  Pool
}

@target(erlang)
/// Run `work` as a turn of `conversation`, once fewer than the limit are
/// running. `crashed` is told why if the work dies.
pub fn start(
  pool: Pool,
  conversation: String,
  crashed: fn(String) -> Nil,
  work: fn() -> Nil,
) -> Pool {
  let pool = below_limit(pool)
  let shell =
    process.spawn(fn() {
      process.trap_exits(True)
      let worker = process.spawn(work)
      shelter(worker, crashed)
    })
  Pool(
    ..pool,
    running: dict.insert(pool.running, process.monitor(shell), conversation),
  )
}

@target(erlang)
/// Wait for the worker to end, and say so if it failed. The shell traps exits,
/// so a failed worker is a message here rather than the shell's own death; an
/// exit from anyone else is the loop going, and the worker goes with it.
fn shelter(worker: process.Pid, crashed: fn(String) -> Nil) -> Nil {
  let exit =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })
    |> process.selector_receive_forever
  case exit {
    process.ExitMessage(pid:, reason:) if pid == worker ->
      case reason {
        process.Normal -> Nil
        _ -> crashed(describe(reason))
      }
    process.ExitMessage(..) -> process.kill(worker)
  }
}

@target(javascript)
pub fn start(
  pool: Pool,
  _conversation: String,
  _crashed: fn(String) -> Nil,
  work: fn() -> Nil,
) -> Pool {
  work()
  pool
}

@target(erlang)
/// Forget the turns that have ended, without waiting for any.
pub fn reap(pool: Pool) -> Pool {
  case ended(pool, 0) {
    Ok(pool) -> reap(pool)
    Error(Nil) -> pool
  }
}

@target(javascript)
pub fn reap(pool: Pool) -> Pool {
  pool
}

@target(erlang)
/// Wait up to `timeout` milliseconds for a turn to end.
pub fn wait(pool: Pool, timeout: Int) -> Pool {
  case ended(pool, timeout) {
    Ok(pool) -> reap(pool)
    Error(Nil) -> pool
  }
}

@target(javascript)
pub fn wait(pool: Pool, _timeout: Int) -> Pool {
  pool
}

@target(erlang)
/// Wait for every turn to end.
pub fn drain(pool: Pool) -> Pool {
  case dict.size(pool.running) {
    0 -> pool
    _ -> drain(wait(pool, 1000))
  }
}

@target(javascript)
pub fn drain(pool: Pool) -> Pool {
  pool
}

@target(erlang)
/// How many turns are running.
pub fn running(pool: Pool) -> Int {
  dict.size(pool.running)
}

@target(javascript)
pub fn running(_pool: Pool) -> Int {
  0
}

@target(erlang)
/// How many turns of `conversation` are running.
pub fn running_in(pool: Pool, conversation: String) -> Int {
  dict.values(pool.running)
  |> list.count(fn(running) { running == conversation })
}

@target(javascript)
pub fn running_in(_pool: Pool, _conversation: String) -> Int {
  0
}

@target(erlang)
fn below_limit(pool: Pool) -> Pool {
  let pool = reap(pool)
  case dict.size(pool.running) < pool.limit {
    True -> pool
    False -> below_limit(wait(pool, 1000))
  }
}

@target(erlang)
/// Take one ended turn off the pool, waiting up to `timeout` for it.
fn ended(pool: Pool, timeout: Int) -> Result(Pool, Nil) {
  let selector =
    process.new_selector()
    |> process.select_monitors(fn(down) { down })
  case process.selector_receive(selector, timeout) {
    Error(Nil) -> Error(Nil)
    Ok(process.PortDown(..)) -> Ok(pool)
    Ok(process.ProcessDown(monitor:, ..)) ->
      case dict.get(pool.running, monitor) {
        // Not a turn: some other monitor this process holds. Nothing here
        // owns it, and it is not a turn ending.
        Error(Nil) -> Ok(pool)
        Ok(_) -> Ok(Pool(..pool, running: dict.delete(pool.running, monitor)))
      }
  }
}

@target(erlang)
fn describe(reason: process.ExitReason) -> String {
  case reason {
    process.Normal -> "normal"
    process.Killed -> "killed"
    process.Abnormal(reason) -> string.inspect(reason)
  }
}

@target(erlang)
/// Wait until another turn may start.
pub fn ready(pool: Pool) -> Pool {
  below_limit(pool)
}

@target(javascript)
pub fn ready(pool: Pool) -> Pool {
  pool
}
