#!/bin/zsh
set -eu

git diff --exit-code
git switch main
git pull

if git show-ref --verify --quiet refs/heads/sphinx_llm; then
    echo "sphinx_llm branch already exists." >&2
    exit 1
fi

if [ ! -f docs/conf.py ]; then
    echo "docs/conf.py not found, not using Sphinx."
    exit 0
fi

if rg -q 'sphinx_llm' docs/conf.py; then
    echo "sphinx-llm already set up, nothing to do."
    exit 0
fi

if ! rg -q '^docs = \[' pyproject.toml; then
    echo "No docs dependency group in pyproject.toml, not migrating."
    exit 0
fi

# Install

uv add --quiet --group docs 'sphinx-llm>=1.1.0'

# Activate the extension, generating llms.txt, Markdown versions of each page,
# and llms-full.txt

python3 << 'PYTHON'
import re
import sys
from pathlib import Path

conf_py = Path("docs/conf.py")
text = conf_py.read_text()

match = re.search(r"(?ms)^extensions = \[\n(.*?)^\]\n", text)
if match is None:
    sys.exit("Unrecognized extensions list in docs/conf.py, not migrating.")

# Insert in sorted order, before the first entry that sorts after it
extension = "sphinx_llm.txt"
lines = match[1].splitlines(keepends=True)
index = len(lines)
for i, line in enumerate(lines):
    entry = re.fullmatch(r' +"([^"]+)",\n', line)
    if entry and entry[1] > extension:
        index = i
        break
lines.insert(index, f'    "{extension}",\n')

new_text = text[: match.start(1)] + "".join(lines) + text[match.end(1) :]

# sphinx-markdown-builder 0.6.11 cannot convert generic admonitions (with a
# custom title) or abbreviations (like the keyword-only '*' in signatures),
# and warns. sphinx-llm preserves their source text, so silence those
# warnings to keep fail_on_warning working. Fixed on sphinx-markdown-builder's
# main branch (#64, #93), so drop this once that's released.
options = (
    "llms_txt_full_build = True\n"
    "llms_txt_suppress_unknown_node_warnings = [\n"
    '    # Remove after the sphinx-markdown-builder release following 0.6.11.\n'
    '    "abbreviation",\n'
    '    "admonition",\n'
    "]\n"
)
# By default the description is the project's whole readme, badges and all.
# Use the one-line summary instead.
if "pyproject_toml_data = " in text:
    options = (
        'llms_txt_description = pyproject_toml_data["project"]["description"]\n'
        + options
    )

# Add at the end of the file, with two blank lines after a top-level function
# or class, as Black and Ruff format require, else one like other sections.
new_text = new_text.rstrip("\n") + "\n"
last_top_level = re.findall(r"(?m)^\S.*$", new_text)[-1]
if re.match(r"(async def|def|class) ", last_top_level):
    separator = "\n\n"
else:
    separator = "\n"
new_text += (
    separator
    + "# -- Options for sphinx-llm -------------------------------------------\n"
    + "\n"
    + options
)

conf_py.write_text(new_text)
PYTHON

# Check the docs build cleanly, as Read the Docs does with fail_on_warning

rm -rf docs/_build
uv run --group docs sphinx-build -W -b html docs docs/_build/html
test -f docs/_build/html/llms.txt
test -f docs/_build/html/llms-full.txt
test -f docs/_build/html/index.html.md
echo "📄 Start of llms.txt:"
head -n 5 docs/_build/html/llms.txt
rm -rf docs/_build

pre-commit run --all-files >/dev/null 2>/dev/null || true

# Commit

git add --update
git switch -c sphinx_llm
git commit -m "Generate llms.txt with sphinx-llm

Following adamchainz/django-mcpz#23, add [sphinx-llm](https://github.com/NVIDIA/sphinx-llm) to the docs build. It generates an [llms.txt](https://llmstxt.org/) index, a Markdown version of every page, and \`llms-full.txt\` containing the whole documentation, so LLM-based tools can read the docs without parsing HTML."

git push
sleep 1
gh pr create --fill
sleep 1
gh pr merge --squash --delete-branch --auto
