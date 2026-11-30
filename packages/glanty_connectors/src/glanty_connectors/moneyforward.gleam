//// Money Forward ME, from the CSV the user exports.
////
//// There is no public API for an individual's Money Forward ME account, and
//// scraping the logged-in site would mean holding the user's password and
//// breaking whenever the page changes. What ME does offer is a CSV export of
//// the household ledger, so that is the interface: the user (or a script of
//// theirs) drops the file at a path, and this reads it.
////
//// The columns are found by their header names, not their positions, so a
//// reordered or extended export still reads. The export is usually Shift_JIS;
//// convert it to UTF-8 first (`iconv -f SHIFT_JIS -t UTF-8`). This module
//// takes text and says plainly when the header is not the ledger's.
////
//// Two kinds of observation come out: each large expense of the last week (an
//// `Event`, said once), and the month so far (a `State`, background for
//// whatever else wakes the model).

import glanty_connectors.{
  type Observation, Event, Low, Normal, Observation, State,
}
import glanty_connectors/time
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

const week = 604_800

/// `large_yen`: an expense at least this size is reported by itself.
pub fn observe(
  csv: String,
  now: Int,
  large_yen: Int,
) -> Result(List(Observation), String) {
  case rows(csv) {
    [] -> Error("empty file")
    [header, ..body] -> {
      use columns <- result.try(columns(header))
      let entries = list.filter_map(body, fn(row) { entry(row, columns) })
      Ok(
        list.append(large_expenses(entries, now, large_yen), [
          month_so_far(entries, now),
        ]),
      )
    }
  }
}

type Entry {
  Entry(at: Int, content: String, yen: Int, category: String, id: String)
}

type Columns {
  Columns(
    counted: Int,
    date: Int,
    content: Int,
    amount: Int,
    category: Int,
    transfer: Int,
    id: Int,
  )
}

fn columns(header: List(String)) -> Result(Columns, String) {
  let find = fn(name: String) {
    list.index_map(header, fn(h, i) { #(string.trim(h), i) })
    |> list.find(fn(pair) { string.starts_with(pair.0, name) })
    |> result.map(fn(pair) { pair.1 })
  }
  case find("日付"), find("内容"), find("金額") {
    Ok(date), Ok(content), Ok(amount) ->
      Ok(Columns(
        counted: find("計算対象") |> result.unwrap(-1),
        date: date,
        content: content,
        amount: amount,
        category: find("大項目") |> result.unwrap(-1),
        transfer: find("振替") |> result.unwrap(-1),
        id: find("ID") |> result.unwrap(-1),
      ))
    _, _, _ -> Error("header lacks 日付 / 内容 / 金額: not a Money Forward ME export")
  }
}

fn cell(row: List(String), index: Int) -> String {
  use <- bool.guard(when: index < 0, return: "")
  list.drop(row, index) |> list.first |> result.unwrap("") |> string.trim
}

fn entry(row: List(String), c: Columns) -> Result(Entry, Nil) {
  // Rows the app itself leaves out of totals: not counted, or a transfer
  // between the user's own accounts.
  use <- guard(cell(row, c.counted) != "0")
  use <- guard(cell(row, c.transfer) != "1")
  use at <- result.try(date(cell(row, c.date)))
  use yen <- result.try(
    cell(row, c.amount)
    |> string.replace(",", "")
    |> string.replace("¥", "")
    |> int.parse,
  )
  let content = cell(row, c.content)
  Ok(
    Entry(
      at: at,
      content: content,
      yen: yen,
      category: cell(row, c.category),
      id: case cell(row, c.id) {
        "" -> cell(row, c.date) <> "|" <> content <> "|" <> int.to_string(yen)
        id -> id
      },
    ),
  )
}

fn guard(ok: Bool, next: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  bool.guard(when: !ok, return: Error(Nil), otherwise: next)
}

/// `2026/11/2` → seconds. ME writes slashes and does not zero-pad.
fn date(text: String) -> Result(Int, Nil) {
  case string.split(text, "/") {
    [y, m, d] -> time.parse(y <> "-" <> pad(m) <> "-" <> pad(d))
    _ -> Error(Nil)
  }
}

fn pad(part: String) -> String {
  string.pad_start(part, 2, "0")
}

fn large_expenses(
  entries: List(Entry),
  now: Int,
  large_yen: Int,
) -> List(Observation) {
  entries
  |> list.filter(fn(e) {
    e.yen < 0 && -e.yen >= large_yen && now - e.at <= week
  })
  |> list.map(fn(e) {
    Observation(
      source: "money",
      id: e.id,
      title: e.content <> " ¥" <> yen(-e.yen),
      detail: e.category,
      url: "",
      at: Some(e.at),
      urgency: Normal,
      mode: Event,
    )
  })
}

fn month_so_far(entries: List(Entry), now: Int) -> Observation {
  let month = string.slice(time.format(now), 0, 7)
  let this_month =
    list.filter(entries, fn(e) {
      string.slice(time.format(e.at), 0, 7) == month
    })
  let spent =
    list.fold(this_month, 0, fn(sum, e) {
      case e.yen < 0 {
        True -> sum - e.yen
        False -> sum
      }
    })
  let earned =
    list.fold(this_month, 0, fn(sum, e) {
      case e.yen > 0 {
        True -> sum + e.yen
        False -> sum
      }
    })
  Observation(
    source: "money",
    id: "month:" <> month,
    title: month <> ": spent ¥" <> yen(spent) <> ", income ¥" <> yen(earned),
    detail: int.to_string(list.length(this_month)) <> " transactions",
    url: "",
    at: None,
    urgency: Low,
    mode: State,
  )
}

fn yen(amount: Int) -> String {
  let digits = int.to_string(amount)
  group(string.to_graphemes(digits) |> list.reverse, 0, [])
}

fn group(reversed: List(String), count: Int, acc: List(String)) -> String {
  case reversed {
    [] -> string.join(acc, "")
    [digit, ..rest] ->
      case count > 0 && count % 3 == 0 {
        True -> group(rest, count + 1, [digit, ",", ..acc])
        False -> group(rest, count + 1, [digit, ..acc])
      }
  }
}

// --- CSV --------------------------------------------------------------------

/// Split a CSV document into rows of fields. Quoted fields may hold commas,
/// doubled quotes and newlines; a blank line is skipped.
pub fn rows(text: String) -> List(List(String)) {
  scan(string.to_graphemes(text), [], [], False, [])
  |> list.filter(fn(row) { row != [""] && row != [] })
}

fn scan(
  chars: List(String),
  field: List(String),
  row: List(String),
  quoted: Bool,
  done: List(List(String)),
) -> List(List(String)) {
  let end_field = fn() { [string.join(list.reverse(field), ""), ..row] }
  case chars, quoted {
    [], _ -> list.reverse([list.reverse(end_field()), ..done])
    ["\"", "\"", ..rest], True -> scan(rest, ["\"", ..field], row, True, done)
    ["\"", ..rest], True -> scan(rest, field, row, False, done)
    [c, ..rest], True -> scan(rest, [c, ..field], row, True, done)
    ["\"", ..rest], False -> scan(rest, field, row, True, done)
    [",", ..rest], False -> scan(rest, [], end_field(), False, done)
    ["\r", ..rest], False -> scan(rest, field, row, False, done)
    ["\n", ..rest], False ->
      scan(rest, [], [], False, [list.reverse(end_field()), ..done])
    [c, ..rest], False -> scan(rest, [c, ..field], row, False, done)
  }
}
