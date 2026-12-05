#!/usr/bin/env sh
# Build opm. Usage: ./build.sh [extra odin flags]
set -e
cd "$(dirname "$0")"
odin build src -out:opm -o:speed -vet-unused "$@"
echo "built ./opm"
