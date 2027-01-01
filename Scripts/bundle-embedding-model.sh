#!/bin/bash
#
# Put the query embedding model inside thesis, for testing search against Server451.
#
# bge-small-en-v1.5 as Core ML (77 MB): the model every corpus was embedded with, so the device
# makes the same query vector the server would. With it, the margin's draft is embedded on the
# device and only the vector is sent (RemoteResearchIndex); without it, thesis doesn't register
# the remote index and the margin works as before.
#
# Not in git, like the concept pack: 77 MB of derived weights. Whether it is downloaded from
# Hugging Face at first use instead is still open.
#
# Source: EMBEDDING_MODEL_DIR, default Server451's models on Lake (the `.mlpackage` and its
# `vocab.txt`; not `compiled/`, which the app makes itself on first launch).
set -eu

SRC="${EMBEDDING_MODEL_DIR:-/Volumes/Lake/Server451/artifacts/models}"
DEST="$(cd "$(dirname "$0")/.." && pwd)/thesis/Resources/EmbeddingModel.bundle"

for f in bge-small-en-v1.5.mlpackage bge-small-en-v1.5.vocab.txt; do
    [ -e "$SRC/$f" ] || { echo "missing $SRC/$f" >&2; exit 1; }
done

rm -rf "$DEST"
mkdir -p "$DEST"
cp -R "$SRC/bge-small-en-v1.5.mlpackage" "$DEST/"
cp "$SRC/bge-small-en-v1.5.vocab.txt" "$DEST/"
du -sh "$DEST"
