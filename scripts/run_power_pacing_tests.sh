#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_PATH="/tmp/test_power_pacing"

clang -fobjc-arc -Wall -Wextra -Werror \
    -I"${ROOT_DIR}/cotvnc/Source" \
    "${SCRIPT_DIR}/tests/test_power_pacing.m" \
    -framework Foundation \
    -o "${BIN_PATH}"

"${BIN_PATH}"
rm -f "${BIN_PATH}"
