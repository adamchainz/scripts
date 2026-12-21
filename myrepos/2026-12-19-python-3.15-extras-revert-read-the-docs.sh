#!/bin/zsh
setopt err_exit no_unset pipe_fail

# Back out the Read the Docs change from 2026-12-18-python-3.15-extras.sh,
# since Read the Docs doesn't support Python 3.15 yet. Fix the
# python_3.15_extras PR if it's still open, else fix main with a new PR.

git diff --exit-code
git switch main
git pull

main_rtd_files=(.readthedocs.(yml|yaml)(N.))
if (( ! $#main_rtd_files )); then
    echo "No Read the Docs config on main, nothing to do."
    exit 0
fi

rtd_on_315() {
    local rtd_files=(.readthedocs.(yml|yaml)(N.))
    (( $#rtd_files )) && rg -q -F 'python: "3.15"' $rtd_files
}

branch=python_3.15_extras

# The PR deletes its branch when it merges, so the branch existing on the
# remote means the PR hasn't merged yet.
if git ls-remote --exit-code --heads origin $branch >/dev/null; then
    git fetch origin $branch
    git switch -C $branch origin/$branch
    if ! rtd_on_315; then
        echo "PR doesn't change Read the Docs, nothing to do."
        git switch main
        exit 0
    fi

    sd -F 'python: "3.15"' 'python: "3.14"' .readthedocs.(yml|yaml)(N.)
    git commit -a -m "Keep Read the Docs on Python 3.14

Read the Docs doesn't support Python 3.15 yet."

    # Drop "Read the Docs" from the PR title, which becomes the squash commit
    # message, e.g. "Upgrade prek hooks, coverage, Read the Docs, and issue
    # template to Python 3.15".
    title=$(gh pr view $branch --json title --jq .title)
    if [[ $title != 'Upgrade '*' to Python 3.15' ]]; then
        git push
        echo "Unexpected PR title, edit it by hand: $title"
        exit 0
    fi
    list=${${title#Upgrade }% to Python 3.15}
    # Normalize "a, b, and c" and "a and b" to "a, b, c", split on ", " with
    # (s:, :), then remove elements matching a pattern with :#
    list=${list//, and /, }
    list=${list// and /, }
    parts=(${${(s:, :)list}:#Read the Docs})

    if (( ! $#parts )); then
        gh pr close $branch --delete-branch \
            --comment "Read the Docs doesn't support Python 3.15 yet, and that was the only change."
        git switch main
        git branch -D $branch
        exit 0
    fi

    if (( $#parts > 2 )); then
        summary="${(j:, :)parts[1,-2]}, and $parts[-1]"
    elif (( $#parts == 2 )); then
        summary="$parts[1] and $parts[2]"
    else
        summary=$parts[1]
    fi

    git push
    gh pr edit $branch --title "Upgrade $summary to Python 3.15"
else
    if ! rtd_on_315; then
        echo "Read the Docs not on Python 3.15, nothing to do."
        exit 0
    fi

    if git ls-remote --exit-code --heads origin read_the_docs_python_3.14 >/dev/null; then
        echo "Fix PR already open."
        exit 0
    fi

    git switch -c read_the_docs_python_3.14
    sd -F 'python: "3.15"' 'python: "3.14"' .readthedocs.(yml|yaml)(N.)
    git commit -a -m "Build documentation on Python 3.14

Read the Docs doesn't support Python 3.15 yet."

    git push
    gh pr create --fill
    sleep 1
    gh pr merge --squash --delete-branch --auto
fi
