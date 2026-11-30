//// One-off background work on the Erlang runtime.

import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/string

/// A running task. Its result is received by the process that called `spawn`.
/// A task's result may be consumed only once, by `await` or `poll`.
pub opaque type Task(a) {
  Task(pid: process.Pid, reply: process.Subject(a), monitor: process.Monitor)
}

pub type TaskError {
  /// `cancel` stopped the BEAM process before it returned a result.
  Cancelled
  /// `await` reached its deadline and stopped the BEAM process.
  TimedOut
  /// The work crashed or exited without returning a result.
  Crashed(reason: String)
}

/// Start `work` in an unlinked BEAM process and return immediately.
pub fn spawn(work: fn() -> a) -> Task(a) {
  let reply = process.new_subject()
  let pid = process.spawn_unlinked(fn() { process.send(reply, work()) })
  Task(pid: pid, reply: reply, monitor: process.monitor(pid))
}

/// Wait up to `timeout` milliseconds for a result. A timeout stops the task.
/// Only the process that called `spawn` can receive the result.
pub fn await(task: Task(a), timeout timeout: Int) -> Result(a, TaskError) {
  case receive_result(task, timeout) {
    Some(result) -> {
      process.demonitor_process(task.monitor)
      result
    }
    None -> {
      cancel(task)
      process.demonitor_process(task.monitor)
      Error(TimedOut)
    }
  }
}

/// Check once without waiting or stopping the task. `None` means it is still
/// running; `Some` contains the one result, which must not be awaited again.
pub fn poll(task: Task(a)) -> Option(Result(a, TaskError)) {
  case receive_result(task, 0) {
    Some(result) -> {
      process.demonitor_process(task.monitor)
      Some(result)
    }
    None -> None
  }
}

/// Stop the BEAM process. A later `await` reports `Cancelled` if no result was
/// already sent. Side effects performed by the task cannot be undone.
pub fn cancel(task: Task(a)) -> Nil {
  process.kill(task.pid)
}

fn receive_result(task: Task(a), timeout: Int) -> Option(Result(a, TaskError)) {
  let selector =
    process.new_selector()
    |> process.select_map(task.reply, fn(value) { Ok(value) })
    |> process.select_specific_monitor(task.monitor, fn(down) {
      Error(down_error(down))
    })
  case process.selector_receive(selector, timeout) {
    Ok(outcome) -> Some(outcome)
    Error(Nil) -> None
  }
}

fn down_error(down: process.Down) -> TaskError {
  case down {
    process.ProcessDown(reason:, ..) ->
      case reason {
        process.Killed -> Cancelled
        process.Normal -> Crashed("task exited without a result")
        process.Abnormal(reason) -> Crashed(string.inspect(reason))
      }
    process.PortDown(..) -> Crashed("task port exited")
  }
}
