#!/usr/bin/env node
// Packs extension/ into a .vsix: a zip holding [Content_Types].xml,
// extension.vsixmanifest and the extension files under extension/. Node only, no vsce.
//   node scripts/vsix.mjs [out.vsix]
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const root = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const ext = path.join(root, 'extension');
const pkg = JSON.parse(fs.readFileSync(path.join(ext, 'package.json'), 'utf8'));
const out = process.argv[2] || path.join(root, pkg.name + '-' + pkg.version + '.vsix');

const FILES = ['package.json', 'extension.js', 'just.wasm', 'builtins.json', 'language-configuration.json', 'syntaxes/just.tmLanguage.json', 'README.md', 'CHANGELOG.md', 'LICENSE'];
const files = FILES.filter((f) => fs.existsSync(path.join(ext, f)));
for (const f of ['package.json', 'extension.js', 'just.wasm', 'builtins.json']) {
  if (!files.includes(f)) { console.error('missing extension/' + f); process.exit(1); }
}

const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
const kind = [pkg.main && 'workspace', pkg.browser && 'web'].filter(Boolean).join(',');
const asset = (type, file) => files.includes(file) ? '    <Asset Type="' + type + '" Path="extension/' + file + '" Addressable="true" />\n' : '';
const manifest = '<?xml version="1.0" encoding="utf-8"?>\n' +
  '<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011" xmlns:d="http://schemas.microsoft.com/developer/vsx-schema-design/2011">\n' +
  '  <Metadata>\n' +
  '    <Identity Language="en-US" Id="' + esc(pkg.name) + '" Version="' + esc(pkg.version) + '" Publisher="' + esc(pkg.publisher) + '" />\n' +
  '    <DisplayName>' + esc(pkg.displayName || pkg.name) + '</DisplayName>\n' +
  '    <Description xml:space="preserve">' + esc(pkg.description || '') + '</Description>\n' +
  '    <Tags>' + esc((pkg.keywords || []).concat(['__ext_just']).join(',')) + '</Tags>\n' +
  '    <Categories>' + esc((pkg.categories || []).join(',')) + '</Categories>\n' +
  '    <GalleryFlags>Public</GalleryFlags>\n' +
  '    <Properties>\n' +
  '      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="' + esc(pkg.engines.vscode) + '" />\n' +
  '      <Property Id="Microsoft.VisualStudio.Code.ExtensionDependencies" Value="" />\n' +
  '      <Property Id="Microsoft.VisualStudio.Code.ExtensionPack" Value="" />\n' +
  '      <Property Id="Microsoft.VisualStudio.Code.ExtensionKind" Value="' + kind + '" />\n' +
  '      <Property Id="Microsoft.VisualStudio.Code.LocalizedLanguages" Value="" />\n' +
  '      <Property Id="Microsoft.VisualStudio.Services.GitHubFlavoredMarkdown" Value="true" />\n' +
  '    </Properties>\n' +
  '  </Metadata>\n' +
  '  <Installation>\n    <InstallationTarget Id="Microsoft.VisualStudio.Code" />\n  </Installation>\n' +
  '  <Dependencies />\n' +
  '  <Assets>\n' +
  '    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true" />\n' +
  asset('Microsoft.VisualStudio.Services.Content.Details', 'README.md') +
  asset('Microsoft.VisualStudio.Services.Content.Changelog', 'CHANGELOG.md') +
  asset('Microsoft.VisualStudio.Services.Content.License', 'LICENSE') +
  '  </Assets>\n' +
  '</PackageManifest>\n';

const TYPES = { '.json': 'application/json', '.js': 'application/javascript', '.wasm': 'application/wasm', '.md': 'text/markdown', '.vsixmanifest': 'text/xml', '': 'text/plain' };
const exts = new Set(['.vsixmanifest', ...files.map((f) => path.extname(f))]);
const contentTypes = '<?xml version="1.0" encoding="utf-8"?>\n<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
  [...exts].filter((e) => e).map((e) => '<Default Extension="' + e + '" ContentType="' + TYPES[e] + '" />').join('') +
  (files.includes('LICENSE') ? '<Override PartName="/extension/LICENSE" ContentType="text/plain" />' : '') + '</Types>\n';

const entries = [
  ['[Content_Types].xml', Buffer.from(contentTypes)],
  ['extension.vsixmanifest', Buffer.from(manifest)],
  ...files.map((f) => ['extension/' + f, fs.readFileSync(path.join(ext, f))]),
];

// Minimal zip writer (deflate, no zip64): local headers + central directory.
const local = [], central = [];
let offset = 0;
const DOS_TIME = 0, DOS_DATE = (1 << 5) | 1; // 1980-01-01, reproducible
for (const [name, data] of entries) {
  const nameBuf = Buffer.from(name);
  const deflated = zlib.deflateRawSync(data, { level: 9 });
  const crc = zlib.crc32(data);
  const h = Buffer.alloc(30);
  h.writeUInt32LE(0x04034b50, 0); h.writeUInt16LE(20, 4); h.writeUInt16LE(0, 6); h.writeUInt16LE(8, 8);
  h.writeUInt16LE(DOS_TIME, 10); h.writeUInt16LE(DOS_DATE, 12); h.writeUInt32LE(crc, 14);
  h.writeUInt32LE(deflated.length, 18); h.writeUInt32LE(data.length, 22); h.writeUInt16LE(nameBuf.length, 26); h.writeUInt16LE(0, 28);
  local.push(h, nameBuf, deflated);
  const c = Buffer.alloc(46);
  c.writeUInt32LE(0x02014b50, 0); c.writeUInt16LE(20, 4); c.writeUInt16LE(20, 6); c.writeUInt16LE(0, 8); c.writeUInt16LE(8, 10);
  c.writeUInt16LE(DOS_TIME, 12); c.writeUInt16LE(DOS_DATE, 14); c.writeUInt32LE(crc, 16); c.writeUInt32LE(deflated.length, 20);
  c.writeUInt32LE(data.length, 24); c.writeUInt16LE(nameBuf.length, 28); c.writeUInt32LE(offset, 42);
  central.push(c, nameBuf);
  offset += 30 + nameBuf.length + deflated.length;
}
const cdSize = central.reduce((n, b) => n + b.length, 0);
const end = Buffer.alloc(22);
end.writeUInt32LE(0x06054b50, 0); end.writeUInt16LE(entries.length, 8); end.writeUInt16LE(entries.length, 10);
end.writeUInt32LE(cdSize, 12); end.writeUInt32LE(offset, 16);
fs.writeFileSync(out, Buffer.concat([...local, ...central, end]));
console.log(path.relative(process.cwd(), out) + ': ' + entries.length + ' files, ' + (fs.statSync(out).size / 1024).toFixed(1) + ' KiB');
