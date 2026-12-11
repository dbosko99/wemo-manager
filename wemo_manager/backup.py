"""Backups: an encrypted, password-protected file and a plain printable sheet.

Encrypted backup format (JSON):
    {"format": "wemo-manager-backup", "version": 1,
     "kdf": "scrypt", "n": 2**15, "r": 8, "p": 1, "salt": <base64>,
     "token": <Fernet token over the registry JSON>}

Fernet (from the ``cryptography`` package, already a pywemo dependency) is
AES-128-CBC with HMAC-SHA256; the key comes from your password via scrypt.
Without the password the file is unreadable. If you lose the password, the
backup cannot be recovered, so keep the printed sheet too.

Imports never overwrite silently: ``plan_import`` lists what would change and
``apply_import`` only replaces conflicting values when ``overwrite=True``.
"""

from __future__ import annotations

import base64
import html
import json
import os
from dataclasses import dataclass, field

from cryptography.fernet import Fernet, InvalidToken
from cryptography.hazmat.primitives.kdf.scrypt import Scrypt

from .activity import now_iso
from .homekit import normalize_code
from .models import DeviceRecord
from .registry import Registry

FORMAT = "wemo-manager-backup"
MIN_PASSWORD = 8
_N, _R, _P = 2**15, 8, 1


class BackupError(Exception):
    pass


def _key(password: str, salt: bytes, n: int = _N, r: int = _R, p: int = _P) -> bytes:
    kdf = Scrypt(salt=salt, length=32, n=n, r=r, p=p)
    return base64.urlsafe_b64encode(kdf.derive(password.encode("utf-8")))


def export_encrypted(records: list[DeviceRecord], password: str) -> bytes:
    if len(password) < MIN_PASSWORD:
        raise BackupError(f"Choose a backup password of at least {MIN_PASSWORD} characters.")
    salt = os.urandom(16)
    body = json.dumps({"exported_at": now_iso(), "devices": [r.to_dict() for r in records]})
    token = Fernet(_key(password, salt)).encrypt(body.encode("utf-8"))
    wrapper = {
        "format": FORMAT, "version": 1, "kdf": "scrypt", "n": _N, "r": _R, "p": _P,
        "salt": base64.b64encode(salt).decode(), "token": token.decode(),
    }
    return json.dumps(wrapper, indent=2).encode("utf-8")


def import_encrypted(data: bytes, password: str) -> list[DeviceRecord]:
    try:
        wrapper = json.loads(data.decode("utf-8"))
        if wrapper.get("format") != FORMAT:
            raise ValueError
        salt = base64.b64decode(wrapper["salt"])
        key = _key(password, salt, int(wrapper["n"]), int(wrapper["r"]), int(wrapper["p"]))
    except (ValueError, KeyError, TypeError, UnicodeDecodeError) as exc:
        raise BackupError("This is not a Wemo Manager backup file.") from exc
    try:
        body = json.loads(Fernet(key).decrypt(wrapper["token"].encode()).decode("utf-8"))
    except InvalidToken as exc:
        raise BackupError("Wrong password, or the backup file is damaged.") from exc
    return [DeviceRecord.from_dict(d) for d in body.get("devices", [])]


# Fields compared on import. Device-reported fields are refreshed by scans, so
# only what you or the device's code would lose matters here.
MERGE_FIELDS = ("homekit_code", "homekit_payload", "homekit_category", "name", "room",
                "notes", "paired_in_home")
_EMPTY = ("", None, "unknown")


@dataclass
class ImportPlan:
    new: list[DeviceRecord] = field(default_factory=list)
    fills: list[tuple[DeviceRecord, DeviceRecord, list[str]]] = field(default_factory=list)
    conflicts: list[tuple[DeviceRecord, DeviceRecord, list[str]]] = field(default_factory=list)
    unchanged: int = 0

    def summary(self) -> str:
        return (f"{len(self.new)} new device(s), {len(self.fills)} with missing details filled in, "
                f"{len(self.conflicts)} with values that differ from what is saved, "
                f"{self.unchanged} already identical.")


def plan_import(registry: Registry, incoming: list[DeviceRecord]) -> ImportPlan:
    plan = ImportPlan()
    for inc in incoming:
        existing = registry.find_match(inc.mac, inc.serial, inc.udn)
        if existing is None:
            plan.new.append(inc)
            continue
        fills, conflicts = [], []
        for f in MERGE_FIELDS:
            mine, theirs = getattr(existing, f), getattr(inc, f)
            if theirs in _EMPTY or mine == theirs:
                continue
            (fills if mine in _EMPTY else conflicts).append(f)
        if conflicts:
            plan.conflicts.append((existing, inc, conflicts + fills))
        elif fills:
            plan.fills.append((existing, inc, fills))
        else:
            plan.unchanged += 1
    return plan


def apply_import(registry: Registry, plan: ImportPlan, overwrite: bool = False) -> None:
    """Apply a plan. Conflicting values are only replaced when overwrite=True."""
    for inc in plan.new:
        if registry.find_match(inc.mac, inc.serial, inc.udn) is None:
            inc.online = False
            registry.records.append(inc)
    groups = plan.fills + (plan.conflicts if overwrite else [])
    for existing, inc, fields in groups:
        for f in fields:
            setattr(existing, f, getattr(inc, f))
        if "homekit_code" in fields:
            existing.code_status = "saved"
            existing.code_retrieved_at = inc.code_retrieved_at
            existing.code_source = dict(inc.code_source, via=f"backup ({inc.code_source.get('via', '?')})")
    if not overwrite:
        # Still fill in fields that are empty locally, even on conflicting devices.
        for existing, inc, fields in plan.conflicts:
            for f in fields:
                if getattr(existing, f) in _EMPTY:
                    setattr(existing, f, getattr(inc, f))
    registry.save()


def printable_html(records: list[DeviceRecord]) -> str:
    """A plain page to print and file with house documents. SENSITIVE."""
    rows = []
    for r in sorted(records, key=lambda x: (x.room.lower(), x.label.lower())):
        code = normalize_code(r.homekit_code) or "(no code)"
        rows.append(
            "<tr>" + "".join(f"<td>{html.escape(str(v))}</td>" for v in (
                r.label, r.room or "—", r.device_type, code,
                (":".join(r.mac[i:i+2] for i in range(0, 12, 2)) if r.mac else "—"),
                r.serial or "—")) + "</tr>")
    return f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Wemo HomeKit codes</title>
<style>
 body {{ font: 14px -apple-system, Helvetica, sans-serif; margin: 2em; color: #000; }}
 .warn {{ border: 3px solid #b00; padding: .8em 1em; font-weight: 600; margin-bottom: 1.5em; }}
 table {{ border-collapse: collapse; width: 100%; }}
 th, td {{ border: 1px solid #444; padding: .5em .6em; text-align: left; }}
 td:nth-child(4) {{ font: 600 18px ui-monospace, Menlo, monospace; letter-spacing: .05em; }}
</style></head><body>
<div class="warn">SENSITIVE: anyone with these codes who is on your home Wi-Fi can add these
devices to their own Apple Home. Keep this sheet with your house documents and do not share it.</div>
<h1>Wemo devices and HomeKit setup codes</h1>
<p>Printed {html.escape(now_iso()[:10])}. To add a device: Home app → + → Add Accessory →
More options → choose the device → enter the code.</p>
<table><thead><tr><th>Device</th><th>Room</th><th>Type</th><th>HomeKit code</th><th>MAC</th><th>Serial</th></tr></thead>
<tbody>{''.join(rows)}</tbody></table>
</body></html>"""
