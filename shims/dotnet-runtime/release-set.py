#!/usr/bin/env python3
"""Checks a run's dotnet-runtime archives before they're published, and writes the release's release.json.

    release-set.py --artifacts <dir> --version <v11.0.1-p33-...> --platforms win64,linuxsteamrt64,...
                   --stamp-prefix "sbox-thirdparty <sha> <server>/<repo>/actions/runs/<id> attempt "
                   --order <file> --manifest-out <file> [--manifest-in <the release's current release.json>]
                   --run-id <id> --run-attempt <n> --commit <sha> --run-url <url>

Every platform the run built must have every archive it promises (win64: the runtime, crossgen2 and
symbols .zip; Linux and macOS: the runtime and symbols .tar.gz), none empty and nothing else in the
folder, and the sbox-runtime.txt in each of a platform's archives must carry the same stamp line, one
of this run's (the build job that made them). Writes the upload order to --order (symbols and crossgen2
before the runtime archives, so a runtime archive is never newer than its symbols) and the release's
manifest to --manifest-out: for each platform, the run, attempt and commit its assets are from, with
their sizes and SHA-256. Platforms this run didn't build keep their entries from --manifest-in.
Standard library only.
"""

import argparse
import hashlib
import json
import os
import sys
import tarfile
import zipfile

STAMP = "sbox-thirdparty "


def promised(version, platform):
    """(file name, path of its sbox-runtime.txt inside, kind) for each archive a platform publishes."""
    base = "dotnet-runtime-%s-%s" % (version, platform)
    if platform == "win64":
        return [(base + "-symbols.zip", "sbox-runtime.txt", "symbols"),
                (base + "-crossgen2.zip", "crossgen2/sbox-runtime.txt", "crossgen2"),
                (base + ".zip", "dotnet/sbox-runtime.txt", "runtime")]
    return [(base + "-symbols.tar.gz", "sbox-runtime.txt", "symbols"),
            (base + ".tar.gz", "dotnet/sbox-runtime.txt", "runtime")]


def read_member(path, member):
    """The text of one file in a .zip (either path separator) or .tar.gz, or None."""
    if path.endswith(".zip"):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if info.filename.replace("\\", "/").lstrip("./") == member:
                    return z.read(info).decode("utf-8-sig", "replace")
        return None
    with tarfile.open(path, "r:gz") as t:
        for info in t:
            if info.isfile() and info.name.lstrip("./") == member:
                return t.extractfile(info).read().decode("utf-8-sig", "replace")
    return None


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--artifacts", required=True)
    p.add_argument("--version", required=True)
    p.add_argument("--platforms", required=True)
    p.add_argument("--stamp-prefix", required=True)
    p.add_argument("--order", required=True)
    p.add_argument("--manifest-out", required=True)
    p.add_argument("--manifest-in")
    p.add_argument("--run-id", required=True)
    p.add_argument("--run-attempt", required=True)
    p.add_argument("--commit", required=True)
    p.add_argument("--run-url", required=True)
    args = p.parse_args()

    platforms = [x for x in args.platforms.split(",") if x]
    errors = []
    expected = {}
    stamps = {}
    for platform in platforms:
        stamps[platform] = set()
        for name, member, kind in promised(args.version, platform):
            expected[name] = (platform, kind)
            path = os.path.join(args.artifacts, name)
            if not os.path.isfile(path) or os.path.getsize(path) == 0:
                errors.append("%s is missing or empty" % name)
                continue
            try:
                note = read_member(path, member)
            except (OSError, zipfile.BadZipFile, tarfile.TarError) as e:
                errors.append("%s can't be read: %s" % (name, e))
                continue
            if note is None:
                errors.append("%s has no %s" % (name, member))
                continue
            lines = [l.strip() for l in note.splitlines() if l.startswith(STAMP)]
            if len(lines) != 1:
                errors.append("%s's %s has %d run stamps, not 1" % (name, member, len(lines)))
                continue
            if not lines[0].startswith(args.stamp_prefix):
                errors.append("%s is from another run: %s" % (name, lines[0]))
            stamps[platform].add(lines[0])
        if len(stamps[platform]) > 1:
            errors.append("%s's archives are from different build jobs: %s" % (platform, "; ".join(sorted(stamps[platform]))))

    present = sorted(os.listdir(args.artifacts)) if os.path.isdir(args.artifacts) else []
    for name in present:
        if name not in expected:
            errors.append("%s isn't an archive this run promises" % name)

    if errors:
        for e in errors:
            print("error: %s" % e, file=sys.stderr)
        return 1

    # Symbols and crossgen2 first, the runtime archives after them
    rank = {"symbols": 0, "crossgen2": 1, "runtime": 2}
    order = sorted(expected, key=lambda n: (rank[expected[n][1]], expected[n][0], n))
    with open(args.order, "w", newline="\n") as f:
        for name in order:
            f.write(name + "\n")

    manifest = {"release": "dotnet-runtime-" + args.version, "version": args.version, "platforms": {}}
    if args.manifest_in and os.path.isfile(args.manifest_in):
        try:
            with open(args.manifest_in, encoding="utf-8") as f:
                previous = json.load(f)
            if previous.get("version") == args.version:
                manifest["platforms"] = dict(previous.get("platforms", {}))
        except (OSError, ValueError):
            print("warning: the release's release.json can't be read; it's replaced by this run's", file=sys.stderr)
    for platform in platforms:
        manifest["platforms"][platform] = {
            "run_id": args.run_id,
            "run_attempt": args.run_attempt,
            "run_url": args.run_url,
            "commit": args.commit,
            "stamp": next(iter(stamps[platform])),
            "assets": {name: {"size": os.path.getsize(os.path.join(args.artifacts, name)),
                              "sha256": sha256(os.path.join(args.artifacts, name))}
                       for name in order if expected[name][0] == platform},
        }
    manifest["platforms"] = dict(sorted(manifest["platforms"].items()))
    manifest["last_run"] = {"run_id": args.run_id, "run_attempt": args.run_attempt, "run_url": args.run_url,
                            "commit": args.commit, "platforms": platforms}
    with open(args.manifest_out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(manifest, f, indent=2)
        f.write("\n")

    print("The set is complete: %s" % ", ".join(order))
    return 0


if __name__ == "__main__":
    sys.exit(main())
