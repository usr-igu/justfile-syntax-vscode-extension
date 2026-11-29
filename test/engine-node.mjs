// Loads the extension's own Engine and decoders under node, so the test scripts exercise
// the shipped decoding code (ABI check, encodeInto sizing, table layout). The 'vscode'
// module only exists inside the editor; a stand-in satisfies extension.js's top-level
// uses of it.
import fs from 'node:fs';
import path from 'node:path';
import Module, { createRequire } from 'node:module';

const root = path.join(path.dirname(new URL(import.meta.url).pathname), '..');
export const WASM = path.join(root, 'extension', 'just.wasm');

/** @type {any} */
const vscodeStub = new Proxy(function () {}, {
  get: (_, key) => (key === Symbol.toPrimitive ? () => 0 : vscodeStub),
  construct: () => ({}),
  apply: () => vscodeStub,
});
const originalLoad = Module._load;
Module._load = function (request, ...rest) {
  return request === 'vscode' ? vscodeStub : originalLoad.call(this, request, ...rest);
};
const ext = createRequire(import.meta.url)(path.join(root, 'extension', 'extension.js'));
Module._load = originalLoad;

export const { Engine, decodeDiagnostics, undefinedNames, layout } = ext;

export function loadEngine(wasmPath = WASM) {
  const engine = new Engine(new WebAssembly.Module(fs.readFileSync(wasmPath)));
  return {
    reset() { engine.ex = Engine.instantiate(engine.module); },
    /** Raw tables plus decoded diagnostics. Uses run(), not analyze(): a trap must reach the fuzzer. */
    analyze(text) {
      const raw = engine.run(text);
      return { ...raw, diags: decodeDiagnostics(raw) };
    },
  };
}

/** The .just files of a corpus directory, sorted by name. */
export function readCorpus(dir) {
  if (!dir) return [];
  return fs.readdirSync(dir).filter((f) => f.endsWith('.just')).sort().map((name) => ({ name, text: fs.readFileSync(path.join(dir, name), 'utf8') }));
}
