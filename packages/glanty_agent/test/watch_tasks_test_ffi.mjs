const store = new Map();

export function put(key, value) {
  const previous = store.get(key);
  store.set(key, value);
  return previous ?? "";
}

export function get(key) {
  return store.get(key) ?? "";
}
