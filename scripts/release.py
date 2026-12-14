"""Prepare a pushed Plio tag and publish only verified release assets."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

TAG = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-(beta|rc)\.([1-9][0-9]*))?")
RELEASES = "repos/{owner}/{repo}/releases"


def version_key(tag):
    match = TAG.fullmatch(tag)
    if not match:
        raise ValueError(f"Expected vX.Y.Z, vX.Y.Z-beta.N or vX.Y.Z-rc.N, got {tag!r}")
    major, minor, patch, channel, number = match.groups()
    numeric = tuple(map(int, (major, minor, patch)))
    if numeric == (0, 0, 0) and not channel:
        raise ValueError("0.0.0 is reserved for local builds")
    if max(numeric) > 65534:
        raise ValueError("Version exceeds Windows assembly limits")
    return (*numeric, {"beta": 0, "rc": 1, None: 2}[channel], int(number or 0))


def run(*args, stdin=None):
    return subprocess.check_output(args, input=stdin, text=True, encoding="utf-8").strip()


def releases():
    pages = json.loads(run("gh", "api", "--paginate", "--slurp", RELEASES + "?per_page=100"))
    return [item for page in pages for item in page]


def previous_tag(tag, published, ancestors):
    # Stable comparison links cover the entire cycle, including changes shipped in betas.
    key = version_key(tag)
    eligible = []
    for item in published:
        candidate = item["tag_name"]
        if item["draft"] or candidate not in ancestors or not TAG.fullmatch(candidate):
            continue
        if "-" not in tag and (item["prerelease"] or "-" in candidate):
            continue
        if version_key(candidate) < key:
            eligible.append(candidate)
    return max(eligible, key=version_key, default="")


def check_tag(tag):
    # Annotated tags can point to other tags. Compare the peeled commit to this checkout.
    obj = json.loads(run("gh", "api", "repos/{owner}/{repo}/git/ref/tags/" + tag))["object"]
    while obj["type"] == "tag":
        obj = json.loads(run("gh", "api", "repos/{owner}/{repo}/git/tags/" + obj["sha"]))["object"]
    commit = run("git", "rev-parse", "HEAD")
    if obj["type"] != "commit" or obj["sha"] != commit:
        raise ValueError("The tag no longer points at this build")
    return commit


def prepare(tag):
    version_key(tag)
    commit = check_tag(tag)
    published = releases()
    if any(r["tag_name"] == tag and not r["draft"] for r in published):
        raise ValueError(f"{tag} has already been published")
    ancestors = set(run("git", "tag", "--merged", "HEAD").splitlines())
    previous = previous_tag(tag, published, ancestors)
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as outputs:
        print(f"version={tag[1:]}\nprevious={previous}\ncommit={commit}", file=outputs)


def assets(directory, version):
    packages = [directory / f"Plio-{version}-{suffix}" for suffix in ("macOS-arm64.dmg", "Windows-x64.exe")]
    if set(directory.iterdir()) != set(packages):
        raise ValueError("Expected exactly the macOS DMG and Windows EXE for this tag")
    hashes = {}
    for path in packages:
        if not path.is_file() or path.is_symlink() or not path.stat().st_size:
            raise ValueError(f"Missing or empty package: {path}")
        hashes[path.name] = hashlib.sha256(path.read_bytes()).hexdigest()
    sums = directory / "SHA256SUMS.txt"
    sums.write_text("".join(f"{digest}  {name}\n" for name, digest in hashes.items()), encoding="ascii")
    hashes[sums.name] = hashlib.sha256(sums.read_bytes()).hexdigest()
    return hashes


def publish(tag, directory, notes, expected_commit):
    key = version_key(tag)
    commit = check_tag(tag)
    if commit != expected_commit:
        raise ValueError("Checkout differs from the prepared commit")
    hashes = assets(directory, tag[1:])
    published = releases()
    existing = [r for r in published if r["tag_name"] == tag]
    title = "Plio " + tag
    marker = f"<!-- plio-release {tag} {commit} -->"
    if existing:
        # A failed upload can leave a draft. Never take over a hand-written one.
        if len(existing) != 1 or not existing[0]["draft"] or not (existing[0]["body"] or "").startswith(marker):
            raise ValueError(f"Refusing to replace existing release for {tag}")
        if any(a["name"] not in hashes for a in existing[0]["assets"]):
            raise ValueError("Draft contains unexpected assets")
    body = notes.read_text(encoding="utf-8").strip()
    if not body:
        raise ValueError("Release notes cannot be empty")
    marked_body = f"{marker}\n\n{body}\n"
    pre = "-" in tag
    latest = not pre and not any(
        not r["draft"] and not r["prerelease"] and TAG.fullmatch(r["tag_name"])
        and version_key(r["tag_name"]) > key for r in published
    )
    if not existing:
        run("gh", "release", "create", tag, "--verify-tag", "--draft", "--target", commit,
            "--title", title, "--notes-file", "-", stdin=marked_body)
    run("gh", "release", "upload", tag, *(str(directory / name) for name in hashes),
        *(["--clobber"] if existing else []))
    draft, = [r for r in releases() if r["tag_name"] == tag]
    if not draft["draft"] or not draft["body"].startswith(marker):
        raise ValueError("Draft changed unexpectedly")
    uploaded = {a["name"]: a["digest"] for a in draft["assets"] if a["state"] == "uploaded"}
    if len(draft["assets"]) != len(hashes) or uploaded != {k: "sha256:" + v for k, v in hashes.items()}:
        raise ValueError("Release asset verification failed; left as draft")
    check_tag(tag)
    run("gh", "release", "edit", tag, "--tag", tag, "--verify-tag", "--draft=false", "--title", title,
        "--notes-file", "-", f"--prerelease={str(pre).lower()}", f"--latest={str(latest).lower()}",
        stdin=body)
    print(draft["html_url"])


if __name__ == "__main__":
    if sys.argv[1:] == ["prepare"]:
        prepare(os.environ["GITHUB_REF_NAME"])
    elif sys.argv[1:] == ["publish"]:
        publish(os.environ["GITHUB_REF_NAME"], Path("packages"), Path("notes.md"), os.environ["PLIO_COMMIT"])
    else:
        sys.exit("Usage: release.py prepare|publish")
