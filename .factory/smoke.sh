#!/usr/bin/env bash
set -euo pipefail

mkdir -p .verification/evidence
log=".verification/evidence/factory-$(date -u +%Y%m%dT%H%M%SZ).log"
for t in tests/*.sh; do
  echo "== $t" | tee -a "$log"
  bash "$t" 2>&1 | tee -a "$log"
done
echo "All tests passed." | tee -a "$log"
