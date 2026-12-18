#!/bin/zsh
setopt err_exit no_unset pipe_fail

# Move the extra places that pick a single Python version to Python 3.15:
# prek hooks, the coverage job, Read the Docs builds, the issue template
# placeholder, and example projects.
# Run after 2026-08-13-support-python-3.15.sh.
# Requires prek installed locally, e.g. `uv tool install prek`.

if ! command -v prek >/dev/null; then
    echo "prek not found, install it with: uv tool install prek"
    exit 1
fi

git diff --exit-code
git switch main
git pull

if ! rg -q -F 'max_supported_python = "3.15"' pyproject.toml; then
    echo "Python 3.15 not supported yet, skipping."
    exit 0
fi

old='3\.1[0-4]'
# Names of the things upgraded, for the commit message
upgraded=()

changed() { ! git diff --quiet -- "$@" }

for config in .pre-commit-config.yaml(N.); do
    sd "(python: python)$old\b" '${1}3.15' $config
    changed $config && upgraded+=('prek hooks')
done

for workflow in .github/workflows/main.yml(N.); do
    # Only the coverage job, whose indented lines continue until the next job
    sd --across "(\n  coverage:\n(?:(?:    .*)?\n)*?\s+python-version: )'$old'" "\${1}'3.15'" $workflow
    changed $workflow && upgraded+=(coverage)
done

for rtd in .readthedocs.(yml|yaml)(N.); do
    sd "(python: \")$old\"" '${1}3.15"' $rtd
    changed $rtd && upgraded+=('Read the Docs')
done

for template in .github/ISSUE_TEMPLATE/*.(yml|yaml)(N.); do
    sd "(placeholder: )$old\.\d+\b" '${1}3.15.0' $template
    changed $template && upgraded+=('issue template')
done

if [[ -d example ]]; then
    # e.g. "Python 3.14", "python3.14 -m pip", AWS Lambda "Runtime: python3.14"
    pattern="([Pp]ython ?)$old\b"
    # rg exits 1 for no matches, which is fine, but 2 for errors
    examples=(${(f)"$(rg -l $pattern example || (( $? == 1 )))"})
    if (( $#examples )); then
        sd $pattern '${1}3.15' $examples
        upgraded+=('example project')
    fi
fi

if (( ! $#upgraded )); then
    echo "Nothing to upgrade."
    exit 0
fi

prek run --all-files

# Join as "a, b, and c", with (j:, :) to join with a separator, and [1,-2]
# to slice all but the last element.
if (( $#upgraded > 1 )); then
    summary="${(j:, :)upgraded[1,-2]}, and $upgraded[-1]"
    (( $#upgraded == 2 )) && summary="$upgraded[1] and $upgraded[2]"
else
    summary=$upgraded[1]
fi

git switch -c python_3.15_extras
git commit -a -m "Upgrade $summary to Python 3.15"

git push
gh pr create --fill
sleep 1
gh pr merge --squash --delete-branch --auto
