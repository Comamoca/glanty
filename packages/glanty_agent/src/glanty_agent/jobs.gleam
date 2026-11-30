//// The life of a tool call that runs in the background, as a pure state
//// machine.
////
//// When the model asks for tools, every call is launched at once and the turn
//// waits for the results one call at a time, in the order the model listed
//// them, because that is the order `glanty/runtime` records them in. Results
//// arrive in whatever order the work finishes, and the user is told about each
//// one as it arrives. A call whose result does not arrive within the wait is
//// detached: the model is told it is still running, the turn ends, and the
//// result joins the conversation later as a turn of its own.
////
//// Several turns can be in flight at once, one per process, so every job is
//// filed under the turn that launched it and each turn has its own waiter.
////
//// One job moves through these phases:
////
//// ```text
//// launch -> Running --finished--> Arrived --claimed--> (removed)
////              |                     |
////              | wait expired        | turn ended unclaimed
////              v                     v
////           Detached --finished--> Late --taken--> (removed)
//// ```
////
//// The state holds no processes and no timers. `glanty_agent/background` runs
//// it inside a process and performs the effects it asks for, which keeps every
//// ordering rule here, where it can be tested without a clock.

import glanty/core
import gleam/dict.{type Dict}
import gleam/list

pub type Outcome =
  Result(String, core.ToolFailure)

pub type Phase {
  /// Launched; nothing has come back yet.
  Running
  /// Back while the turn can still use it. `announced` is whether the user has
  /// been told; the model has not been given it yet.
  Arrived(outcome: Outcome, announced: Bool)
  /// The model was told the call is still running and has moved on.
  Detached
  /// Back after the turn that asked for it ended, waiting to join the
  /// conversation.
  Late(outcome: Outcome, announced: Bool)
}

/// One launched call. `turn` is the turn that asked for it, numbered by the
/// caller; `origin` is whatever the caller needs to find the conversation
/// again when the result is late; `unclaimed` counts the times the turn will
/// still ask for this result, which is more than one when the model repeated
/// a call id.
pub type Job(origin) {
  Job(
    key: Int,
    turn: Int,
    call: core.ToolCall,
    origin: origin,
    phase: Phase,
    unclaimed: Int,
  )
}

/// What the one waiting tool call is told.
pub type Answer {
  /// Show this result to the user. `yours` is whether it is the result the
  /// waiter asked for, which ends its wait.
  Landed(call: core.ToolCall, outcome: Outcome, yours: Bool)
  /// The waiter's result, which the user has already been shown.
  Ready(outcome: Outcome)
  /// The wait is over and the call is still running.
  StillRunning
  /// No call of this turn matches: the caller has to run it itself.
  NotLaunched
}

/// What the state asks its runner to do.
pub type Effect(waiter) {
  /// Start the work for this job.
  Spawn(key: Int)
  /// Send an answer to a waiter.
  Tell(waiter: waiter, answer: Answer)
  /// Call `expired` with this key once the wait is over.
  Expire(key: Int)
}

/// Every job of every turn in flight. Turns are independent: one turn's
/// results are only ever shown to that turn's waiter, and ending one turn
/// leaves the others' jobs alone.
pub opaque type Registry(origin, waiter) {
  Registry(
    next: Int,
    jobs: List(Job(origin)),
    /// Keys of results that arrived while their turn was not waiting, oldest
    /// first. Each is shown to its own turn's next waiter before anything
    /// else, so the user sees results in the order they arrived.
    unshown: List(Int),
    /// For each turn blocked on a tool call: the job it waits for, and how to
    /// reach it.
    waiters: Dict(Int, #(Int, waiter)),
  )
}

pub fn new() -> Registry(origin, waiter) {
  Registry(next: 1, jobs: [], unshown: [], waiters: dict.new())
}

/// Start a call for `turn`, unless that turn already started one with the
/// same id: a repeated id is the same call, so it is run once and its result
/// is handed out once per time it is asked for.
pub fn launch(
  registry: Registry(origin, waiter),
  turn: Int,
  call: core.ToolCall,
  origin: origin,
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  case find(registry, turn, fn(job) { job.call.id == call.id }) {
    Ok(job) -> #(
      replace(registry, Job(..job, unclaimed: job.unclaimed + 1)),
      [],
    )
    Error(Nil) -> {
      let job =
        Job(
          key: registry.next,
          turn: turn,
          call: call,
          origin: origin,
          phase: Running,
          unclaimed: 1,
        )
      #(
        Registry(
          ..registry,
          next: registry.next + 1,
          jobs: list.append(registry.jobs, [job]),
        ),
        [Spawn(job.key)],
      )
    }
  }
}

