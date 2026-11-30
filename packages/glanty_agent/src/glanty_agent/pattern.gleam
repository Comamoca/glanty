//// Regular expressions, the few operations the agent needs of them.
////
//// A pattern is a plain string here rather than a compiled value, because the
//// patterns come from a configuration file and are used a handful of times per
//// answer. Both targets read them the same way: unicode, with `^` and `$`
//// matching at the end of every line. A pattern that does not compile matches
//// nothing, so a mistake in a rule file weakens a check instead of crashing
//// the turn it runs in.

/// The first stretch of `text` that `pattern` matches.
@external(erlang, "glanty_agent_ffi", "regex_find")
@external(javascript, "./ffi.mjs", "regexFind")
pub fn find(pattern: String, text: String) -> Result(String, Nil)

/// Every stretch of `text` that `pattern` matches, in order.
@external(erlang, "glanty_agent_ffi", "regex_all")
@external(javascript, "./ffi.mjs", "regexAll")
pub fn all(pattern: String, text: String) -> List(String)

/// `text` with every match of `pattern` replaced by `with`, taken literally.
@external(erlang, "glanty_agent_ffi", "regex_replace")
@external(javascript, "./ffi.mjs", "regexReplace")
pub fn replace(pattern: String, text: String, with: String) -> String

/// Whether `pattern` matches anywhere in `text`.
pub fn matches(pattern: String, text: String) -> Bool {
  case find(pattern, text) {
    Ok(_) -> True
    Error(Nil) -> False
  }
}
