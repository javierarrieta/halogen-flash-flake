#!/usr/bin/env python3
"""Read and patch built-in model profile data in nixos/profiles.json.

The bump tooling tracks weights repos, not profile names: for each tracked repo
it finds the profile whose `repo` matches that repo. That keeps renames and new
profiles from breaking the daily bump, and avoids regex-parsing Nix source.
"""

import json


def load_profiles(path):
    """Load and validate the top-level profile mapping."""
    with open(path, encoding="utf-8") as fh:
        profiles = json.load(fh)
    if not isinstance(profiles, dict):
        raise ValueError(f"{path}: expected a JSON object of profiles")
    return profiles


def dump_profiles(path, profiles):
    """Write profiles in the canonical formatted form."""
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(profiles, fh, indent=2, ensure_ascii=False)
        fh.write("\n")


def find_profile_by_repo(profiles, repo):
    """Return (name, profile) for the unique profile using `repo`."""
    matches = [
        (name, profile)
        for name, profile in profiles.items()
        if isinstance(profile, dict) and profile.get("repo") == repo
    ]
    if len(matches) != 1:
        names = ", ".join(name for name, _ in matches) or "none"
        raise ValueError(
            f"expected exactly one profile for repo {repo!r}, found {len(matches)} ({names})"
        )
    return matches[0]


def read_exclude(path, repo):
    """Return the exclude list for the profile whose repo is `repo`."""
    profiles = load_profiles(path)
    _, profile = find_profile_by_repo(profiles, repo)
    exclude = profile.get("exclude", [])
    if not isinstance(exclude, list) or not all(isinstance(p, str) for p in exclude):
        raise ValueError(f"profile for {repo!r}: exclude must be a list of strings")
    return list(exclude)


def patch_exclude(path, repo, patterns):
    """Replace the exclude list for the profile whose repo is `repo`."""
    profiles = load_profiles(path)
    _, profile = find_profile_by_repo(profiles, repo)
    profile["exclude"] = list(patterns)
    dump_profiles(path, profiles)


def read_revision(path, repo):
    """Return the pinned revision for the profile whose repo is `repo`."""
    profiles = load_profiles(path)
    _, profile = find_profile_by_repo(profiles, repo)
    revision = profile.get("revision", "")
    if not isinstance(revision, str):
        raise ValueError(f"profile for {repo!r}: revision must be a string")
    return revision


def patch_revision(path, repo, revision):
    """Replace the pinned revision for the profile whose repo is `repo`."""
    profiles = load_profiles(path)
    _, profile = find_profile_by_repo(profiles, repo)
    profile["revision"] = revision
    dump_profiles(path, profiles)
