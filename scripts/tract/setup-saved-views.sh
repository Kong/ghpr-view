# Install mcp-ghpr dependencies so the Saved Views recorder can load the
# TypeScript MCP tool module through tsx.
set -euo pipefail
cd "$(dirname "$0")/../../mcp-ghpr"
if [ ! -d node_modules ]; then
  npm ci --no-audit --no-fund
fi
