const REQUIRED_EXPORTS = ["loomdb_abi_version", "loomdb_selftest"];

export async function loadLoomDB(source) {
  const module =
    source instanceof WebAssembly.Module
      ? source
      : await WebAssembly.compile(source);
  const instance = await WebAssembly.instantiate(module, {});
  const exports = instance.exports;
  for (const name of REQUIRED_EXPORTS) {
    if (typeof exports[name] !== "function") {
      throw new Error(`LoomDB: missing wasm export ${name}`);
    }
  }
  return {
    instance,
    abiVersion: exports.loomdb_abi_version,
    selftest: exports.loomdb_selftest,
  };
}