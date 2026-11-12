@target(erlang)
import glanty/core
import glanty_agent/settings.{Task}
@target(erlang)
import glanty_agent/task
@target(erlang)
import gleam/option.{None, Some}

@target(erlang)
pub fn no_task_name_means_no_task_mode_test() {
  assert settings.task_of("", "", "") == None
  assert settings.task_of("  ", "1", "always") == None
}

@target(erlang)
pub fn a_task_remembers_a_conversation_named_after_it_test() {
  assert settings.task_of("morning", "", "")
    == Some(Task("morning", settings.Remembered("morning"), settings.Never))
}

@target(erlang)
pub fn ephemeral_forgets_between_runs_test() {
  assert settings.task_of("morning", "1", "failure")
    == Some(Task("morning", settings.Ephemeral, settings.OnFailure))
}

@target(erlang)
pub fn an_unknown_notify_word_stays_quiet_test() {
  assert settings.notify_of("alwys") == settings.Never
  assert settings.notify_of(" Result ") == settings.OnResult
  assert settings.notify_of("always") == settings.OnEither
}

@target(erlang)
pub fn problems_make_a_run_fail_even_with_an_answer_test() {
  assert task.outcome_of("partial", ["model failed"])
    == task.Failed("model failed")
}

@target(erlang)
pub fn an_empty_answer_is_a_failure_test() {
  assert task.outcome_of("  \n", [])
    == task.Failed("the model returned no answer")
  assert task.outcome_of("done", []) == task.Answered("done")
}

@target(erlang)
pub fn the_exit_status_follows_the_outcome_test() {
  assert task.exit_status(task.Answered("ok")) == 0
  assert task.exit_status(task.Failed("no")) == 1
}

@target(erlang)
pub fn notification_follows_the_setting_test() {
  let ok = task.Answered("ok")
  let bad = task.Failed("no")
  assert task.should_notify(settings.Never, ok) == False
  assert task.should_notify(settings.Never, bad) == False
  assert task.should_notify(settings.OnFailure, ok) == False
  assert task.should_notify(settings.OnFailure, bad) == True
  assert task.should_notify(settings.OnResult, ok) == True
  assert task.should_notify(settings.OnResult, bad) == False
  assert task.should_notify(settings.OnEither, ok) == True
  assert task.should_notify(settings.OnEither, bad) == True
}

@target(erlang)
pub fn messages_name_the_task_test() {
  let job = Task("morning", settings.Ephemeral, settings.OnEither)
  assert task.message_for(job, task.Answered("sunny\n")) == "[morning] sunny"
  assert task.message_for(job, task.Failed("boom")) == "[morning] failed: boom"
}

@target(erlang)
pub fn the_ephemeral_store_keeps_nothing_test() {
  let store = task.ephemeral_store()
  let session = core.Session([core.UserMessage("hi")], [])
  assert store.save(session) == Ok(Nil)
  assert store.load() == Ok(core.Session([], []))
}

@target(erlang)
pub fn an_answer_of_exactly_nothing_is_a_quiet_success_test() {
  assert task.outcome_of(" NOTHING\n", []) == task.NothingToReport
  assert task.outcome_of("Nothing much happened", [])
    == task.Answered("Nothing much happened")
  assert task.exit_status(task.NothingToReport) == 0
}

@target(erlang)
pub fn nothing_to_report_is_never_announced_test() {
  assert !task.should_notify(settings.OnEither, task.NothingToReport)
  assert !task.should_notify(settings.OnResult, task.NothingToReport)
}
