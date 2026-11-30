// The worker half of the synchronous transport in ./ffi.mjs.
//
// fetch is asynchronous and the Gleam caller is not, so the request is made on
// this thread and the answer goes back through shared memory: write the headers
// and the body, then wake the main thread, which has been parked in
// Atomics.wait for the whole request.
//
// Nothing on the answering path may throw. The main thread is blocked and
// cannot run an error listener, so a crash here would leave it parked until its
// own timeout expires instead of reporting a failure. Every path therefore ends
// in `answer` or `fail`, and `fail` has a last resort that wakes the caller even
// when the reason itself cannot be delivered.
//
// The slot indices come from the main thread rather than being repeated here,
// so the two halves cannot disagree about the layout of the control buffer.

import { parentPort, workerData } from "node:worker_threads";

const { control, data, slots } = workerData;
const flags = new Int32Array(control);
const encoder = new TextEncoder();

const limit = data.growable ? data.maxByteLength : data.byteLength;

parentPort.on("message", (request) => {
  run(request).catch((error) => fail(describe(error)));
});

async function run(request) {
  let response;
  try {
    response = await fetch(request.url, {
      method: request.method,
      headers: headersOf(request.headers),
      body: request.body === "" ? undefined : request.body,
      signal: AbortSignal.timeout(request.timeout),
    });
  } catch (error) {
    return fail(describe(error));
  }

  const headers = encoder.encode(renderHeaders(response.headers));
  const body = new Uint8Array(await response.arrayBuffer());
  if (!reserve(headers.length + body.length)) {
    return fail("response body is larger than " + limit + " bytes");
  }
  answer(response.status, headers, body);
}

function headersOf(lines) {
  const head = {};
  for (const line of lines.split("\n")) {
    const at = line.indexOf(":");
    if (at > 0) {
      head[line.slice(0, at).trim()] = line.slice(at + 1).trim();
    }
  }
  return head;
}

function renderHeaders(headers) {
  const lines = [];
  headers.forEach((value, name) => lines.push(name + ": " + value));
  return lines.join("\n");
}

/// Make room for `needed` bytes. False when the response cannot be delivered.
function reserve(needed) {
  if (data.byteLength >= needed) return true;
  if (!data.growable || needed > data.maxByteLength) return false;
  data.grow(needed);
  return true;
}

// The headers go in first and the body straight after them, so one buffer
// carries both and the split is the header length.
function answer(status, headers, body) {
  const view = new Uint8Array(data);
  view.set(headers);
  view.set(body, headers.length);
  wake(status, headers.length, headers.length + body.length);
}

// Status 0 is the agreed marker for "no HTTP response happened at all", and the
// body carries the reason instead.
function fail(reason) {
  try {
    const bytes = encoder.encode(reason);
    const fits = Math.min(bytes.length, data.byteLength);
    new Uint8Array(data).set(bytes.subarray(0, fits));
    wake(0, 0, fits);
  } catch {
    wake(0, 0, 0);
  }
}

function wake(status, headerLength, length) {
  Atomics.store(flags, slots.status, status);
  Atomics.store(flags, slots.headers, headerLength);
  Atomics.store(flags, slots.length, length);
  // The signal is stored last: it is what the main thread is waiting on, so
  // everything it will read has to be in place first.
  Atomics.store(flags, slots.signal, 1);
  Atomics.notify(flags, slots.signal);
}

// fetch reports every transport failure as "fetch failed" and puts the real
// reason in `cause`. Neither the URL nor the headers appear in these messages,
// which is what keeps a bearer token out of them.
function describe(error) {
  if (!error) return "the request failed";
  if (error.name === "TimeoutError") return "request timed out";
  const cause = error.cause;
  if (!cause) return error.message || String(error);
  return detail(cause);
}

function detail(cause) {
  const inner = Array.isArray(cause.errors) ? cause.errors : [];
  if (inner.length > 0) {
    const reasons = [];
    for (const one of inner) {
      const text = one && one.message ? one.message : String(one);
      if (!reasons.includes(text)) reasons.push(text);
    }
    return reasons.join("; ");
  }
  const message = cause.message || String(cause);
  return cause.code && !message.includes(cause.code)
    ? cause.code + ": " + message
    : message;
}
