#!/usr/bin/env python3
"""Hemera offline backup and restore tool.

Usage:
  python3 scripts/hemera_backup.py backup <root> <out.tar.gz>
  python3 scripts/hemera_backup.py restore <in.tar.gz> <root>

Stop the daemon before backup for a quiescent copy. Backup archives the whole
data root (metadata, journals, mailboxes, timers, outbox, DLQ, blobs, workspace).
"""
import os
import sys
import tarfile

def backup(root, out):
    if not os.path.isdir(root):
        print(f"error: data root not found: {root}", file=sys.stderr)
        return 1
    os.makedirs(os.path.dirname(os.path.abspath(out)) or ".", exist_ok=True)
    files = 0
    with tarfile.open(out, "w:gz") as tf:
        for name in sorted(os.listdir(root)):
            if name in ("hemerad.sock", "adapter-pool.sock"):
                continue
            path = os.path.join(root, name)
            tf.add(path, arcname=name, recursive=True)
            if os.path.isfile(path):
                files += 1
            elif os.path.isdir(path):
                files += sum(len(fs) for _, _, fs in os.walk(path))
    print(f"backup: {out} ({os.path.getsize(out)} bytes, {files} files) from {root}")
    return 0

def restore(archive, root):
    if not os.path.isfile(archive):
        print(f"error: archive not found: {archive}", file=sys.stderr)
        return 1
    os.makedirs(root, exist_ok=True)
    root_abs = os.path.abspath(root)
    count = 0
    with tarfile.open(archive, "r:gz") as tf:
        for member in tf.getmembers():
            target = os.path.abspath(os.path.join(root_abs, member.name))
            if not (target == root_abs or target.startswith(root_abs + os.sep)):
                print(f"error: unsafe path in archive: {member.name}", file=sys.stderr)
                return 1
            tf.extract(member, root_abs, filter="data")
            count += 1
    print(f"restore: {archive} -> {root} ({count} entries)")
    return 0

def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("backup", "restore"):
        print("usage: hemera_backup.py backup <root> <out.tar.gz> | restore <in.tar.gz> <root>", file=sys.stderr)
        return 2
    cmd, a, b = sys.argv[1], sys.argv[2], sys.argv[3]
    return backup(a, b) if cmd == "backup" else restore(a, b)

if __name__ == "__main__":
    sys.exit(main())
