//// Whether a turn of a conversation has had another turn of it beside it.
////
//// In a conversation of two an answer quotes its question only when two
//// answers are on their way at once, so the quote says which question each
//// one answers. Whether that is so cannot be decided when a turn starts: the
//// first of two turns starts alone, and the second arrives while it is still
//// working. Decided at the start, the first turn's messages go out unquoted
//// in between the second's, and nothing tells the person which request they
//// belong to.
////
//// So the serving loop counts, per conversation, how many turns have started
//// beside another one, and a turn compares the count with the one it saw when
//// it started each time it sends something. Once it has changed, some turn
//// has run beside this one, and from then on it quotes. The count only goes
//// up, so a turn that has started quoting keeps doing so to the end.
////
//// The loop is the only writer. Turns read from their own processes, which is
//// why the count lives in a public table rather than in the loop's state.
////
//// On JavaScript turns do not overlap, and the count is always zero.

@target(erlang)
pub opaque type Overlaps {
  Overlaps(table: Table)
}

@target(javascript)
pub opaque type Overlaps {
  Overlaps
}

@target(erlang)
/// An empty count, owned by the calling process: it goes when that process
/// does.
pub fn new() -> Overlaps {
  Overlaps(table_new())
}

@target(javascript)
pub fn new() -> Overlaps {
  Overlaps
}

@target(erlang)
/// Record that a turn of `conversation` has started beside another one.
pub fn record(overlaps: Overlaps, conversation: String) -> Nil {
  table_put(overlaps.table, conversation, count(overlaps, conversation) + 1)
}

@target(javascript)
pub fn record(_overlaps: Overlaps, _conversation: String) -> Nil {
  Nil
}

@target(erlang)
/// How many turns of `conversation` have started beside another one so far.
pub fn count(overlaps: Overlaps, conversation: String) -> Int {
  case table_get(overlaps.table, conversation) {
    Ok(count) -> count
    Error(Nil) -> 0
  }
}

@target(javascript)
pub fn count(_overlaps: Overlaps, _conversation: String) -> Int {
  0
}

@target(erlang)
type Table

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_new")
fn table_new() -> Table

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_put")
fn table_put(table: Table, key: String, value: Int) -> Nil

@target(erlang)
@external(erlang, "glanty_agent_ffi", "table_get")
fn table_get(table: Table, key: String) -> Result(Int, Nil)
