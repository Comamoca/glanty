//// The resident process, as a supervision tree:
////
////     glanty (one_for_one, at most 5 restarts in 60 s)
////      ├─ telemetry       /metrics and the vm_stats log
////      ├─ task server     (one_for_all, `glanty_agent/task_server`)
////      │   ├─ keepers     task conversations' keepers, started on demand
////      │   └─ listener    the socket the launcher hands runs to
////      ├─ bot             the Telegram serving loop
////      └─ bots            (one_for_one) the extra bots `GLANTY_TELEGRAM_BOTS` lists
////          └─ bot <name>  a serving loop each, restarted after a pause
////
//// A child that stops is started again; the bot is restarted whether it
//// crashed or returned (a configuration it cannot start from, input that
//// keeps failing). The extra bots have a supervisor of their own, so one that
//// keeps stopping uses up their restarts and not the main bot's. Turns, tools and the bot's own conversations' keepers are
//// linked to the bot and are not supervised: a turn is a piece of work, and
//// starting it again would do the work twice.
////
//// When a supervisor runs out of restarts the tree stops, and so does the VM,
//// with a status that tells systemd to start it again: the last resort is the
//// one there was before the tree.
////
//// Erlang only.

@target(erlang)
import glanty_agent/frontend/telegram
@target(erlang)
import glanty_agent/task_server
@target(erlang)
import glanty_agent/telemetry
@target(erlang)
import gleam/erlang/process
@target(erlang)
import gleam/int
@target(erlang)
import gleam/io
@target(erlang)
import gleam/list
@target(erlang)
import gleam/otp/actor
@target(erlang)
import gleam/otp/static_supervisor
@target(erlang)
import gleam/otp/supervision
@target(erlang)
import gleam/string

@target(erlang)
/// Start the tree and return when it has stopped. The caller then ends the
/// VM (`glanty-telegram` runs `halt(1)` after this).
pub fn main() -> Nil {
  // The tree is linked to this process. Trapping its exit turns the tree's
  // end into a message here, rather than an exit that would kill this process
  // and leave the VM running with nothing in it.
  process.trap_exits(True)
  case start(process.new_name("glanty_task_keepers")) {
    Error(reason) ->
      io.println_error(
        "glanty: the supervision tree did not start: " <> string.inspect(reason),
      )
    Ok(started) -> wait(started.pid)
  }
}

@target(erlang)
/// Start the tree under the caller.
pub fn start(
  keepers: task_server.Keepers,
) -> actor.StartResult(static_supervisor.Supervisor) {
  let tree =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.restart_tolerance(intensity: 5, period: 60)
    |> static_supervisor.add(telemetry_child())
  let tree = case task_server.enabled() {
    True -> static_supervisor.add(tree, task_server.supervised(keepers))
    False -> tree
  }
  let tree = static_supervisor.add(tree, bot_child())
  let tree = case telegram.bots_from_environment() {
    Ok([]) -> tree
    Ok(bots) -> static_supervisor.add(tree, bots_child(bots))
    // The main bot does not depend on the extra ones, so a list that cannot be
    // read costs only them.
    Error(reason) -> {
      io.println_error("glanty: no extra bots: " <> reason)
      tree
    }
  }
  static_supervisor.start(tree)
}

@target(erlang)
/// How long an extra bot that stopped waits before its supervisor starts it
/// again. A bot whose token was revoked stops after a few failed polls; without
/// the pause it would use up its supervisor's restarts within a minute, and
/// that supervisor stopping counts against the root.
const extra_restart_pause = 15_000

@target(erlang)
fn bots_child(
  bots: List(telegram.Bot),
) -> supervision.ChildSpecification(static_supervisor.Supervisor) {
  let tree =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.restart_tolerance(intensity: 5, period: 60)
  bots
  |> list.fold(tree, fn(tree, bot) {
    static_supervisor.add(tree, extra_bot_child(bot))
  })
  |> static_supervisor.supervised
}

@target(erlang)
fn extra_bot_child(bot: telegram.Bot) -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() {
    let pid =
      process.spawn(fn() {
        telemetry.set_label("bot " <> bot.name)
        telegram.serve_extra(bot)
        io.println_error(
          "glanty: bot "
          <> bot.name
          <> " stopped; starting it again in "
          <> int.to_string(extra_restart_pause / 1000)
          <> " s",
        )
        process.sleep(extra_restart_pause)
      })
    Ok(actor.Started(pid:, data: Nil))
  })
}

@target(erlang)
/// The `/metrics` endpoint and the `vm_stats` ticker, linked to a process that
/// does nothing else. The bot asks for both too when it starts; with these
/// already running, it gets them as they are.
fn telemetry_child() -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() {
    let ready = process.new_subject()
    let pid =
      process.spawn(fn() {
        telemetry.set_label("telemetry")
        telemetry.serve_from_environment()
        telemetry.report_from_environment()
        process.send(ready, Nil)
        process.sleep_forever()
      })
    case process.receive(ready, 5000) {
      Ok(Nil) -> Ok(actor.Started(pid:, data: Nil))
      Error(Nil) -> Error(actor.InitTimeout)
    }
  })
}

@target(erlang)
fn bot_child() -> supervision.ChildSpecification(Nil) {
  supervision.worker(fn() {
    let pid =
      process.spawn(fn() {
        telemetry.set_label("bot")
        telegram.main()
      })
    Ok(actor.Started(pid:, data: Nil))
  })
}

@target(erlang)
fn wait(tree: process.Pid) -> Nil {
  let exit =
    process.new_selector()
    |> process.select_trapped_exits(fn(exit) { exit })
    |> process.selector_receive_forever
  case exit.pid == tree {
    True ->
      io.println_error(
        "glanty: the supervision tree stopped: " <> string.inspect(exit.reason),
      )
    False -> wait(tree)
  }
}
