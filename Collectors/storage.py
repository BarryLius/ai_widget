"""Private files shared by the built-in collectors and local migration tool."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import tempfile


def data_directory(name):
    default = Path.home() / "Library/Application Support/AIWidget/Data" / name
    return Path(os.environ.get("AIWIDGET_DATA_DIR") or default)


def atomic_write(path, data):
    # mkstemp creates a 0600 file. Never change permissions on an existing
    # containing directory (it might be a legacy widget during a rollback).
    path = Path(path)
    if path.is_symlink() or path.parent.is_symlink():
        raise PermissionError("Refusing symlink")
    f = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    try:
        with f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(f.name, path)
    finally:
        Path(f.name).unlink(missing_ok=True)


def save_json(path, obj):
    atomic_write(path, json.dumps(obj, allow_nan=False, ensure_ascii=False).encode("utf-8"))


@contextmanager
def exclusive(folder):
    if folder.is_symlink() or folder.parent.is_symlink():
        raise PermissionError("Refusing symlink")
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(folder / ".collector.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def run_collector(folder, main):
    os.umask(0o077)
    try:
        with exclusive(folder):
            main()
    except BlockingIOError:
        print(json.dumps({"fatal": "已有采集任务在运行"}, ensure_ascii=False))
    except Exception:
        # Never send a raw exception, URL, credentials or command output to JS.
        print(json.dumps({"fatal": "采集失败，请检查本地配置、数据文件和目录权限"}, ensure_ascii=False))
