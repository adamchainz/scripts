#!/usr/bin/env uv run --script --no-project
# /// script
# requires-python = ">=3.14"
# dependencies = [
#   "packaging",
#   "pyyaml",
# ]
# ///
"""
Upgrade GitHub Actions referenced by version tag in workflows, e.g.
"actions/checkout@v6.0.2", to their latest releases. For repos with a
workflow lockfile, run `gh actions-lock` afterwards to lock the new versions.

Releases newer than uv's `exclude-newer` setting are skipped, so actions get
the same cooldown as Python dependencies.

Release lists are cached for an hour in the user cache directory, with a lock
per action, so running this across many repos in parallel fetches each action
once.

Only refs that are versions are upgraded. SHA pins, branches, local actions,
and Docker images are left alone. Workflow files are parsed to find each
`uses:` value, and only the version text is replaced, so formatting and
comments are preserved.
"""

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
import time
from datetime import UTC, datetime, timedelta
from functools import cache
from pathlib import Path

import tomllib
import yaml
from packaging.version import InvalidVersion, Version

CACHE_TTL = timedelta(hours=1)
CACHE_DIR = (
    Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    / "gh-upgrade-actions"
)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.parse_args(argv)

    workflows_dir = Path(".github/workflows")
    paths = sorted([*workflows_dir.glob("*.yml"), *workflows_dir.glob("*.yaml")])
    if not paths:
        print("No workflows found, nothing to upgrade.")
        return 0

    cutoff = exclude_newer_cutoff()
    status = 0
    for path in paths:
        text = path.read_text()
        try:
            root = yaml.compose(text)
        except yaml.YAMLError as exc:
            print(f"{path}: could not parse, skipping:\n{exc}", file=sys.stderr)
            status = 1
            continue
        upgrade_workflow(path, text, root, cutoff)
    return status


def upgrade_workflow(
    path: Path, text: str, root: yaml.Node | None, cutoff: datetime | None
) -> None:
    # (start, end, replacement) spans of text to replace
    edits: list[tuple[int, int, str]] = []
    for node in uses_nodes(root):
        action, sep, ref = node.value.partition("@")
        if not sep or action.startswith(("./", "$/", "docker://")):
            continue
        current = parse_version(ref)
        if current is None:
            continue  # SHA pin or branch
        owner, _, rest = action.partition("/")
        repo = rest.partition("/")[0]
        latest = latest_release_tag(owner, repo, cutoff)
        latest_version = parse_version(latest) if latest else None
        if latest_version is None or latest_version <= current:
            continue
        print(f"{path}: {action}: {ref} -> {latest}")
        old_text = text[node.start_mark.index : node.end_mark.index]
        # Replace the last occurrence, after "@", keeping any quotes
        before, _, after = old_text.rpartition(ref)
        edits.append(
            (node.start_mark.index, node.end_mark.index, before + latest + after)
        )

    # Apply from the end, so earlier positions stay valid
    for start, end, replacement in sorted(edits, reverse=True):
        text = text[:start] + replacement + text[end:]
    if edits:
        path.write_text(text)


def uses_nodes(root: yaml.Node | None):
    """
    Yield the scalar nodes of `uses:` values in jobs (reusable workflows)
    and their steps.
    """
    jobs = mapping(root).get("jobs")
    for _, job in mapping_items(jobs):
        job_map = mapping(job)
        if isinstance(uses := job_map.get("uses"), yaml.ScalarNode):
            yield uses
        steps = job_map.get("steps")
        for step in steps.value if isinstance(steps, yaml.SequenceNode) else []:
            if isinstance(uses := mapping(step).get("uses"), yaml.ScalarNode):
                yield uses


def mapping(node: yaml.Node | None) -> dict[str, yaml.Node]:
    return dict(mapping_items(node))


def mapping_items(node: yaml.Node | None):
    if isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            if isinstance(key, yaml.ScalarNode):
                yield key.value, value


