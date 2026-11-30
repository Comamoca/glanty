//// The driver that gives a served run a process tree.
////
//// `serve` performs a run through `Engine.driver`, and the default one performs
//// it where it stands: the model call, every tool and every delegated child run
//// inside the turn's own process. That is enough until something hangs or
//// panics, because then it is the whole turn that hangs or dies with it.
////
//// `driver` here hands the run to `glanty_otp` instead, which buys three
//// things the synchronous driver cannot offer:
////
//// - **A deadline per request.** A transport that never answers, or a tool that
////   loops, is abandoned rather than waited for.
//// - **Crash isolation.** A tool or a child that panics becomes a failed tool
////   result the model reads, not a dead agent.
//// - **A process per child.** A delegated agent runs in a process of its own,
////   linked to its parent, so the process tree takes the shape of the agent
////   tree — and killing an agent kills its subtree with it.
////
//// What does not change is the frontend's view: the driver answers with a
//// finished `core.Run`, so a delegation is still one tool result inside a turn.
//// `serve` already gives each turn a process of its own; this driver adds
//// processes inside the turn.
////
//// Erlang only, because processes are.

@target(erlang)
import glanty/core

@target(erlang)
import glanty/runtime

@target(erlang)
import glanty_agent/serve

@target(erlang)
import glanty_otp

@target(erlang)
/// A driver that runs the whole tree on processes.
///
/// `deadline` caps one model call, one tool, or one delegated child, and is
/// inherited by every level of the tree. `timeout` caps the run as a whole: on
/// expiry the loop is killed, which takes its children with it.
///
/// Both are in milliseconds, and `timeout` wants to be the larger of the two:
/// a run is many requests.
pub fn driver(deadline deadline: Int, timeout timeout: Int) -> serve.Driver {
  fn(config: runtime.Config, history: List(core.Message)) {
    case
      glanty_otp.run(
        glanty_otp.from_sync(config, deadline: deadline),
        history,
        timeout: timeout,
      )
    {
      Ok(run) -> run
      // The loop died or outstayed its welcome, so there is no history to
      // report but the one it was given. It is folded into the shape every
      // other failure has, so the frontend is told the same way: a run that
      // produced no answer, and a notice saying why.
      Error(reason) ->
        core.Run(history: history, stop: core.ModelFailed(reason), turns: 0)
    }
  }
}
