"""List the files backup-duperemove should hash, one path per line.

--full DIR adds every regular file in DIR.
--new DIR --prev DIR adds the regular files in DIR that are not hard links of
a file in PREV. Backups hard-link unchanged files against the previous backup,
so these are the files whose content changed in between: usually a small part
of the backup.
"""
import argparse
import os
import stat
import sys


def regular_files(root):
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            try:
                st = os.lstat(path)
            except OSError:
                continue  # vanished meanwhile
            if stat.S_ISREG(st.st_mode) and st.st_size > 0:
                yield path, (st.st_dev, st.st_ino)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--full", action="append", default=[])
    parser.add_argument("--new")
    parser.add_argument("--prev")
    args = parser.parse_args()
    if bool(args.new) != bool(args.prev):
        parser.error("--new and --prev go together")

    out = sys.stdout.buffer
    listed = skipped = total = 0

    def emit(path):
        nonlocal listed, skipped
        raw = os.fsencode(path)
        if b"\n" in raw:
            # duperemove reads one path per line.
            skipped += 1
            return
        out.write(raw + b"\n")
        listed += 1

    for root in args.full:
        for path, _ in regular_files(root):
            total += 1
            emit(path)

    if args.new:
        known = {inode for _, inode in regular_files(args.prev)}
        for path, inode in regular_files(args.new):
            total += 1
            if inode not in known:
                emit(path)

    out.flush()
    print(f"Selected {listed} of {total} files"
          + (f", skipped {skipped} with a newline in the name" if skipped else ""),
          file=sys.stderr)


if __name__ == "__main__":
    main()
