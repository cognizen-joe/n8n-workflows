#!/bin/bash
# Start Work Helper: creates and pushes a short-lived branch off origin/dev
# Usage: ./scripts/start-work.sh [--type feature|infra|chore|docs|fix] [--name short-desc]
#
# This is a facade that calls the v2 minimal implementation.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TYPE="feature"
NAME=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --type) TYPE="$2"; shift 2;;
    --name) NAME="$2"; shift 2;;
    --help|-h)
      echo "Usage: $0 [--type feature|infra|chore|docs|fix] [--name short-desc]"
      echo "Types: feature, infra, chore, docs, fix"
      exit 0;;
    *) echo "Unknown arg: $1"; exit 1;;
  esac
done

if [[ -z "$NAME" ]]; then
  echo -n "Short description (kebab-case): "; read -r NAME
  [[ -z "$NAME" ]] && echo "Name required" && exit 1
fi

# Call v2 implementation
exec "$SCRIPT_DIR/v2/start-work.sh" "$TYPE" "$NAME"
