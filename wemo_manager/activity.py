"""A plain activity log: what was scanned, found, saved, changed, and when.

HomeKit codes, QR payloads and Wi-Fi passwords must never be written here.
Callers are responsible for not passing them, and ``scrub`` is a second safety
net that blanks anything shaped like a setup code or payload.
"""

from __future__ import annotations

import json
import re
import threading
from datetime import datetime, timezone
from pathlib import Path

_CODE_LIKE = re.compile(r"\b\d{3}-?\d{2}-?\d{3}\b")
_PAYLOAD_LIKE = re.compile(r"X-HM://\S*", re.IGNORECASE)


def scrub(text: str) -> str:
    text = _PAYLOAD_LIKE.sub("[redacted]", text)
    return _CODE_LIKE.sub("[redacted]", text)


def now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")


class ActivityLog:
    def __init__(self, path: Path):
        self.path = path
        self._lock = threading.Lock()

    def add(self, event: str, detail: str = "") -> None:
        entry = {"time": now_iso(), "event": scrub(event), "detail": scrub(detail)}
        with self._lock:
            with self.path.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry) + "\n")
            try:
                self.path.chmod(0o600)
            except OSError:
                pass

    def recent(self, limit: int = 200) -> list[dict]:
        if not self.path.exists():
            return []
        lines = self.path.read_text(encoding="utf-8").splitlines()[-limit:]
        out = []
        for line in reversed(lines):
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                continue
        return out
