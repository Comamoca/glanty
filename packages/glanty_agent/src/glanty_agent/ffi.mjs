import { spawnSync } from "node:child_process";
import { closeSync, fstatSync, openSync, readSync } from "node:fs";
// Gleam's Result is a class, and gleam/result checks it with `instanceof`. An
// object literal that merely has a `tag` field is not one: every `result.try`
// on it takes the error branch and hands the raw object straight back. These
// have to be the real constructors.
import { Ok, Error as Failure, toBitArray, toList } from "../gleam.mjs";

const MAX_OUTPUT = 64 * 1024;

// The output comes back as bytes, not as a string. A command is under no
// obligation to write UTF-8, and deciding what to do about that is Gleam's job
// in glanty_agent/bytes — not something to paper over here with a decoder that
// silently substitutes characters on one target and not the other.
export function runShell(root, command, timeout) {
  // GLANTY_SHELL_WRAPPER: executable that runs the command elsewhere (VM
  // sandbox). Unset or empty means the local /bin/sh.
  const wrapper = process.env.GLANTY_SHELL_WRAPPER;
  const [exe, args] = wrapper
    ? [wrapper, [command]]
    : ["/bin/sh", ["-c", command]];
  const result = spawnSync(exe, args, {
    cwd: root === "." ? process.cwd() : root,
    timeout,
    maxBuffer: MAX_OUTPUT,
  });
  if (result.error) {
    return new Failure(String(result.error.message));
  }
  const out = result.stdout ?? Buffer.alloc(0);
  const err = result.stderr ?? Buffer.alloc(0);
  const joined = Buffer.concat([out, err]);
  return new Ok([
    result.status ?? 1,
    toBitArray(new Uint8Array(joined.buffer, joined.byteOffset, joined.length)),
  ]);
}

// Block until the deadline. The driver loop is synchronous, so a polling
// frontend can only pace itself by blocking; Atomics.wait is the one way to do
// that on the main thread without spinning the CPU.
export function pause(milliseconds) {
  const shared = new Int32Array(new SharedArrayBuffer(4));
  Atomics.wait(shared, 0, 0, milliseconds);
  return undefined;
}

// Milliseconds since the epoch.
export function wallMs() {
  return Date.now();
}

// Minutes since local midnight, in the zone Node was started in.
export function localMinutes() {
  const now = new Date();
  return now.getHours() * 60 + now.getMinutes();
}

// The local date and time as `YYYY-MM-DD HH:MM`.
export function localStamp() {
  const now = new Date();
  const two = (value) => String(value).padStart(2, "0");
  return `${now.getFullYear()}-${two(now.getMonth() + 1)}-${two(now.getDate())} ${two(now.getHours())}:${two(now.getMinutes())}`;
}

// Regular expressions for glanty_agent/pattern, in the same mode as the Erlang
// side: unicode, `^` and `$` at line ends. A pattern that does not compile
// matches nothing.
function compile(pattern, global) {
  try {
    return new RegExp(pattern, global ? "gmu" : "mu");
  } catch {
    return null;
  }
}

export function regexFind(pattern, text) {
  const re = compile(pattern, false);
  const found = re ? re.exec(text) : null;
  return found ? new Ok(found[0]) : new Failure(undefined);
}

export function regexAll(pattern, text) {
  const re = compile(pattern, true);
  if (!re) return toList([]);
  return toList(Array.from(text.matchAll(re), (found) => found[0]));
}

// The replacement is literal: a function is the one form `replace` does not
// read `$&` in.
export function regexReplace(pattern, text, replacement) {
  const re = compile(pattern, true);
  return re ? text.replace(re, () => replacement) : text;
}

// The last byte of a file, read without reading the rest of it.
export function lastByte(path) {
  let fd;
  try {
    fd = openSync(path, "r");
    const size = fstatSync(fd).size;
    const buffer = new Uint8Array(size === 0 ? 0 : 1);
    if (size > 0) readSync(fd, buffer, 0, 1, size - 1);
    return new Ok(toBitArray(buffer));
  } catch {
    return new Failure(undefined);
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

// Telemetry: counters and the /metrics endpoint are Erlang only. Events are
// written from Gleam on both targets.
export function telemetryAdd(_kind, _name, _labels, _value) {
  return undefined;
}

export function telemetryRender() {
  return "";
}

export function telemetryServe(_ip, _port) {
  return new Failure("the metrics endpoint needs the Erlang target");
}

export function telemetryTopProcesses(_count) {
  return toList([]);
}

export function telemetrySetLabel(_label) {
  return undefined;
}

export function telemetryVmStats() {
  return [toList([]), ""];
}

export function telemetryEvery(_milliseconds, _work) {
  return undefined;
}

export function telemetryWatchErrors(_report) {
  return undefined;
}

export function telemetryMonotonicMs() {
  return Math.floor(performance.now());
}

export function telemetrySystemMs() {
  return Date.now();
}

export function telemetryStderrIdentity() {
  try {
    const { dev, ino } = fstatSync(2);
    return `${dev}:${ino}`;
  } catch {
    return "";
  }
}
