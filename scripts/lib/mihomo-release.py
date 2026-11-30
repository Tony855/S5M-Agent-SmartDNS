#!/usr/bin/env python3
"""Resolve, download, and verify the official Mihomo release asset.

The shell installer deliberately delegates all Release parsing and download
state to this program. No Bash variables are populated from tab-delimited
command output, avoiding fragile read/IFS/nounset interactions.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import http.client
import json
import os
import re
import shutil
import sys
import tempfile
import time
import urllib.request
from pathlib import Path
from urllib.parse import urlparse


REPOSITORY = "MetaCubeX/mihomo"
TAG_PATTERN = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
DIGEST_PATTERN = re.compile(r"sha256:([0-9a-fA-F]{64})")


class ReleaseError(Exception):
    """A safe, user-facing release metadata or download error."""


def expected_asset_name(arch: str, tag: str) -> str:
    if arch == "amd64":
        return f"mihomo-linux-amd64-v1-{tag}.gz"
    if arch == "arm64":
        return f"mihomo-linux-arm64-{tag}.gz"
    raise ReleaseError(f"Unsupported architecture: {arch}")


def resolve_asset(document: object, arch: str) -> tuple[str, str, str]:
    if not isinstance(document, dict):
        raise ReleaseError("GitHub Release response is not a JSON object.")

    tag = document.get("tag_name")
    if not isinstance(tag, str) or not TAG_PATTERN.fullmatch(tag):
        raise ReleaseError("GitHub Release tag is missing or is not a stable version.")

    assets = document.get("assets")
    if not isinstance(assets, list):
        raise ReleaseError("GitHub Release assets field is missing or invalid.")

    name = expected_asset_name(arch, tag)
    matches: list[tuple[str, str, str]] = []
    for item in assets:
        if not isinstance(item, dict) or item.get("name") != name:
            continue
        url = item.get("browser_download_url")
        digest = item.get("digest")
        parsed = urlparse(url if isinstance(url, str) else "")
        digest_match = DIGEST_PATTERN.fullmatch(digest if isinstance(digest, str) else "")
        expected_path = f"/{REPOSITORY}/releases/download/{tag}/{name}"
        if (
            parsed.scheme == "https"
            and parsed.netloc == "github.com"
            and parsed.path == expected_path
            and not parsed.query
            and not parsed.fragment
            and digest_match
        ):
            matches.append((tag, url, digest_match.group(1).lower()))

    if len(matches) != 1:
        available = [
            item.get("name", "")
            for item in assets
            if isinstance(item, dict)
            and isinstance(item.get("name"), str)
            and item["name"].startswith("mihomo-linux-")
        ]
        details = ", ".join(available[:12]) or "(none)"
        raise ReleaseError(
            f"No unique, checksum-pinned Linux/{arch} asset for {tag}. "
            f"Available Mihomo assets: {details}"
        )
    return matches[0]


def download_verified(asset: tuple[str, str, str], output: Path) -> str:
    tag, url, expected_digest = asset
    output.parent.mkdir(parents=True, exist_ok=True)
    max_attempts = 4
    retryable_errors = (
        OSError,
        EOFError,
        http.client.IncompleteRead,
        urllib.error.URLError,
        TimeoutError,
        gzip.BadGzipFile,
    )

    for attempt in range(1, max_attempts + 1):
        archive_path: str | None = None
        binary_path: str | None = None
        try:
            with tempfile.NamedTemporaryFile(
                prefix=".mihomo-archive-", dir=output.parent, delete=False
            ) as archive:
                archive_path = archive.name
                request = urllib.request.Request(
                    url,
                    headers={"User-Agent": "S5M-Server-Installer", "Accept": "application/octet-stream"},
                )
                with urllib.request.urlopen(request, timeout=180) as response:
                    shutil.copyfileobj(response, archive)
                archive.flush()
                os.fsync(archive.fileno())

            digest = hashlib.sha256()
            with open(archive_path, "rb") as archive:
                for chunk in iter(lambda: archive.read(1024 * 1024), b""):
                    digest.update(chunk)
            if digest.hexdigest().lower() != expected_digest:
                raise ReleaseError("Mihomo archive SHA-256 mismatch; refusing installation.")

            with tempfile.NamedTemporaryFile(
                prefix=".mihomo-binary-", dir=output.parent, delete=False
            ) as binary:
                binary_path = binary.name
                with gzip.open(archive_path, "rb") as compressed:
                    shutil.copyfileobj(compressed, binary)
                binary.flush()
                os.fsync(binary.fileno())
            os.chmod(binary_path, 0o755)
            os.replace(binary_path, output)
            binary_path = None
            return tag
        except retryable_errors as exc:
            if attempt >= max_attempts:
                raise ReleaseError(
                    f"Mihomo download failed after {max_attempts} attempts: {exc}"
                ) from exc
            delay = min(2 ** attempt, 8)
            print(
                f"WARNING: Mihomo download interrupted (attempt {attempt}/{max_attempts}): "
                f"{exc}; retrying in {delay}s.",
                file=sys.stderr,
            )
            time.sleep(delay)
        finally:
            for path in (archive_path, binary_path):
                if path:
                    try:
                        os.unlink(path)
                    except FileNotFoundError:
                        pass

    raise ReleaseError(f"Mihomo download failed after {max_attempts} attempts.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--arch", required=True, choices=("amd64", "arm64"))
    parser.add_argument("--metadata", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()

    try:
        with args.metadata.open("r", encoding="utf-8") as source:
            document = json.load(source)
        asset = resolve_asset(document, args.arch)
        tag = download_verified(asset, args.output)
    except (OSError, json.JSONDecodeError, ReleaseError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1

    print(f"Verified and downloaded Mihomo {tag} for linux/{args.arch}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
