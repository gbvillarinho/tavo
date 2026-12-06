// Reads an exported OpenCollection directory with Bruno 4.4.0's own @usebruno/filestore reader, classifying files
// as Bruno's mount.js does, and prints the parsed collection as JSON (uids removed) for comparison.
// usage: node bruno-parse.js <bruno-runtime-dir> <collection-dir>
const path = require('node:path'); const fs = require('node:fs');
const store = require(path.join(process.argv[2], 'node_modules/@usebruno/filestore'));
const root = process.argv[3];
const strip = (v) => JSON.parse(JSON.stringify(v, (k, x) => (k === 'uid' ? undefined : x)));
(async () => {
  const out = { collection: null, folders: {}, requests: {}, environments: {} };
  const walk = async (dir, rel) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      const r = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) { await walk(path.join(dir, e.name), r); continue; }
      const text = fs.readFileSync(path.join(dir, e.name), 'utf8');
      if (r === 'opencollection.yml') out.collection = strip(await store.parseCollection(text, { format: 'yml' }));
      else if (e.name === 'folder.yml') out.folders[r] = strip(await store.parseFolder(text, { format: 'yml' }));
      else if (rel === 'environments') { const env = await store.parseEnvironment(text, { format: 'yml' }); env.name = e.name.replace(/\.yml$/, ''); out.environments[r] = strip(env); }
      else if (e.name.endsWith('.yml')) out.requests[r] = strip(await store.parseRequest(text, { format: 'yml' }));
    }
  };
  await walk(root, '');
  console.log(JSON.stringify(out, null, 1));
})().catch((e) => { console.error('PARSE FAILED', e); process.exit(1); });