/// A tool call of `turn` wants its result. It is matched by name and
/// arguments, because that is all a tool implementation is given, and the
/// first unclaimed match wins, which is the order the runtime asks in.
pub fn claim(
  registry: Registry(origin, waiter),
  turn: Int,
  name: String,
  arguments: String,
  waiter: waiter,
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  let matching =
    find(registry, turn, fn(job) {
      job.unclaimed > 0
      && job.call.name == name
      && job.call.arguments == arguments
    })
  case matching {
    Error(Nil) -> #(registry, [Tell(waiter, NotLaunched)])
    Ok(job) -> {
      let registry = replace(registry, Job(..job, unclaimed: job.unclaimed - 1))
      let #(registry, shown) = show_unshown(registry, turn, waiter, job.key)
      // The job was found a moment ago and showing results does not remove
      // one.
      let assert Ok(job) = by_key(registry, job.key)
        as "a job being claimed is not in the registry"
      claimed_phase(registry, turn, waiter, job, shown)
    }
  }
}

fn claimed_phase(
  registry: Registry(origin, waiter),
  turn: Int,
  waiter: waiter,
  job: Job(origin),
  shown: List(Effect(waiter)),
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  case job.phase {
    Running -> #(
      Registry(
        ..registry,
        waiters: dict.insert(registry.waiters, turn, #(job.key, waiter)),
      ),
      list.append(shown, [Expire(job.key)]),
    )
    Detached -> #(registry, list.append(shown, [Tell(waiter, StillRunning)]))
    Arrived(outcome, _) -> {
      let mine_was_shown =
        list.any(shown, fn(effect) {
          case effect {
            Tell(_, Landed(yours: True, ..)) -> True
            _ -> False
          }
        })
      let tell = case mine_was_shown {
        True -> []
        False -> [Tell(waiter, Ready(outcome))]
      }
      #(settle(registry, job), list.append(shown, tell))
    }
    // A late job belongs to a turn that has ended, and `find` only looks
    // at the one asking.
    Late(..) -> #(registry, [Tell(waiter, NotLaunched)])
  }
}

/// The work for a job came back.
pub fn finished(
  registry: Registry(origin, waiter),
  key: Int,
  outcome: Outcome,
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  case by_key(registry, key) {
    Error(Nil) -> #(registry, [])
    Ok(job) ->
      case job.phase, dict.get(registry.waiters, job.turn) {
        Running, Ok(#(waiting, waiter)) -> {
          let yours = waiting == key
          let job = Job(..job, phase: Arrived(outcome, True))
          let registry = case yours {
            True ->
              settle(
                Registry(
                  ..registry,
                  waiters: dict.delete(registry.waiters, job.turn),
                ),
                job,
              )
            False -> replace(registry, job)
          }
          #(registry, [Tell(waiter, Landed(job.call, outcome, yours))])
        }
        Running, Error(Nil) -> #(
          Registry(
            ..replace(registry, Job(..job, phase: Arrived(outcome, False))),
            unshown: list.append(registry.unshown, [key]),
          ),
          [],
        )
        Detached, _ -> #(
          replace(registry, Job(..job, phase: Late(outcome, False))),
          [],
        )
        // A second report for the same job, such as a monitor that fired
        // after the result: the first one counted.
        Arrived(..), _ | Late(..), _ -> #(registry, [])
      }
  }
}

/// The wait for `key` is over. If it is still what its turn is waiting on,
/// the call is detached and the turn moves on without it.
pub fn expired(
  registry: Registry(origin, waiter),
  key: Int,
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  case by_key(registry, key) {
    Ok(Job(phase: Running, turn:, ..) as job) ->
      case dict.get(registry.waiters, turn) {
        Ok(#(waiting, waiter)) if waiting == key -> #(
          Registry(
            ..replace(registry, Job(..job, phase: Detached)),
            waiters: dict.delete(registry.waiters, turn),
          ),
          [Tell(waiter, StillRunning)],
        )
        _ -> #(registry, [])
      }
    _ -> #(registry, [])
  }
}

