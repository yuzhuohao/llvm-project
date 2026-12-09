#!/usr/bin/env bash
set -euo pipefail
case "${GITHUB_BASE_REF:-${MANUAL_TRACK:-}}" in
  dev-llvm15_56|main) track=main ;;
  0.59) track=0.59 ;;
  *) echo "Unsupported build track" >&2; exit 1 ;;
esac
values=$(python3 "$(dirname "$0")/resolve_versions.py" track "$track")
printf '%s\n' "$values"
if [[ -n ${GITHUB_ENV:-} ]]; then printf '%s\n' "$values" >> "$GITHUB_ENV"; fi
