# Justfile syntax support

A VS Code extension for justfiles. Nothing in it needs a TypeScript compiler, a bundler or npm:

```
extension/            what ships (and what VS Code loads directly)
  package.json        manifest: language, grammar, settings
  extension.js        the only JS: VS Code providers, no build step
  just.wasm           the analyzer, built from core/ + wasm/
  builtins.json       docs for builtins, generated from the just sources
  syntaxes/, language-configuration.json
core/                 analyzer: lexer, parser, resolver, output tables
wasm/main.odin        exported entry points (jf_input, jf_analyze, ...)
tests/                native unit tests (odin test tests)
test/                 node scripts: fuzz, differential vs. real just, grammar, host smoke test
scripts/              gen-builtins.mjs (tables from just sources), vsix.mjs (packager)
```

## Build

Needs `odin`, `node` (>= 22) and `wasm-ld`. If `wasm-ld` is missing, the justfile falls back
to `rust-lld` from a rustup toolchain, which is the same linker.

```
just package        # extension/just.wasm + justfile-syntax-<version>.vsix
just dev            # VS Code with the extension loaded from extension/, no install
just install        # code --install-extension the .vsix
just test           # unit tests, fuzz, grammar test
just test-host      # run inside a real VS Code extension host (opens a window briefly)
JUST_SRC=~/src/just just corpus differential   # compare errors with the just binary
JUST_SRC=~/src/just just gen-builtins          # refresh tables for a new just release
```
