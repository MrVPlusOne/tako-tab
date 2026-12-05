#!/bin/bash
# Runs TLC locally: run.sh <module> [cfg] [TLC args...], e.g. `run.sh MC_en MC_en_L2 -dumpTrace json /tmp/cex.json`.
# The cfg defaults to the module's own. TLA2TOOLS and JAVA point at tla2tools.jar and a Java 11+.
set -euo pipefail
cd "$(dirname "$0")"
mc=$1; shift
cfg=$mc
if [[ $# -gt 0 && $1 != -* ]]; then cfg=$1; shift; fi
JAVA=${JAVA:-java}
: "${TLA2TOOLS:?set TLA2TOOLS to the path of tla2tools.jar}"
exec "$JAVA" -XX:+UseParallelGC -Xmx${TLC_HEAP:-4g} -cp "$TLA2TOOLS" tlc2.TLC -deadlock \
  -workers ${TLC_WORKERS:-4} -metadir "${TMPDIR:-/tmp}/cotabby-model-check/$cfg-$$" -config "$cfg.cfg" "$@" "$mc.tla"
