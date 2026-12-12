"""Emulate how Home Assistant Supervisor backs up and restores an add-on's /data.

Used by tests/smoke.sh inside a python container, with the add-on's data volume
mounted where Supervisor keeps it (/data/addons/data/<slug>). It mirrors the
parts of supervisor/apps/app.py (backup/restore) and securetar's
atomic_contents_add that decide what ends up in the backup and how it comes
back:

backup  - walk the data dir and prune every entry whose FULL path matches one of
          the add-on's backup_exclude globs with PurePath.match (right-anchored;
          an excluded directory is skipped whole), writing a tar under "data/".
restore - extract the tar (filter="tar"), delete the data dir's contents, then
          shutil.copytree(..., symlinks=True). copytree does not keep owners, so
          everything comes back root-owned, just like on a real restore.

Usage:
  supervisor_backup.py backup  <data_dir> <tar_path> [exclude-glob ...]
  supervisor_backup.py restore <data_dir> <tar_path>
"""

import shutil
import sys
import tarfile
import tempfile
from pathlib import Path, PurePath


def excluded(full_path: Path, patterns: list[str]) -> bool:
    return any(full_path.match(p) for p in patterns)


def add_tree(tar: tarfile.TarFile, origin: Path, arcname: str, patterns: list[str]) -> None:
    tar.add(origin.as_posix(), arcname=arcname, recursive=False)
    for item in origin.iterdir():
        if excluded(item, patterns):
            print(f"  excluded {item}")
            continue
        item_arc = PurePath(arcname, item.name).as_posix()
        if item.is_dir() and not item.is_symlink():
            add_tree(tar, item, item_arc, patterns)
        else:
            tar.add(item.as_posix(), arcname=item_arc, recursive=False)


def backup(data_dir: Path, tar_path: Path, patterns: list[str]) -> None:
    with tarfile.open(tar_path, "w") as tar:
        add_tree(tar, data_dir, "data", patterns)


def restore(data_dir: Path, tar_path: Path) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        with tarfile.open(tar_path) as tar:
            tar.extractall(tmp, filter="tar")
        # Supervisor removes the whole data dir; here it is a volume mount
        # point, so empty it instead.
        for item in data_dir.iterdir():
            if item.is_dir() and not item.is_symlink():
                shutil.rmtree(item)
            else:
                item.unlink()
        shutil.copytree(Path(tmp, "data"), data_dir, symlinks=True, dirs_exist_ok=True)


def main() -> None:
    mode, data_dir, tar_path, *patterns = sys.argv[1:]
    if mode == "backup":
        backup(Path(data_dir), Path(tar_path), patterns)
    elif mode == "restore":
        restore(Path(data_dir), Path(tar_path))
    else:
        sys.exit(f"unknown mode {mode}")


if __name__ == "__main__":
    main()
