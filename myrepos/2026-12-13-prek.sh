#!/bin/zsh
set -eu

# Migrate from pre-commit + pre-commit.ci to prek running on GitHub Actions.
# Requires prek installed locally, e.g. `uv tool install prek`.

if ! command -v prek >/dev/null; then
    echo "prek not found, install it with: uv tool install prek"
    exit 1
fi

git diff --exit-code
git switch main
git pull

if [ ! -f .pre-commit-config.yaml ]; then
    echo "No .pre-commit-config.yaml, nothing to do."
    exit 0
fi

if rg -q -F 'j178/prek-action@' .github/workflows/main.yml; then
    echo "Already running prek on GitHub Actions, nothing to do."
    exit 0
fi

# Remove pre-commit.ci configuration. prek ignores it, and any hooks that it
# skipped, like cargo-clippy, can run on GitHub Actions.

if rg -q '^  skip:' .pre-commit-config.yaml; then
    had_skips=1
else
    had_skips=0
fi
sd --across '\Aci:\n(?: .*\n)*\n' '' .pre-commit-config.yaml

# GitHub Actions runners install Rust toolchains with the minimal profile, so
# ensure a pinned toolchain includes the components that cargo hooks need.

if [ -f rust-toolchain.toml ] \
    && rg -q 'entry: cargo (fmt|clippy)' .pre-commit-config.yaml \
    && ! rg -q '^components' rust-toolchain.toml; then
    echo 'components = ["clippy", "rustfmt"]' >> rust-toolchain.toml
fi

# Add prek job after tests job, and require it to pass via the coverage job,
# or the release job when there's no coverage job.
# prek-action bundles checksums for known prek versions, so 'latest-known'
# pins prek with the action, and gha-update upgrades both together.

uvx python -c '
import re
import sys

path = ".github/workflows/main.yml"
prek_action = sys.argv[1]

with open(path) as f:
    text = f.read()


def job_spans(text):
    lines = text.splitlines(keepends=True)
    jobs_index = lines.index("jobs:\n")
    spans = {}
    offset = sum(len(line) for line in lines[: jobs_index + 1])
    current = None
    for line in lines[jobs_index + 1 :]:
        if re.match(r"\S", line):
            break
        if match := re.fullmatch(r"  ([A-Za-z0-9_-]+):\s*\n", line):
            current = match[1]
            spans[current] = [offset, offset]
        if current is not None:
            spans[current][1] = offset + len(line)
        offset += len(line)
    return spans


def edit_job(text, job, pattern, replacement):
    start, end = job_spans(text)[job]
    block, count = re.subn(pattern, replacement, text[start:end], flags=re.MULTILINE)
    if count != 1:
        sys.exit(f"Expected one match for {pattern!r} in {job} job, found {count}.")
    return text[:start] + block + text[end:]


checkout = re.search(r"uses: (actions/checkout@.*)\n", text)[1]
prek_job = f"""\
  prek:
    name: prek
    runs-on: ubuntu-24.04

    permissions:
      contents: read

    steps:
    - uses: {checkout}
      with:
        persist-credentials: false

    - uses: {prek_action}
      with:
        prek-version: latest-known

"""

spans = job_spans(text)
if "tests" not in spans:
    sys.exit("No tests job found.")
job_names = list(spans)
tests_index = job_names.index("tests")
if tests_index + 1 < len(job_names):
    insert_at = spans[job_names[tests_index + 1]][0]
    text = text[:insert_at] + prek_job + text[insert_at:]
else:
    text = text.rstrip("\n") + "\n\n" + prek_job.rstrip("\n") + "\n"

if "coverage" in spans:
    text = edit_job(text, "coverage", r"^    needs: (?:tests|\[tests\])$", "    needs: [tests, prek]")
    text = edit_job(
        text,
        "coverage",
        r"^    - name: Check all test jobs passed\n      if: needs\.tests\.result != (.success.)$",
        r"    - name: Check all test and prek jobs passed\n      if: needs.tests.result != \1 || needs.prek.result != \1",
    )
elif "release" in spans:
    text = edit_job(text, "release", r"^    needs: (?:tests|\[tests)", "    needs: [tests, prek")
    text = text.replace("needs: [tests, prek\n", "needs: [tests, prek]\n")

with open(path, "w") as f:
    f.write(text)
' 'j178/prek-action@ffc18817213fd6a7359ef0c4a8f3bcbc1590bee2 # v3.1.2'

# Update README badge

for readme in README.(rst|md)(N); do
    sd --across -F \
'.. image:: https://img.shields.io/badge/pre--commit-enabled-brightgreen?logo=pre-commit&logoColor=white&style=for-the-badge
   :target: https://github.com/pre-commit/pre-commit
   :alt: pre-commit' \
'.. image:: https://img.shields.io/badge/prek-enabled-brightgreen?style=for-the-badge
   :target: https://github.com/j178/prek
   :alt: prek' \
    "$readme"
    sd -F \
'[![pre-commit](https://img.shields.io/badge/pre--commit-enabled-brightgreen?logo=pre-commit&logoColor=white&style=for-the-badge)](https://github.com/pre-commit/pre-commit)' \
'[![prek](https://img.shields.io/badge/prek-enabled-brightgreen?style=for-the-badge)](https://github.com/j178/prek)' \
    "$readme"
done

# Check all hooks pass before committing, including any previously skipped
# on pre-commit.ci.

prek install --force
prek run --all-files

# Commit

message="Migrate from pre-commit to prek

[prek](https://prek.j178.dev/) is a faster reimplementation of pre-commit, compatible with its configuration. Run it in a new GitHub Actions job, rather than on pre-commit.ci, and require it to pass alongside the tests."
if [ $had_skips = 1 ]; then
    message+="

This also runs the hooks that pre-commit.ci skipped, since the GitHub Actions runner has the necessary tools."
fi

git switch -c prek
git commit -a -n -m "$message"

# Separate commands, rather than chained with &&, so set -e stops the script
# before changing any GitHub settings if pushing or creating the PR fails.
git push
gh pr create --fill

# Update required checks: prek runs via coverage job, or directly without one

gh-branch-protection-checks.py remove main 'pre-commit.ci - pr'
if ! rg -q '^  coverage:$' .github/workflows/main.yml; then
    gh-branch-protection-checks.py add main 'prek'
fi

sleep 1
gh pr merge --squash --delete-branch --auto

# Remove repository from pre-commit.ci GitHub App installation

installation_id=$(gh api user/installations --jq '.installations[] | select(.app_slug == "pre-commit-ci") | .id')
repo_id=$(gh api 'repos/{owner}/{repo}' --jq .id)
if ! gh api --method DELETE --silent "user/installations/$installation_id/repositories/$repo_id"; then
    echo "⚠️ Remove this repository from pre-commit.ci manually: https://github.com/settings/installations/$installation_id"
fi
