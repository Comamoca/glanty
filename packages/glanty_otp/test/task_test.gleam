import glanty_otp/task
import gleam/erlang/process

pub fn timeout_stops_the_task_test() {
  let work =
    task.spawn(fn() {
      process.sleep(5000)
      1
    })
  assert task.await(work, timeout: 10) == Error(task.TimedOut)
}

pub fn cancellation_is_reported_test() {
  let work =
    task.spawn(fn() {
      process.sleep(5000)
      1
    })
  task.cancel(work)
  assert task.await(work, timeout: 1000) == Error(task.Cancelled)
}
