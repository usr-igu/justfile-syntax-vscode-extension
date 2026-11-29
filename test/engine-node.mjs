// Minimal Node loader for extension/just.wasm, mirroring extension/extension.js (used by the test scripts).
import fs from 'node:fs';

export function loadEngine(wasmPath) {
  const mod = new WebAssembly.Module(fs.readFileSync(wasmPath));
  let ex = new WebAssembly.Instance(mod, {}).exports;
  const enc = new TextEncoder();
  const dec = new TextDecoder();
  return {
    imports: WebAssembly.Module.imports(mod),
    reset() { ex = new WebAssembly.Instance(mod, {}).exports; },
    analyze(text) {
      const max = text.length * 3;
      const ptr = ex.jf_input(max);
      const { written } = enc.encodeInto(text, new Uint8Array(ex.memory.buffer, ptr, max));
      const h = ex.jf_analyze(written);
      const H = new Uint32Array(ex.memory.buffer, h, 18);
      const u32 = (p, n) => new Uint32Array(ex.memory.buffer, p, n).slice();
      const textBytes = new Uint8Array(ex.memory.buffer, H[11], H[12]).slice();
      const diagsRaw = u32(H[3], H[4]);
      const diags = [];
      for (let i = 0; i < diagsRaw.length; i += 8) {
        diags.push({
          line: diagsRaw[i], col: diagsRaw[i + 1], endLine: diagsRaw[i + 2], endCol: diagsRaw[i + 3],
          severity: diagsRaw[i + 4],
          message: dec.decode(textBytes.subarray(diagsRaw[i + 6], diagsRaw[i + 6] + diagsRaw[i + 7])),
        });
      }
      return {
        header: Array.from(H), diags,
        semantic: u32(H[1], H[2]), ents: u32(H[5], H[6]), refs: u32(H[7], H[8]), folds: u32(H[9], H[10]),
        tokenCount: H[15], pages: H[16],
      };
    },
  };
}
