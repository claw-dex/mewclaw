#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Usage: push_submodules.sh [SUBMODULE...]   (default: the v1 submodules)
SUBMODULES=(
  "v1/codasst"
  "v1/engagius"
  "v1/proximate"
)
if [ $# -gt 0 ]; then
  SUBMODULES=("$@")
fi

for sub in "${SUBMODULES[@]}"; do
  dir="$REPO_ROOT/$sub"
  branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD)
  echo "==> [$sub] force-pushing branch '$branch' to origin..."
  git -C "$dir" push --force-with-lease origin "$branch"
  echo "    done."
done

echo ""
echo "All submodule branches pushed."
