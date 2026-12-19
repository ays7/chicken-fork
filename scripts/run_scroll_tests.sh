#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BIN_PATH="/tmp/test_scroll_wheel"

clang -fobjc-arc -Wall -Wextra -Werror \
    -I"${ROOT_DIR}/cotvnc/Source" \
    -I"${ROOT_DIR}/cotvnc/freerdp/include" \
    -I"${ROOT_DIR}/cotvnc/freerdp/include/freerdp3" \
    -I"${ROOT_DIR}/cotvnc/freerdp/include/winpr3" \
    "${SCRIPT_DIR}/tests/test_scroll_wheel.m" \
    -framework Foundation \
    -framework CoreGraphics \
    -o "${BIN_PATH}"

"${BIN_PATH}"
rm -f "${BIN_PATH}"
