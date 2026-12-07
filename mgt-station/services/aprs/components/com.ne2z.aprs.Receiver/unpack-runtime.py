#!/usr/bin/env python3
"""Unpack a component's self-contained runtime zip: unpack-runtime.py <zip> <dest>.

Extracts into <dest>.new, sets modes (bin/ 0755, everything else 0644, dirs
0755), checks the files against the zip's build-info, then swaps it into place
so a failed install never leaves a half-written runtime. Runs as ggc_user.
"""
import hashlib
import os
import shutil
import sys
import zipfile


def main(zpath, dest):
    dest = os.path.abspath(dest)
    new, old = dest + ".new", dest + ".old"
    for d in (new, old):
        shutil.rmtree(d, ignore_errors=True)
    os.makedirs(new, mode=0o755)
    with zipfile.ZipFile(zpath) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            name = os.path.normpath(info.filename)
            if os.path.isabs(name) or name.split(os.sep)[0] == "..":
                sys.exit(f"unsafe path in {zpath}: {info.filename}")
            target = os.path.join(new, name)
            os.makedirs(os.path.dirname(target), mode=0o755, exist_ok=True)
            with z.open(info) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
            os.chmod(target, 0o755 if name.startswith("bin" + os.sep) else 0o644)
    info_path = os.path.join(new, "build-info")
    if not os.path.isfile(info_path):
        sys.exit(f"{zpath} has no build-info")
    for line in open(info_path, encoding="utf-8"):
        if line.startswith("FILE="):
            rel, want = line[5:].split()
            with open(os.path.join(new, rel), "rb") as fh:
                if hashlib.sha256(fh.read()).hexdigest() != want:
                    sys.exit(f"{rel} does not match build-info")
    if os.path.isdir(dest):
        os.rename(dest, old)
    os.rename(new, dest)
    shutil.rmtree(old, ignore_errors=True)
    print(f"runtime unpacked into {dest}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: unpack-runtime.py <zip> <dest>")
    main(sys.argv[1], sys.argv[2])
