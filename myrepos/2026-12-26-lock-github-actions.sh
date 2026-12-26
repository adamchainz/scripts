#!/bin/zsh
setopt err_exit no_unset pipe_fail

# Lock GitHub Actions with a workflow lockfile, per:
# https://hugovk.dev/blog/2026/lock-github-actions/
#
# Requires: gh extension install github/gh-actions-lock

git diff --exit-code
git switch main
git pull

workflows=(.github/workflows/*.(yml|yaml)(N.))
if (( ! $#workflows )); then
    echo "No GitHub Actions workflows found."
    exit 0
fi

if [[ -f .github/workflows/actions.lock ]]; then
    echo "Already using an actions lockfile."
    exit 0
fi

git switch -c lock_github_actions

# Replace hash pins with tags and write .github/workflows/actions.lock
gh actions-lock --no-interactive

git add .github/workflows
git commit -m "Lock GitHub Actions

Use a [workflow lockfile](https://docs.github.com/en/actions/concepts/security/workflow-dependency-lockfiles), per [Hugo VK’s post](https://hugovk.dev/blog/2026/lock-github-actions/)."

git push
gh pr create --fill
sleep 1
gh pr merge --squash --delete-branch --auto
