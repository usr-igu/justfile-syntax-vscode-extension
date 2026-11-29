# Build, test and package the Just VS Code extension.
#
# Requirements: odin, node (>= 22), and wasm-ld (LLVM lld). Without wasm-ld on PATH,
# rust-lld from a rustup toolchain is used (it is the same linker).

set shell := ['bash', '-euo', 'pipefail', '-c']

# a checkout of casey/just, for regenerating tables and the test corpus
just_src := env('JUST_SRC', '')
corpus := '.build/corpus'

# build the analyzer and package the extension
default: package

# compile the analyzer to extension/just.wasm
wasm:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! command -v wasm-ld >/dev/null; then
      lld=$(ls ~/.rustup/toolchains/*/lib/rustlib/*/bin/rust-lld 2>/dev/null | head -n1 || true)
      if [ -z "$lld" ]; then echo "wasm-ld not found: install lld (or a rust toolchain for rust-lld)" >&2; exit 1; fi
      mkdir -p .build/bin && ln -sf "$lld" .build/bin/wasm-ld
      export PATH="$PWD/.build/bin:$PATH"
    fi
    # file names only in source locations, so the binary carries no build-machine paths
    odin build wasm -target:freestanding_wasm32 -no-entry-point -o:speed -source-code-locations:filename -out:extension/just.wasm
    node --input-type=module -e 'import { loadEngine } from "./test/engine-node.mjs"; loadEngine()'
    echo "extension/just.wasm: $(stat -c %s extension/just.wasm) bytes, loads with no imports"

# pack extension/ into a .vsix (no vsce, no npm)
package: wasm
    node scripts/vsix.mjs

# install the packaged extension into your VS Code
install: package
    code --install-extension "$(ls -t *.vsix | head -n1)"

# open VS Code with the extension loaded from extension/ (no install)
dev *files: wasm
    code --extensionDevelopmentPath="$PWD/extension" {{files}}

# run the local test suite (fetches test-only node packages into .build/npm on first use)
test: check check-js wasm test-core fuzz test-grammar

odin_files := 'core/*.odin wasm/*.odin tests/*.odin'
vet_flags := '-vet -strict-style -vet-tabs -disallow-do -warnings-as-errors -vet-using-param -vet-nil-deref -vet-uninitialized -vet-atomic-access'

# format all Odin code with odinfmt
fmt:
    odinfmt -w core
    odinfmt -w wasm
    odinfmt -w tests

# odin check with strict vet flags (wasm and native targets, unused procedures) and odinfmt
check:
    #!/usr/bin/env bash
    set -euo pipefail
    flags='{{vet_flags}}'
    # every package on both targets
    odin check wasm -target:freestanding_wasm32 -no-entry-point $flags -vet-packages:jcore,main
    odin check tests -no-entry-point $flags -vet-packages:jcore,tests
    # unused procedures: the core as used by the tests (its full API), the wasm entry package
    odin check tests -no-entry-point $flags -vet-unused-procedures -vet-packages:jcore
    odin check wasm -target:freestanding_wasm32 -no-entry-point $flags -vet-unused-procedures -vet-packages:main
    bad=0
    for f in {{odin_files}}; do
      if ! odinfmt "$f" | diff -q - "$f" >/dev/null; then echo "not formatted (run: just fmt): $f" >&2; bad=1; fi
    done
    if [ $bad = 0 ]; then echo "check: ok"; fi
    exit $bad

# native unit tests of the analyzer
test-core:
    odin test tests -o:speed

# robustness: prefixes, mutations and byte soup must never trap or emit bad positions
fuzz iterations='20000': wasm
    node test/fuzz.mjs {{ if path_exists(corpus) == 'true' { corpus } else { '' } }} {{iterations}}

# typecheck extension/extension.js (plain JS with JSDoc types) against the VS Code API
check-js: npm-deps
    .build/npm/node_modules/.bin/tsc --allowJs --checkJs --noEmit --strict --noUnusedLocals --target es2022 --lib es2022,dom --module commonjs --typeRoots .build/npm/node_modules/@types --types vscode extension/extension.js test/vscode-shim.d.ts

# test-only node packages, kept out of the project in .build/npm
[private]
npm-deps:
    [ -x .build/npm/node_modules/.bin/tsc ] && [ -d .build/npm/node_modules/vscode-textmate ] || npm install --silent --no-save --no-package-lock --prefix .build/npm @types/vscode@1.90.0 typescript@5 vscode-textmate vscode-oniguruma

# TextMate grammar test with VS Code's tokenizer (installs it into .build/npm)
test-grammar: npm-deps
    node test/grammar.mjs

# run the extension in a real VS Code extension host: kind is node or web (opens a window briefly)
test-host kind='node': wasm
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/ws"
    JUST_HOST_KIND={{kind}} code --wait --extensionDevelopmentPath="$PWD/extension" {{ if kind == 'web' { '--extensionDevelopmentKind=web' } else { '' } }} \
      --extensionTestsPath="$PWD/test/host" --user-data-dir="$tmp/user" --extensions-dir="$tmp/ext" \
      --disable-extensions --disable-workspace-trust --skip-welcome --skip-release-notes "$tmp/ws" >/dev/null 2>&1 || true
    if [ ! -f "$tmp/ws/report.json" ]; then echo "no report: the test did not run" >&2; exit 1; fi
    node -e 'const r = require(process.argv[1]); for (const c of r) console.log((c.ok ? "ok   " : "FAIL ") + c.name + (c.ok ? "" : "  " + JSON.stringify(c.info))); process.exit(r.every((c) => c.ok) ? 0 : 1)' "$tmp/ws/report.json"

# extract test justfiles from just's own test suite (needs JUST_SRC)
corpus:
    test -n "{{just_src}}" || { echo "set JUST_SRC to a casey/just checkout" >&2; exit 1; }
    node test/corpus.mjs "{{just_src}}" {{corpus}}

# compare our errors with the installed just binary over the corpus
differential: wasm
    node test/differential.mjs {{corpus}}

# regenerate core/tables.odin and extension/builtins.json (needs JUST_SRC)
gen-builtins:
    test -n "{{just_src}}" || { echo "set JUST_SRC to a casey/just checkout" >&2; exit 1; }
    node scripts/gen-builtins.mjs "{{just_src}}"
    odinfmt -w core/tables.odin

clean:
    rm -rf .build *.vsix
