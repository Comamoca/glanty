//// One wake-up of the watcher, from jobs to a decision.
////
//// The two halves of IO are passed in (`send` for HTTP, `read_file` for the
//// ledger), so a whole tick can be run from a test with canned answers. A job
//// that fails is a problem line, never an exception and never a reason to drop
//// the other jobs: Twitter being down must not hide the calendar.

import glanty_connectors.{
  type Job, type Observation, Fetch, ReadFile, Unreachable,
}
import glanty_connectors/config.{type Config}
import glanty_connectors/digest.{type Seen}
import glanty_llm.{type HttpRequest, type HttpResponse}
import gleam/list
import gleam/result

/// What one tick found.
pub type Collected {
  Collected(
    observations: List(Observation),
    problems: List(String),
    /// Every source a job was run for, and the ones among them that failed.
    /// A source with no observations that did not fail is simply quiet.
    attempted: List(String),
    failed: List(String),
  )
}

pub fn collect(
  jobs: List(Job),
  send: fn(HttpRequest) -> Result(HttpResponse, String),
  read_file: fn(String) -> Result(String, String),
) -> Collected {
  let results =
    list.map(jobs, fn(job) {
      case job {
        Fetch(poll) -> glanty_connectors.run(poll, send)
        ReadFile(source, path, read) ->
          read_file(path)
          |> result.map_error(fn(reason) { Unreachable(source, reason) })
          |> result.try(fn(text) {
            read(text)
            |> result.map_error(fn(reason) {
              glanty_connectors.Malformed(source, reason)
            })
          })
      }
    })
  let failed =
    list.filter_map(results, fn(r) {
      case r {
        Error(error) -> Ok(glanty_connectors.error_source(error))
        Ok(_) -> Error(Nil)
      }
    })
  Collected(
    observations: list.flat_map(results, fn(r) { result.unwrap(r, []) }),
    problems: list.filter_map(results, fn(r) {
      case r {
        Error(error) -> Ok(glanty_connectors.describe(error))
        Ok(_) -> Error(Nil)
      }
    }),
    attempted: list.unique(list.map(jobs, glanty_connectors.job_source)),
    failed: list.unique(failed),
  )
}

pub type Verdict {
  /// Nothing worth the model. `reason` is for the log.
  Held(reason: String)
  /// Run the model on `prompt`. `shown` are the observations the prompt
  /// contains: remember them once the run has succeeded, not before, so a run
  /// that crashes does not swallow the news.
  Woken(prompt: String, shown: List(Observation))
}

pub fn evaluate(
  config: Config,
  collected: Collected,
  seen: Seen,
  now: Int,
) -> Verdict {
  case
    digest.decide(digest.fresh(collected.observations, seen), config.quiet, now)
  {
    digest.Hold(reason) -> Held(reason)
    digest.Wake(observations) -> {
      let prompt = digest.brief(observations, now, config.budget)
      // Only what fit in the briefing counts as shown. The rest stays unseen
      // and is offered again on the next tick.
      let #(shown, _left) = digest.fit(observations, now, config.budget)
      Woken(prompt: prompt, shown: shown)
    }
  }
}
