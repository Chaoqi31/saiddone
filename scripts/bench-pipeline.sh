#!/usr/bin/env bash
# Frozen Release-mode benchmark harness for SaidDone's Input -> Intermediate -> Output pipeline.
# Enforces Release (-c release) optimization, checks host load, verifies error count == 0 and work counts.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "=== Host Environment ==="
echo "Date: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "Commit: $(git rev-parse --short HEAD)"
echo "CPU: $(sysctl -n machdep.cpu.brand_string) ($(sysctl -n hw.ncpu) cores)"
echo "Load: $(uptime)"
echo "========================"

SAIDDONE_BENCH=1 SAIDDONE_BENCH_RUNS="${SAIDDONE_BENCH_RUNS:-9}" \
  ./scripts/test.sh -c release --filter PipelineBenchmarkTests "$@"
