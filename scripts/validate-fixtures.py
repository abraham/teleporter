#!/usr/bin/env python3
"""Validate shared JSON schema, sample sync config, and fixture SHA-256 integrity."""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCHEMA_PATH = os.path.join(ROOT, "shared", "protocol", "sync-config.schema.json")
FIXTURES_DIR = os.path.join(ROOT, "shared", "fixtures")
SAMPLE_CONFIG_PATH = os.path.join(FIXTURES_DIR, "sync-config.sample.json")
MANIFEST_PATH = os.path.join(FIXTURES_DIR, "fixtures-manifest.json")

SHA256_RE = re.compile(r"^[0-9A-Fa-f]{64}$")
PACKAGE_RE = re.compile(r"^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$")


def sha256_file(path: str) -> tuple[str, int]:
    with open(path, "rb") as f:
        data = f.read()
    return hashlib.sha256(data).hexdigest(), len(data)


def main() -> int:
    with open(SCHEMA_PATH, encoding="utf-8") as f:
        schema = json.load(f)
    assert schema.get("$schema") == "https://json-schema.org/draft/2020-12/schema"

    with open(SAMPLE_CONFIG_PATH, encoding="utf-8") as f:
        sample = json.load(f)

    missing = set(schema["required"]) - set(sample.keys())
    assert not missing, f"Missing required keys in sync-config.sample.json: {missing}"
    assert sample["schemaVersion"] == 1

    for repo in sample["fdroidRepos"]:
        assert SHA256_RE.match(repo["fingerprintSha256"]), f"Invalid fingerprint: {repo}"
        assert repo["url"].startswith("https://"), f"Non-HTTPS F-Droid URL: {repo}"

    for app in sample["gitReleaseApps"]:
        assert app["provider"] in ("github", "gitlab", "gitea"), f"Invalid provider: {app}"
        assert app["repoUrl"].startswith("https://"), f"Non-HTTPS Git URL: {app}"
        if app.get("pinnedPackageName") is not None:
            assert PACKAGE_RE.match(app["pinnedPackageName"])
        if app.get("pinnedSignerSha256") is not None:
            assert SHA256_RE.match(app["pinnedSignerSha256"])

    for pkg in sample["ignoredPackages"]:
        assert PACKAGE_RE.match(pkg), f"Invalid ignored package name: {pkg}"

    with open(MANIFEST_PATH, encoding="utf-8") as f:
        manifest = json.load(f)

    for key, entry in manifest["apks"].items():
        path = os.path.join(FIXTURES_DIR, entry["file"])
        digest, size = sha256_file(path)
        assert digest == entry["sha256"], f"APK SHA-256 mismatch for {key}"
        assert size == entry["size"], f"APK size mismatch for {key}"

    prev_ts = manifest["fdroid"]["previousTimestamp"]
    for rel, key in [
        ("fdroid/index-v2.json", "indexV2Sha256"),
        (f"fdroid/diff/{prev_ts}.json", "diffSha256"),
    ]:
        digest, _ = sha256_file(os.path.join(FIXTURES_DIR, rel))
        assert digest == manifest["fdroid"][key], f"F-Droid fixture SHA-256 mismatch for {rel}"

    for rel in [
        "fdroid/entry.jar",
        "fdroid/index-v1.jar",
        "github/latest-release.json",
        "github/releases-list.json",
    ]:
        path = os.path.join(FIXTURES_DIR, rel)
        assert os.path.isfile(path) and os.path.getsize(path) > 0, f"Missing fixture: {rel}"

    print("Shared protocol schema and fixture integrity verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
