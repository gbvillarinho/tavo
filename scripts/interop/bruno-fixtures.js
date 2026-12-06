// Regenerates the Bruno import fixtures with Bruno 4.4.0's own @usebruno/filestore: every source .bru file
// is parsed by Bruno, then written back by Bruno as .bru (classic layout) and as OpenCollection YAML, so the
// fixtures are Bruno's output rather than Tavo's assumptions.
// usage: node bruno-fixtures.js <bruno-runtime-dir> <source-dir> <out-bru-dir> <out-yml-dir>
const path = require('node:path'); const fs = require('node:fs');
const [runtime, source, outBru, outYml] = process.argv.slice(2);
const store = require(path.resolve(runtime, 'node_modules/@usebruno/filestore'));
const write = (file, text) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text); };
const config = JSON.parse(fs.readFileSync(path.join(source, 'bruno.json'), 'utf8'));
write(path.join(outBru, 'bruno.json'), JSON.stringify(config, null, 2) + '\n');
const walk = (dir, rel) => {
  for (const e of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const r = rel ? `${rel}/${e.name}` : e.name;
    if (e.isDirectory()) { walk(path.join(dir, e.name), r); continue; }
    const text = fs.readFileSync(path.join(dir, e.name), 'utf8');
    if (r === 'bruno.json') continue;
    if (r === 'collection.bru') {
      const root = store.parseCollection(text, { format: 'bru' });
      write(path.join(outBru, r), store.stringifyCollection(root, config, { format: 'bru' }));
      write(path.join(outYml, 'opencollection.yml'), store.stringifyCollection(root, config, { format: 'yml' }));
    } else if (e.name === 'folder.bru') {
      const folder = store.parseFolder(text, { format: 'bru' });
      write(path.join(outBru, r), store.stringifyFolder(folder, { format: 'bru' }));
      write(path.join(outYml, rel, 'folder.yml'), store.stringifyFolder(folder, { format: 'yml' }));
    } else if (rel === 'environments') {
      const env = store.parseEnvironment(text, { format: 'bru' });
      write(path.join(outBru, r), store.stringifyEnvironment(env, { format: 'bru' }));
      write(path.join(outYml, rel, e.name.replace(/\.bru$/, '.yml')), store.stringifyEnvironment(env, { format: 'yml' }));
    } else {
      const item = store.parseRequest(text, { format: 'bru' });
      write(path.join(outBru, r), store.stringifyRequest(item, { format: 'bru' }));
      write(path.join(outYml, r.replace(/\.bru$/, '.yml')), store.stringifyRequest(item, { format: 'yml' }));
    }
  }
};
walk(source, '');
