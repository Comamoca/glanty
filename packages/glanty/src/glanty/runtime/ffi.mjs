// FFI for the JavaScript target.
// Only called from glanty/runtime/javascript.

export function monotonicMs() {
  const clock = globalThis.performance;
  return Math.trunc(clock === undefined ? Date.now() : clock.now());
}
