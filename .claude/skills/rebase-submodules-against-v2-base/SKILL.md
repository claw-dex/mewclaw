---
name: rebase-submodules-against-v2-base
description: Rebase the v2 submodule branches onto the latest remote v2/base, then force-push. Use when the user runs /rebase-submodules-against-v2-base or asks to rebase/sync v2 submodule branches against v2/base.
tools: Bash
---

# Rebase v2 Submodules

Fetch the latest remote and rebase each v2 submodule branch onto `origin/v2/base`, then force-push it. The v1 submodules are not touched: use `rebase-submodules-against-v1-base` for those.

## Submodules

| Path | Branch |
|------|--------|
| `v2/codasst` | `v2/codasst` |

When a v2 submodule is added, add it to this table and to the commands below.

## Steps

Run from the repo root:

```bash
# 1. Fetch latest remote
git -C v2/codasst fetch origin

# 2. Check for work that would block or be missed by the rebase
git -C v2/codasst status --short --branch
git -C v2/codasst log --oneline origin/v2/base..v2/base   # only if a local v2/base branch exists

# 3. Rebase onto origin/v2/base
git -C v2/codasst rebase origin/v2/base

# 4. Force-push (name the v2 submodules: without arguments the script pushes the v1 ones)
bash scripts/push_submodules.sh v2/codasst
```

Stop and report instead of continuing when:

- Step 2 shows uncommitted changes, or a checked-out branch other than `v2/codasst`.
- Step 2 lists commits on the local `v2/base` that are not on the remote. They must be pushed to `origin/v2/base` first, otherwise the rebase leaves them out of the base. Ask the user before pushing them.
- The rebase hits a conflict. Report which submodule conflicted and which files are in conflict — do not attempt to resolve automatically.

Report the final state of each submodule: branch name, new HEAD commit, and push result.
