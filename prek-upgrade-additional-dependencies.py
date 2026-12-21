#!/usr/bin/env uv run --script --no-project
# /// script
# requires-python = ">=3.14"
# dependencies = [
#   "packaging",
#   "pyyaml",
# ]
# ///
"""
Upgrade pinned Python packages in additional_dependencies of a
pre-commit/prek config, e.g. "black==25.1.0". `prek update` only upgrades hook
revisions, not these.

Versions are resolved with `uv pip compile`, so uv's configuration applies,
such as an `exclude-newer` cooldown in ~/.config/uv/uv.toml, and they're
resolved for the Python version that each hook runs on.

The config file is parsed to find each dependency's exact position, and only
the version text is replaced, so formatting and comments are preserved.
Only exact "==" pins are upgraded. Other specifiers and non-Python
dependencies, such as npm "name@version", are left alone.
"""

import argparse
import subprocess
import sys
from functools import cache
from pathlib import Path

import yaml
from packaging.requirements import InvalidRequirement, Requirement
from packaging.utils import canonicalize_name
from packaging.version import Version


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.add_argument("path", nargs="?", default=".pre-commit-config.yaml", type=Path)
    args = parser.parse_args(argv)

    path: Path = args.path
    if not path.exists():
        print(f"{path} not found, nothing to upgrade.")
        return 0

    text = path.read_text()
    # (start, end, replacement) spans of text to replace
    edits: list[tuple[int, int, str]] = []
    for node, python_version in pinned_dependency_nodes(yaml.compose(text)):
        old_text = text[node.start_mark.index : node.end_mark.index]
        requirement = Requirement(node.value)
        (specifier,) = requirement.specifier
        latest = latest_version(requirement.name, python_version)
        if latest is None or Version(latest) <= Version(specifier.version):
            continue
        print(f"{requirement.name}: {specifier.version} -> {latest}")
        # Replace the last occurrence, after "==", keeping any quotes and spacing
        before, _, after = old_text.rpartition(specifier.version)
        edits.append(
            (node.start_mark.index, node.end_mark.index, before + latest + after)
        )

    # Apply from the end, so earlier positions stay valid
    for start, end, replacement in sorted(edits, reverse=True):
        text = text[:start] + replacement + text[end:]
    if edits:
        path.write_text(text)
    return 0


def pinned_dependency_nodes(root: yaml.Node | None):
    """
    Yield (node, python_version) for each additional_dependencies entry
    pinned with a single "==".
    """
    if not isinstance(root, yaml.MappingNode):
        return
    config = mapping(root)
    default_python = python_version_of(
        mapping(config["default_language_version"]).get("python")
        if "default_language_version" in config
        else None
    )
    repos = config.get("repos")
    for repo in repos.value if isinstance(repos, yaml.SequenceNode) else []:
        hooks = mapping(repo).get("hooks")
        for hook in hooks.value if isinstance(hooks, yaml.SequenceNode) else []:
            hook_map = mapping(hook)
            deps = hook_map.get("additional_dependencies")
            if not isinstance(deps, yaml.SequenceNode):
                continue
            python_version = (
                python_version_of(hook_map.get("language_version")) or default_python
            )
            for dep in deps.value:
                if not isinstance(dep, yaml.ScalarNode):
                    continue
                try:
                    requirement = Requirement(dep.value)
                except InvalidRequirement:
                    continue  # e.g. npm "name@version"
                specifiers = list(requirement.specifier)
                if (
                    requirement.url is None
                    and len(specifiers) == 1
                    and specifiers[0].operator == "=="
                ):
                    yield dep, python_version


def mapping(node: yaml.Node) -> dict[str, yaml.Node]:
    if not isinstance(node, yaml.MappingNode):
        return {}
    return {
        key.value: value
        for key, value in node.value
        if isinstance(key, yaml.ScalarNode)
    }


def python_version_of(node: yaml.Node | None) -> str | None:
    """e.g. "python3.15" -> "3.15"."""
    if not isinstance(node, yaml.ScalarNode):
        return None
    version = node.value.removeprefix("python")
    return version if version[:1].isdigit() else None


@cache
def latest_version(name: str, python_version: str | None) -> str | None:
    command = [
        "uv",
        "pip",
        "compile",
        "--quiet",
        "--no-deps",
        "--no-header",
        "--no-annotate",
    ]
    if python_version:
        command += ["--python-version", python_version]
    result = subprocess.run(
        [*command, "-"],
        input=name,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        print(
            f"{name}: could not resolve latest version:\n{result.stderr}",
            file=sys.stderr,
        )
        return None
    for line in result.stdout.splitlines():
        try:
            requirement = Requirement(line)
        except InvalidRequirement:
            continue
        if canonicalize_name(requirement.name) == canonicalize_name(name):
            (specifier,) = requirement.specifier
            return specifier.version
    return None


if __name__ == "__main__":
    raise SystemExit(main())
