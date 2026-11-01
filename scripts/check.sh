#!/usr/bin/env bash
# Type-check (luau-lsp, Roblox definitions) + unit tests (luau CLI).
# Requires: rojo, luau, luau-lsp on PATH (or TOOLS_DIR pointing at them) and the Roblox
# definitions file at $TOOLS_DIR/globalTypes.d.luau.
set -euo pipefail
cd "$(dirname "$0")/.."
TOOLS_DIR="${TOOLS_DIR:-.tools}"
export PATH="$TOOLS_DIR:$PATH"
rojo sourcemap default.project.json -o sourcemap.json
luau-lsp analyze --platform=roblox --sourcemap=sourcemap.json \
  --definitions="$TOOLS_DIR/globalTypes.d.luau" --flag:LuauSolverV2=false src tests
luau tests/run.luau
