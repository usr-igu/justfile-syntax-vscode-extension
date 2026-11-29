# Justfile syntax support

Language support for [just](https://github.com/casey/just) justfiles.

- **Highlighting**: a TextMate grammar (recipe bodies highlighted as shell, `{{ }}` interpolations everywhere) refined by semantic tokens from the parser (recipes, variables, parameters, builtins, settings, attributes, modules).
- **Diagnostics**: the lexer and parser are ports of just's own, so syntax errors read like just's (`expected ':=', but found ...`). Also invalid escapes, attribute misuse, duplicate parameters and settings. Undefined variables and recipes are warnings, only in files that cannot see definitions from elsewhere (`just.diagnostics.undefinedNames`).
- **Outline, folding, go to definition, find references, highlights, rename** for recipes, aliases, variables, parameters, functions and modules.
- **Hover and completion** with documentation for every builtin function, setting, attribute and constant, and **signature help** for function calls.

A typical justfile is analysed in well under a millisecond, on every edit.

## Settings

| Setting | Default | |
|---|---|---|
| `just.diagnostics.enabled` | `true` | Report problems just would reject. |
| `just.diagnostics.undefinedNames` | `auto` | `off`, `auto` (only in files named justfile without `import`), `always`. |
| `just.trace` | `false` | Log analysis timings to the *Just* output channel. |
