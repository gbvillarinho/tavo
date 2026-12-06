#!/bin/sh
# Prepares Bruno's own collection reader (@usebruno/filestore and its dependencies) from the installed
# Bruno.app, read-only, into build/interop/bruno-reader, for the opt-in Bruno export test:
#   scripts/interop/bruno-reader.sh && TAVO_BRUNO_READER=build/interop/bruno-reader make test
# Needs Node and python3. Nothing is downloaded; the app bundle is not modified.
set -eu
cd "$(dirname "$0")/../.."
app="${BRUNO_APP:-/Applications/Bruno.app}"
archive="$app/Contents/Resources/app.asar"
[ -f "$archive" ] || { echo "Bruno not found at $app (set BRUNO_APP)." >&2; exit 1; }
command -v node >/dev/null || { echo "Node is needed to run Bruno's reader." >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[ "$version" = "4.4.0" ] || echo "warning: verified against Bruno 4.4.0; found $version." >&2
out="$PWD/build/interop/bruno-reader"
rm -rf "$out"
mkdir -p "$out"
for package in @usebruno/filestore @usebruno/common @usebruno/lang ajv ajv-formats dotenv lodash lodash-es \
    lodash.camelcase lodash.escaperegexp lodash.includes lodash.isboolean lodash.isequal lodash.isinteger \
    lodash.isnumber lodash.isplainobject lodash.isstring lodash.once nanoid ohm-js yaml; do
    python3 -I scripts/interop/asar.py "$archive" extract "/node_modules/$package/" "$out"
done
cp scripts/interop/bruno-parse.js "$out/"
echo "export TAVO_BRUNO_READER=$out"
