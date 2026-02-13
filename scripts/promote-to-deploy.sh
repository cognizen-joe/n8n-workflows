#!/bin/bash
# Promote to Deploy: opens a PR from dev to deploy (or creates deploy if missing)
# Usage: ./scripts/promote-to-deploy.sh
#
# This is a facade that calls the v2 minimal implementation.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Optional: repo-guard check
if [[ -f "$SCRIPT_DIR/lib/repo-guard.sh" ]]; then
  source "$SCRIPT_DIR/lib/repo-guard.sh"
  guard_require_project_context 2>/dev/null || true
fi

# Call v2 implementation
exec "$SCRIPT_DIR/v2/promote-to-deploy.sh"