def parse_version(ref: str) -> Version | None:
    if not re.fullmatch(r"v?\d+(\.\d+)*", ref):
        return None
    try:
        return Version(ref)
    except InvalidVersion:
        return None


@cache
def latest_release_tag(owner: str, repo: str, cutoff: datetime | None) -> str | None:
    releases = cached_releases(owner, repo)
    if releases is None:
        return None
    candidates = []
    for release in releases:
        version = parse_version(release["tag"])
        if (
            version is None
            or version.is_prerelease
            or release["draft"]
            or release["prerelease"]
            or not release["published_at"]
        ):
            continue
        if cutoff and datetime.fromisoformat(release["published_at"]) > cutoff:
            continue
        candidates.append((version, release["tag"]))
    if not candidates:
        return None
    return max(candidates)[1]


def cached_releases(owner: str, repo: str) -> list[dict] | None:
    """
    Fetch the repo's releases, through a cache shared between processes. A
    lock per repo means parallel runs wait for one fetch, rather than all
    fetching at once.
    """
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cache_path = CACHE_DIR / f"{owner}--{repo}.json"
    with open(cache_path.with_suffix(".lock"), "w") as lock_file:
        fcntl.flock(lock_file, fcntl.LOCK_EX)
        try:
            if time.time() - cache_path.stat().st_mtime < CACHE_TTL.total_seconds():
                return json.loads(cache_path.read_text())
        except (OSError, ValueError):
            pass

        result = subprocess.run(
            [
                "gh",
                "api",
                f"repos/{owner}/{repo}/releases?per_page=100",
                "--jq",
                "[.[] | {tag: .tag_name, draft, prerelease, published_at}]",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            print(
                f"{owner}/{repo}: could not fetch releases:\n{result.stderr}",
                file=sys.stderr,
            )
            return None
        releases = json.loads(result.stdout)
        # Write atomically, so a reader never sees a partial file
        tmp_path = cache_path.with_suffix(".tmp")
        tmp_path.write_text(json.dumps(releases))
        tmp_path.replace(cache_path)
        return releases


def exclude_newer_cutoff() -> datetime | None:
    """
    Find uv's exclude-newer setting from the same places as uv, in order of
    precedence: the environment, the project, then the user config.
    """
    value = os.environ.get("UV_EXCLUDE_NEWER")
    if value is None:
        config_home = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
        for path, keys in [
            (Path("uv.toml"), ()),
            (Path("pyproject.toml"), ("tool", "uv")),
            (config_home / "uv" / "uv.toml", ()),
        ]:
            try:
                config = tomllib.loads(path.read_text())
            except OSError:
                continue
            for key in keys:
                config = config.get(key, {})
            if "exclude-newer" in config:
                value = config["exclude-newer"]
                break
    if value is None:
        return None
    return parse_exclude_newer(value)


def parse_exclude_newer(value: str) -> datetime:
    """
    Parse an exclude-newer value: a timestamp, a date, a "friendly" duration
    such as "7 days" or "1 week", or an ISO 8601 duration such as "P7D".
    """
    try:
        cutoff = datetime.fromisoformat(value)
    except ValueError:
        pass
    else:
        return cutoff if cutoff.tzinfo else cutoff.replace(tzinfo=UTC)

    units = {"w": "weeks", "d": "days", "h": "hours"}
    text = value.strip().lower().removeprefix("p").replace("t", " ")
    unit_re = r"(\d+)\s*(week|day|hour|w|d|h)s?(?![a-z])"
    parts = re.findall(unit_re, text)
    remainder = re.sub(unit_re + r"|ago|\s", "", text)
    if not parts or remainder:
        raise SystemExit(f"Unsupported uv exclude-newer value: {value!r}")
    span = timedelta(**{units[unit[0]]: int(n) for n, unit in parts})
    return datetime.now(UTC) - span


if __name__ == "__main__":
    raise SystemExit(main())
