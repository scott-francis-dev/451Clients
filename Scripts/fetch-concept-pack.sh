#!/bin/bash
#
# Fetch the bundled Wikidata concept pack from the corpus machine.
#
# The pack is 63 MB and is rebuilt whenever Wikidata is refreshed, so it is deliberately NOT in
# git: each rebuild would add another 63 MB blob to history permanently, and the file is fully
# derived — `pack-build.sh` on thing0 regenerates it from the dump in about half an hour.
#
# Build it there with:
#   packbuild --edges p279.tsv --subjects-out interior.txt
#   wdlabels  --dump latest-truthy.nt.gz --out pack/ --subjects interior.txt
#   packbuild --edges p279.tsv --labels pack/labels.tsv --aliases pack/aliases.tsv \
#             --out pack/concepts.sqlite
#
# A build without the pack is a legitimate configuration: `SQLiteConceptStore.bundled()` returns
# nil and concept tagging is simply off. It is not an error and must not be treated as one.
set -eu

HOST="${CONCEPT_PACK_HOST:-451p@192.168.0.200}"
KEY="${CONCEPT_PACK_KEY:-$HOME/.ssh/id_ed25519}"
REMOTE="${CONCEPT_PACK_PATH:-/Volumes/Lake/data/wikidata/pack/concepts.sqlite}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/Common/Resources/ConceptPack"

mkdir -p "$DEST"
echo "fetching $HOST:$REMOTE"
scp -i "$KEY" -o IdentitiesOnly=yes "$HOST:$REMOTE" "$DEST/concepts.sqlite"

echo
sqlite3 "$DEST/concepts.sqlite" "SELECT key || ' = ' || value FROM meta;"
echo
ls -lh "$DEST/concepts.sqlite"
