import { spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync, statSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
if (!process.version.startsWith('v22.23.2')) throw new Error('Use the pinned Node 22.23.2 toolchain');
const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const cwd = path.join(root, 'apps/web');
const contracts = path.join(root, 'docs/contracts');
const snapshot = JSON.parse(readFileSync(path.join(contracts, 'snapshot.json'), 'utf8'));
if (snapshot.source_repository !== 'orange-agent-server' || !/^[0-9a-f]{40}$/.test(snapshot.source_commit)) throw new Error('Committed contract source identity required');
for (const [name,source] of Object.entries({'team-governance.schema.json':'contracts/json-schema/team-governance.schema.json','team-governance.openapi.json':'contracts/openapi/team-governance.v1.json'})) {
  if(snapshot.files[name]?.source!==source)throw new Error('Missing pinned team governance contract: '+name);
}
for(const [name,source] of Object.entries({
  'model-capabilities.schema.json':'contracts/json-schema/model-capabilities.v1.json',
  'model-capabilities.pins.json':'crates/model-runtime/capability-pins/bundled.v1.json',
  'model-manifests.openapi.json':'contracts/openapi/model-manifests.v1.json',
  'model-version.v1.json':'contracts/json-schema/model-version.v1.json',
})){
  if(snapshot.files[name]?.source!==source||!/^[a-f0-9]{40}$/.test(snapshot.files[name]?.source_commit??''))throw Error('Missing fixed model capability input '+name);
}
for (const [name, entry] of Object.entries(snapshot.files)) {
  const digest = createHash('sha256').update(readFileSync(path.join(contracts, name))).digest('hex');
  if (digest !== entry.sha256) throw new Error(`Contract snapshot changed: ${name}`);
}
const npm = path.join(path.dirname(process.execPath), '../lib/node_modules/npm/bin/npm-cli.js');
const environment = { ...process.env, PATH: path.dirname(process.execPath) + path.delimiter + process.env.PATH };
for (const script of ['test', 'build']) {
  const result = spawnSync(process.execPath, [npm, 'run', script], { cwd, env: environment, stdio: 'inherit' });
  if (result.status !== 0) process.exit(result.status ?? 1);
}
const dist = path.join(cwd, 'dist');
const manifest = JSON.parse(readFileSync(path.join(dist, '.vite/manifest.json'), 'utf8'));
const initial = new Set();
function visit(key) { if (initial.has(key)) return; initial.add(key); for (const dep of manifest[key].imports ?? []) visit(dep); }
for (const [key, chunk] of Object.entries(manifest)) if (chunk.isEntry) visit(key);
const chunks = Object.entries(manifest).filter(([, item]) => item.file.endsWith('.js')).map(([key, item]) => ({ file: item.file, bytes: statSync(path.join(dist, item.file)).size, initial: initial.has(key) }));
const report = { initial_js_bytes: chunks.filter(c => c.initial).reduce((sum, c) => sum + c.bytes, 0), largest_chunk_bytes: Math.max(...chunks.map(c => c.bytes)), chunks };
writeFileSync(path.join(dist, 'bundle-report.json'), JSON.stringify(report, null, 2) + '\n');
console.log(`Bundle: initial JS ${report.initial_js_bytes} bytes; largest chunk ${report.largest_chunk_bytes} bytes`);
if (report.largest_chunk_bytes > 500000) throw new Error('JavaScript chunk exceeds 500 kB budget');
