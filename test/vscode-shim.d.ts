// Lets tsc --checkJs type extension.js without @types/node: only 'vscode' is required.
declare function require(id: 'vscode'): typeof import('vscode');
declare var module: { exports: unknown };
