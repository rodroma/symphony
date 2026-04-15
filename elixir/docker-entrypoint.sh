#!/usr/bin/env bash
set -euo pipefail

WORKFLOW_PATH="${WORKFLOW_PATH:-/app/WORKFLOW.md}"

exec /app/bin/symphony \
  --i-understand-that-this-will-be-running-without-the-usual-guardrails \
  --port "${PORT:-8080}" \
  "$WORKFLOW_PATH"
