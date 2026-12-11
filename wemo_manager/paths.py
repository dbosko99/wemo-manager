"""Where Wemo Manager keeps its data on this Mac.

Everything lives in one folder, ~/WemoManager by default. Set the environment
variable WEMO_MANAGER_HOME to use another folder (the tests do this).
"""

from __future__ import annotations

import os
from pathlib import Path


def data_dir() -> Path:
    override = os.environ.get("WEMO_MANAGER_HOME")
    path = Path(override).expanduser() if override else Path.home() / "WemoManager"
    path.mkdir(parents=True, exist_ok=True)
    try:
        path.chmod(0o700)  # only this macOS user can read it
    except OSError:
        pass
    return path


def registry_path() -> Path:
    return data_dir() / "registry.json"


def activity_log_path() -> Path:
    return data_dir() / "activity.log"


def backups_dir() -> Path:
    path = data_dir() / "backups"
    path.mkdir(exist_ok=True)
    return path
