//// When a failure that keeps repeating is worth saying again.
////
//// A failure that recurs on every poll or every scheduled run says nothing new
//// the second time it is reported in the same words. Reporting it on the 1st,
//// 2nd, 4th, 8th, … consecutive occurrence keeps the first report prompt and
//// makes the number of reports grow with the logarithm of the number of
//// failures, so a long outage costs a handful of lines rather than one per
//// attempt.

import gleam/bool
import gleam/int

/// Whether the `count`th consecutive failure (counting from 1) is reported:
/// it is when `count` is a power of two.
pub fn worth_reporting(count: Int) -> Bool {
  count > 0 && int.bitwise_and(count, count - 1) == 0
}

/// A suffix that says how many failures a report stands for. The first one
/// stands for itself and gets none.
pub fn in_a_row(count: Int) -> String {
  use <- bool.guard(when: count <= 1, return: "")
  " (" <> int.to_string(count) <> " in a row)"
}
