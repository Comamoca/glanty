// FFI for the JavaScript target. Only called from glanty_llm/host.
//
// The hard part is that `send` is synchronous — `glanty/runtime.run` is — while
// fetch is not, and Node cannot await a Promise from inside a synchronous call.
// The request therefore happens on a worker thread, and this side parks in
// Atomics.wait until the worker has written the answer into shared memory. See
// ./fetch_worker.mjs for the other half.
//
// Nothing is spawned as a child process, so no URL and no header ever reaches a
// command line: credentials cannot be read out of the process table.

import { readSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";

// The layout of the control buffer. It is handed to the worker rather than
// repeated there, so the two halves cannot disagree about it.
const SLOTS = { signal: 0, status: 1, length: 2 };
const CONTROL_BYTES = 4 * 4;

// Most responses are a few kilobytes, so the shared buffer starts small and
// grows only when something large arrives.
const BODY_START = 64 * 1024;
const MAX_BODY = 64 * 1024 * 1024;

// The whole request, not just the connection: fetch has no separate connect
// timeout, so the two budgets curl used to get collapse into this one.
const TIMEOUT = 120_000;

// One worker serves every request. Starting it costs about 90ms; a request
// through a running one costs about 2ms.
let transport = null;

export function send(method, url, headers, body) {
  const open = start();
  Atomics.store(open.flags, SLOTS.signal, 0);
  open.worker.postMessage({ method, url, headers, body, timeout: TIMEOUT });

  // Block this thread until the worker signals. Permitted on Node's main
  // thread, and the whole reason the worker exists.
  const woke = Atomics.wait(
    open.flags,
    SLOTS.signal,
    0,
    // Past the worker's own deadline, so a worker that is merely slow is not
    // mistaken for one that has stopped answering.
    TIMEOUT + 10_000,
  );
  if (woke === "timed-out") {
    // The worker never answered, so it cannot be trusted with the next request
    // either. Drop it and let the next call start a fresh one.
    discard(open);
    return [0, "the request transport stopped responding"];
  }

  const status = Atomics.load(open.flags, SLOTS.status);
  const length = Atomics.load(open.flags, SLOTS.length);
  // Status 0 is the agreed marker for "no HTTP response happened at all".
  return [status, open.decoder.decode(new Uint8Array(open.data, 0, length))];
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
    // A runtime without growable shared buffers pays the memory up front
    // rather than losing the transport.
    return new SharedArrayBuffer(MAX_BODY);
  }
}

function discard(open) {
  transport = null;
  open.worker.terminate();
}

// The asynchronous transport: real fetch, for the promise driver.
// A rejection is folded into the same #(0, reason) shape the synchronous
// transport uses, so no JavaScript exception ever reaches Gleam.
export function sendAsync(method, url, headers, body) {
  const head = {};
  for (const line of headers.split("\n")) {
    const at = line.indexOf(":");
    if (at > 0) {
      head[line.slice(0, at).trim()] = line.slice(at + 1).trim();
    }
  }
  return fetch(url, { method, headers: head, body })
    .then((response) => response.text().then((text) => [response.status, text]))
    .catch((error) => [0, String(error && error.message ? error.message : error)]);
}

export async function sendAsyncStream(method, url, headers, body, initial, onChunk) {
  const head = {};
  for (const line of headers.split("\n")) {
    const at = line.indexOf(":");
    if (at > 0) head[line.slice(0, at).trim()] = line.slice(at + 1).trim();
  }
  let state = initial;
  try {
    const response = await fetch(url, { method, headers: head, body });
    if (!response.headers.get("content-type")?.includes("text/event-stream")) {
      return [response.status, await response.text(), state];
    }
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      state = onChunk(state, decoder.decode(value, { stream: true }));
    }
    const tail = decoder.decode();
    if (tail) state = onChunk(state, tail);
    return [response.status, "", state];
  } catch (error) {
    return [0, String(error && error.message ? error.message : error), state];
  }
}
let inputBuffer = [];

export function read_line() {
  inputBuffer = [];
  const byte = Buffer.alloc(1);
  while (true) {
    const count = readSync(0, byte, 0, 1, null);
    if (count === 0 || byte[0] === 10) break;
    inputBuffer.push(byte[0]);
  }
  if (inputBuffer.length === 0 && byte[0] !== 10) return "\0";
  if (inputBuffer[inputBuffer.length - 1] === 13) inputBuffer.pop();
  return Buffer.from(inputBuffer).toString("utf8");
}
