import glanty/runtime
import glanty_agent/watch_tasks.{Done, Dropped}
import gleam/int
import gleam/list
import gleam/string

const started = 1000

fn add(ledger, from: String, now: Int) {
  watch_tasks.add(
    ledger,
    kind: "research",
    title: "look into " <> from,
    detail: "",
    from: from,
    again: False,
    now: now,
    started: started,
  )
}

pub fn add_refuses_a_second_task_in_one_run_test() {
  let assert Ok(#(ledger, _)) = add(watch_tasks.new(), "a", started)
  let assert Error(reason) = add(ledger, "b", started + 5)
  assert string.contains(reason, "one per run")
}

pub fn add_refuses_the_same_source_even_when_done_test() {
  let assert Ok(#(ledger, task)) = add(watch_tasks.new(), "a", started - 600)
  let assert Ok(ledger) =
    watch_tasks.close(ledger, task.id, Done, "found it", started - 300)
  let assert Error(reason) = add(ledger, "a", started)
  assert string.contains(reason, "already have t0001 [done]")
  // `again` overrides.
  let assert Ok(#(_, again)) =
    watch_tasks.add(
      ledger,
      kind: "check",
      title: "check a again",
      detail: "",
      from: "a",
      again: True,
      now: started,
      started: started,
    )
  assert again.id == "t0002"
}

pub fn add_caps_the_pending_tasks_test() {
  let ledger =
    int.range(
      from: 1,
      to: watch_tasks.max_pending + 1,
      with: [],
      run: list.prepend,
    )
    // Oldest run first, as time goes.
    |> list.reverse
    |> list.fold(watch_tasks.new(), fn(ledger, i) {
      // One per run: each made in an earlier run.
      let assert Ok(#(ledger, _)) =
        watch_tasks.add(
          ledger,
          kind: "note",
          title: "n",
          detail: "",
          from: "s" <> string.inspect(i),
          again: False,
          now: i,
          started: i,
        )
      ledger
    })
  let assert Error(reason) = add(ledger, "more", started)
  assert string.contains(reason, "waiting")
}

pub fn close_twice_is_refused_test() {
  let assert Ok(#(ledger, task)) = add(watch_tasks.new(), "a", started)
  let assert Ok(ledger) =
    watch_tasks.close(ledger, task.id, Dropped, "chat", started)
  assert watch_tasks.pending(ledger) == []
  let assert Error(_) = watch_tasks.close(ledger, task.id, Done, "x", started)
  let assert Error(_) = watch_tasks.close(ledger, "t9999", Done, "x", started)
}

pub fn begin_run_counts_runs_and_gives_up_test() {
  let assert Ok(#(ledger, task)) = add(watch_tasks.new(), "a", started)
  let assert Ok(ledger) =
    watch_tasks.progress(ledger, task.id, "half way", started)
  let #(ledger, given_up) = watch_tasks.begin_run(ledger, started + 300, 2)
  assert given_up == []
  let #(ledger, given_up) = watch_tasks.begin_run(ledger, started + 600, 2)
  assert given_up == []
  let assert [t] = watch_tasks.pending(ledger)
  assert t.runs == 2
  assert t.result == "half way"
  let #(ledger, given_up) = watch_tasks.begin_run(ledger, started + 900, 2)
  let assert [dropped] = given_up
  assert dropped.status == Dropped
  assert string.contains(dropped.result, "gave up after 2 runs")
  assert watch_tasks.pending(ledger) == []
}

pub fn render_pending_is_empty_without_tasks_test() {
  assert watch_tasks.render_pending(watch_tasks.new()) == ""
  let assert Ok(#(ledger, _)) = add(watch_tasks.new(), "tweet-9", started)
  let text = watch_tasks.render_pending(ledger)
  assert string.contains(text, "t0001")
  assert string.contains(text, "from: tweet-9")
}

pub fn ledger_survives_a_round_trip_test() {
  let assert Ok(#(ledger, task)) = add(watch_tasks.new(), "a", started)
  let assert Ok(ledger) = watch_tasks.close(ledger, task.id, Done, "ok", 2000)
  assert watch_tasks.decode(watch_tasks.encode(ledger)) == ledger
}

pub fn an_unreadable_ledger_is_empty_test() {
  assert watch_tasks.decode("not json") == watch_tasks.new()
}

// --- tools -------------------------------------------------------------------

fn find(tools: List(runtime.Tool), name: String) -> runtime.Tool {
  let assert Ok(tool) = list.find(tools, fn(t) { t.definition.name == name })
  tool
}

pub fn tools_add_then_done_through_the_store_test() {
  // A ledger that lives in a process dictionary stand-in: the last write wins.
  let key = "watch_tasks_test_store"
  put(key, watch_tasks.encode(watch_tasks.new()))
  let read = fn() { watch_tasks.decode(get(key)) }
  let write = fn(ledger) {
    put(key, watch_tasks.encode(ledger))
    Ok(Nil)
  }
  let tools = watch_tasks.tools_at(started, read, write, fn() { started + 1 })
  let assert Ok(made) =
    { find(tools, "watch_task_add").run }(
      "{\"kind\":\"build\",\"title\":\"try the API\",\"from\":\"tweet-3\"}",
    )
  assert string.contains(made, "t0001")
  let assert Error(_) =
    { find(tools, "watch_task_add").run }(
      "{\"kind\":\"build\",\"title\":\"second\",\"from\":\"tweet-4\"}",
    )
  let assert Ok(_) =
    { find(tools, "watch_task_done").run }(
      "{\"id\":\"t0001\",\"result\":\"poc/api/ works\"}",
    )
  let assert Ok(listed) =
    { find(tools, "watch_task_list").run }("{\"all\":true}")
  assert string.contains(listed, "[build, done] try the API")
  assert string.contains(listed, "poc/api/ works")
}

@external(erlang, "erlang", "put")
@external(javascript, "./watch_tasks_test_ffi.mjs", "put")
fn put_raw(key: String, value: String) -> String

fn put(key: String, value: String) -> Nil {
  let _previous = put_raw(key, value)
  Nil
}

@external(erlang, "erlang", "get")
@external(javascript, "./watch_tasks_test_ffi.mjs", "get")
fn get(key: String) -> String
