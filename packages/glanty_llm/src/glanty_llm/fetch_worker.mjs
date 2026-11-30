// The worker half of the synchronous transport in ./ffi.mjs.
//
// fetch is asynchronous and the Gleam caller is not, so the request is made on
// this thread and the answer goes back through shared memory: write the status
// and the bytes, then wake the main thread, which has been parked in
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

// A growable buffer reports how far it can grow; a plain one is already at its
// largest.
const limit = data.growable ? data.maxByteLength : data.byteLength;

parentPort.on("message", (request) => {
  // `run` is async, so a rejection can only be caught here.
  run(request).catch((error) => fail(describe(error)));
});

async function run(request) {
  let response;
  try {
    response = await fetch(request.url, {
      method: request.method,
      headers: headersOf(request.headers),
      // fetch rejects a request that carries a body on GET, and the transport
      // passes "" for a request that has none.
      body: request.body === "" ? undefined : request.body,
      signal: AbortSignal.timeout(request.timeout),
    });
  } catch (error) {
    return fail(describe(error));
  }

  // Read bytes rather than text: the size has to be checked against the shared
  // buffer before anything is copied into it.
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (!reserve(bytes.length)) {
    return fail("response body is larger than " + limit + " bytes");
  }
  answer(response.status, bytes);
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

/// Make room for `needed` bytes. False when the response cannot be delivered.
function reserve(needed) {
  if (data.byteLength >= needed) return true;
  if (!data.growable || needed > data.maxByteLength) return false;
  data.grow(needed);
  return true;
}

function answer(status, bytes) {
  // The view is taken after any growth, so it spans the buffer as it is now.
  new Uint8Array(data).set(bytes);
  wake(status, bytes.length);
}

// Status 0 is the agreed marker for "no HTTP response happened at all", and the
// body carries the reason instead.
function fail(reason) {
  try {
    const bytes = encoder.encode(reason);
    const fits = Math.min(bytes.length, data.byteLength);
    new Uint8Array(data).set(bytes.subarray(0, fits));
    wake(0, fits);
  } catch {
    // Even the reason could not be delivered. Wake the caller with an empty
    // body, which it reports as a transport failure, rather than leaving it
    // parked until its timeout.
    wake(0, 0);
  }
}

function wake(status, length) {
  Atomics.store(flags, slots.status, status);
  Atomics.store(flags, slots.length, length);
  // The signal is stored last: it is what the main thread is waiting on, so
  // everything it will read has to be in place first.
  Atomics.store(flags, slots.signal, 1);
  Atomics.notify(flags, slots.signal);
}

// fetch reports every transport failure as "fetch failed" and puts the real
// reason in `cause`, so the cause is what has to be reported. Neither the URL
// nor the headers appear in these messages, which is what keeps the API key and
// a bot token out of them.
function describe(error) {
  if (!error) return "the request failed";
  if (error.name === "TimeoutError") return "request timed out";
  const cause = error.cause;
  if (!cause) return error.message || String(error);
  return detail(cause);
}

// A host that resolves to both IPv6 and IPv4 fails once per family, and the
// AggregateError that collects those attempts has no message of its own — only
// its inner errors say what went wrong. Reporting the wrapper would turn a
// refused connection into the word "AggregateError".
function detail(cause) {
  const inner = Array.isArray(cause.errors) ? cause.errors : [];
  if (inner.length > 0) {
    const reasons = [];
    for (const one of inner) {
      const text = one && one.message ? one.message : String(one);
      // Both families usually fail the same way; say it once.
      if (!reasons.includes(text)) reasons.push(text);
    }
    return reasons.join("; ");
  }
  const message = cause.message || String(cause);
  return cause.code && !message.includes(cause.code)
    ? cause.code + ": " + message
    : message;
}
