// FFI for the JavaScript target. Only called from glanty_mcp/http.
//
// The problem is the one glanty_llm solves for Chat Completions: `send` is
// synchronous because `glanty/runtime.run` is, while fetch is not, and Node
// cannot await a Promise from inside a synchronous call. The request therefore
// happens on a worker thread and this side parks in Atomics.wait until the
// worker writes the answer into shared memory. See ./fetch_worker.mjs.
//
// What differs from glanty_llm's transport is that the response headers come
// back as well as the status and the body: a Streamable HTTP server assigns the
// session id in one.
//
// Nothing is spawned as a child process, so no URL and no header ever reaches a
// command line: credentials cannot be read out of the process table.

import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";

const SLOTS = { signal: 0, status: 1, length: 2, headers: 3 };
const CONTROL_BYTES = 4 * 4;

const BODY_START = 64 * 1024;
const MAX_BODY = 64 * 1024 * 1024;

// The whole request. A tools/list of a slow server can take a few seconds, and
// a tools/call can take much longer, so this is generous.
const TIMEOUT = 120_000;

let transport = null;

export function send(method, url, headers, body) {
  const open = start();
  Atomics.store(open.flags, SLOTS.signal, 0);
  open.worker.postMessage({ method, url, headers, body, timeout: TIMEOUT });

  const woke = Atomics.wait(
    open.flags,
    SLOTS.signal,
    0,
    // Past the worker's own deadline, so a worker that is merely slow is not
    // mistaken for one that has stopped answering.
    TIMEOUT + 10_000,
  );
  if (woke === "timed-out") {
    discard(open);
    return [0, "", "the request transport stopped responding"];
  }

  const status = Atomics.load(open.flags, SLOTS.status);
  const length = Atomics.load(open.flags, SLOTS.length);
  const headerBytes = Atomics.load(open.flags, SLOTS.headers);
  const bytes = new Uint8Array(open.data, 0, length);
  // The headers are written first and the body after them, so one buffer
  // carries both.
  return [
    status,
    open.decoder.decode(bytes.subarray(0, headerBytes)),
    open.decoder.decode(bytes.subarray(headerBytes)),
  ];
}

function start() {
  if (transport) return transport;
  const control = new SharedArrayBuffer(CONTROL_BYTES);
  const data = growableBuffer();
  const worker = new Worker(
    fileURLToPath(new URL("./fetch_worker.mjs", import.meta.url)),
    { workerData: { control, data, slots: SLOTS } },
  );
  // Never hold the process open: the Gleam program decides when it is done.
  worker.unref();
  transport = {
    worker,
    data,
    flags: new Int32Array(control),
    decoder: new TextDecoder(),
  };
  return transport;
}

function growableBuffer() {
  try {
    return new SharedArrayBuffer(BODY_START, { maxByteLength: MAX_BODY });
  } catch {
    return new SharedArrayBuffer(MAX_BODY);
  }
}

function discard(open) {
  transport = null;
  open.worker.terminate();
}

// The asynchronous transport, for a caller that can await. Same shape, no
// worker and no shared memory.
export function sendAsync(method, url, headers, body) {
  return fetch(url, { method, headers: headersOf(headers), body })
    .then((response) =>
      response.text().then((text) => [
        response.status,
        renderHeaders(response.headers),
        text,
      ]),
    )
    .catch((error) => [0, "", describe(error)]);
}

function headersOf(lines) {
  const head = {};
  for (const line of lines.split("\n")) {
    const at = line.indexOf(":");
    if (at > 0) head[line.slice(0, at).trim()] = line.slice(at + 1).trim();
  }
  return head;
}

function renderHeaders(headers) {
  const lines = [];
  headers.forEach((value, name) => lines.push(name + ": " + value));
  return lines.join("\n");
}

function describe(error) {
  if (!error) return "the request failed";
  const cause = error.cause;
  if (cause) return cause.message || String(cause);
  return error.message || String(error);
}

// The first argument after `--`, for the live check in ./check_http.gleam.
export function firstArgument() {
  return process.argv[2] ?? "";
}
