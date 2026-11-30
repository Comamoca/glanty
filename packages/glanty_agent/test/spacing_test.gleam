import glanty_agent/spacing
import gleam/list

pub fn reports_fall_on_powers_of_two_test() {
  let reported =
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 48, 64]
    |> list.filter(spacing.worth_reporting)
  assert reported == [1, 2, 4, 8, 16, 32, 64]
}

pub fn nothing_before_the_first_failure_is_reported_test() {
  assert !spacing.worth_reporting(0)
  assert !spacing.worth_reporting(-4)
}

pub fn the_count_is_shown_only_after_the_first_test() {
  assert spacing.in_a_row(1) == ""
  assert spacing.in_a_row(8) == " (8 in a row)"
}