/// `turn` is over. Whatever it did not collect will join the conversation
/// later: a call still running is detached, and a result nobody claimed
/// becomes late. Every other turn's jobs are left as they are.
pub fn end_turn(
  registry: Registry(origin, waiter),
  turn: Int,
) -> Registry(origin, waiter) {
  let jobs =
    list.map(registry.jobs, fn(job) {
      case job.turn == turn, job.phase {
        True, Running -> Job(..job, phase: Detached)
        True, Arrived(outcome, announced) ->
          Job(..job, phase: Late(outcome, announced))
        _, _ -> job
      }
    })
  let registry = Registry(..registry, jobs: jobs)
  Registry(
    ..registry,
    unshown: list.filter(registry.unshown, fn(key) {
      !belongs(registry, key, turn)
    }),
    waiters: dict.delete(registry.waiters, turn),
  )
}

/// Take every late result, oldest first.
pub fn take_late(
  registry: Registry(origin, waiter),
) -> #(Registry(origin, waiter), List(Job(origin))) {
  let #(late, kept) =
    list.partition(registry.jobs, fn(job) {
      case job.phase {
        Late(..) -> True
        _ -> False
      }
    })
  #(Registry(..registry, jobs: kept), late)
}

/// How many results have still to join the conversation, counting the ones
/// whose work is still running.
pub fn outstanding(registry: Registry(origin, waiter)) -> Int {
  list.count(registry.jobs, fn(job) {
    case job.phase {
      Detached | Late(..) -> True
      Running | Arrived(..) -> False
    }
  })
}

/// Show the waiter every result of its own turn that arrived while it was not
/// waiting. Other turns' results stay queued for their own waiters.
fn show_unshown(
  registry: Registry(origin, waiter),
  turn: Int,
  waiter: waiter,
  claimed: Int,
) -> #(Registry(origin, waiter), List(Effect(waiter))) {
  let #(mine, others) =
    list.partition(registry.unshown, fn(key) { belongs(registry, key, turn) })
  let #(registry, effects) =
    list.fold(mine, #(registry, []), fn(state, key) {
      let #(registry, effects) = state
      case by_key(registry, key) {
        Ok(Job(phase: Arrived(outcome, False), ..) as job) -> #(
          replace(registry, Job(..job, phase: Arrived(outcome, True))),
          [Tell(waiter, Landed(job.call, outcome, key == claimed)), ..effects],
        )
        _ -> state
      }
    })
  #(Registry(..registry, unshown: others), list.reverse(effects))
}

fn belongs(registry: Registry(origin, waiter), key: Int, turn: Int) -> Bool {
  case by_key(registry, key) {
    Ok(job) -> job.turn == turn
    Error(Nil) -> False
  }
}

/// A result has been handed to the model; once every claim on it is served
/// there is nothing left to do with it.
fn settle(
  registry: Registry(origin, waiter),
  job: Job(origin),
) -> Registry(origin, waiter) {
  case job.unclaimed {
    0 ->
      Registry(
        ..registry,
        jobs: list.filter(registry.jobs, fn(other) { other.key != job.key }),
      )
    _ -> replace(registry, job)
  }
}

fn find(
  registry: Registry(origin, waiter),
  turn: Int,
  matches: fn(Job(origin)) -> Bool,
) -> Result(Job(origin), Nil) {
  list.find(registry.jobs, fn(job) { job.turn == turn && matches(job) })
}

fn by_key(
  registry: Registry(origin, waiter),
  key: Int,
) -> Result(Job(origin), Nil) {
  list.find(registry.jobs, fn(job) { job.key == key })
}

fn replace(
  registry: Registry(origin, waiter),
  job: Job(origin),
) -> Registry(origin, waiter) {
  Registry(
    ..registry,
    jobs: list.map(registry.jobs, fn(other) {
      case other.key == job.key {
        True -> job
        False -> other
      }
    }),
  )
}
