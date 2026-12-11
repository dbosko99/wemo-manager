"""The saved device list (registry): one JSON file on this Mac.

Rules this module enforces (from the brief):

* Re-scans merge into existing records. Matching is by MAC first, then serial
  number, then UPnP UDN. A device is never added twice.
* Devices that are saved but not found are marked offline, never deleted.
* A saved HomeKit code is never overwritten with an empty value, and never
  replaced by a *different* code without an explicit ``overwrite=True``.
* A code is only saved to a record whose identity matches the device the code
  was read from.
* Every save is atomic (write temp file, then rename), keeps the previous file
  as registry.json.bak, and is read back to confirm it was written.
* A corrupted registry file is copied aside and reported. It is never
  silently replaced with an empty one.
"""

from __future__ import annotations

import json
import os
import shutil
import tempfile
import threading
import uuid
from dataclasses import dataclass
from pathlib import Path

from .activity import now_iso
from .homekit import normalize_code, verified_payload
from .models import PAIRED_CHOICES, DeviceRecord, HomeKitRead, Snapshot, normalize_mac

SCHEMA_VERSION = 1

# Fields that come from the device and are refreshed on every scan.
DEVICE_FIELDS = (
    "reported_name",
    "model_name",
    "model_description",
    "pywemo_class",
    "firmware",
    "hw_version",
)
# Fields only you edit. Scans never touch them.
USER_FIELDS = ("name", "room", "notes", "paired_in_home")


class RegistryError(Exception):
    pass


class RegistryCorruptError(RegistryError):
    def __init__(self, path: Path, copy: Path, reason: str):
        self.path, self.copy, self.reason = path, copy, reason
        super().__init__(
            f"The registry file {path} could not be read ({reason}). "
            f"An untouched copy was saved as {copy}. Nothing was deleted. "
            f"The previous good version, if any, is {path}.bak."
        )


@dataclass
class CodeSaveResult:
    status: str  # saved | unchanged | conflict | identity_mismatch | no_code
    message: str


def _same_identity(record: DeviceRecord, mac: str, serial: str, udn: str) -> bool:
    """True if (mac, serial, udn) refers to the same physical device as record.

    Any identifier known on both sides must agree, and at least one must match.
    """
    pairs = [
        (record.mac, normalize_mac(mac)),
        (record.serial, serial or ""),
        (record.udn, udn or ""),
    ]
    compared = [(a, b) for a, b in pairs if a and b]
    return bool(compared) and all(a == b for a, b in compared)


class Registry:
    def __init__(self, path: Path):
        self.path = Path(path)
        self._lock = threading.RLock()
        self.records: list[DeviceRecord] = []
        self.load()

    # ----------------------------------------------------------- persistence
    def load(self) -> None:
        with self._lock:
            if not self.path.exists():
                self.records = []
                return
            raw = self.path.read_bytes()
            try:
                data = json.loads(raw.decode("utf-8"))
                if not isinstance(data, dict) or not isinstance(data.get("devices"), list):
                    raise ValueError("unexpected structure")
                records = [DeviceRecord.from_dict(d) for d in data["devices"]]
            except (ValueError, TypeError, UnicodeDecodeError) as exc:
                copy = self.path.with_name(
                    f"registry.corrupt-{now_iso().replace(':', '')}.json"
                )
                shutil.copy2(self.path, copy)
                raise RegistryCorruptError(self.path, copy, str(exc)) from exc
            self.records = records
            self._dedupe()

    def save(self) -> None:
        with self._lock:
            payload = {
                "schema": SCHEMA_VERSION,
                "app": "wemo-manager",
                "saved_at": now_iso(),
                "devices": [r.to_dict() for r in self.records],
            }
            text = json.dumps(payload, indent=2, sort_keys=False)
            self.path.parent.mkdir(parents=True, exist_ok=True)
            fd, tmp = tempfile.mkstemp(dir=self.path.parent, prefix=".registry-", suffix=".tmp")
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    fh.write(text)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(tmp, 0o600)
                if self.path.exists():
                    shutil.copy2(self.path, self.path.with_name(self.path.name + ".bak"))
                os.replace(tmp, self.path)
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
            # Read back: a save is only done when the file says what we wrote.
            check = json.loads(self.path.read_text(encoding="utf-8"))
            if check.get("devices") != payload["devices"]:
                raise RegistryError("Registry was written but did not read back identically.")

    # --------------------------------------------------------------- lookups
    def get(self, record_id: str) -> DeviceRecord:
        for r in self.records:
            if r.id == record_id:
                return r
        raise KeyError(record_id)

    def find_match(self, mac: str = "", serial: str = "", udn: str = "") -> DeviceRecord | None:
        """MAC first, then serial, then UDN."""
        mac = normalize_mac(mac)
        for key, value in (("mac", mac), ("serial", serial), ("udn", udn)):
            if not value:
                continue
            for r in self.records:
                if getattr(r, key) == value:
                    return r
        return None

    # ----------------------------------------------------------------- scans
    def upsert_snapshot(self, snap: Snapshot, seen_at: str | None = None) -> tuple[DeviceRecord, bool]:
        """Merge a scanned device into the registry. Returns (record, created)."""
        seen_at = seen_at or now_iso()
        with self._lock:
            mac = normalize_mac(snap.mac)
            record = self.find_match(mac, snap.serial, snap.udn)
            created = record is None
            if record is None:
                record = DeviceRecord(id=uuid.uuid4().hex[:10], first_seen=seen_at)
                self.records.append(record)
            for f in DEVICE_FIELDS:
                value = getattr(snap, f)
                if value:  # never blank out a known value with an empty one
                    setattr(record, f, value)
            # Identifiers: fill if missing; never silently replace a different one.
            if mac and not record.mac:
                record.mac = mac
            if snap.serial and not record.serial:
                record.serial = snap.serial
            if snap.udn and not record.udn:
                record.udn = snap.udn
            record.device_type = snap.device_type
            if not record.name:
                record.name = snap.reported_name
            record.last_ip = snap.ip or record.last_ip
            record.last_port = snap.port or record.last_port
            record.last_seen = seen_at
            record.online = True
            if snap.state is not None:
                record.last_state = snap.state
                record.last_brightness = snap.brightness
                record.last_state_at = seen_at
            return record, created

    def mark_offline_except(self, found_ids: set[str]) -> list[DeviceRecord]:
        offline = []
        with self._lock:
            for r in self.records:
                if r.id not in found_ids:
                    r.online = False
                    offline.append(r)
        return offline

    # ----------------------------------------------------------------- codes
    def save_code(self, record_id: str, read: HomeKitRead, overwrite: bool = False) -> CodeSaveResult:
        with self._lock:
            record = self.get(record_id)
            if not _same_identity(record, read.mac, read.serial, read.udn):
                return CodeSaveResult(
                    "identity_mismatch",
                    "The device that answered is not the device saved under this entry "
                    "(MAC/serial/UDN differ). Nothing was saved. Re-scan and try again.",
                )
            code = normalize_code(read.code)
            if code is None:
                # Never overwrite a saved code with nothing.
                if record.homekit_code:
                    return CodeSaveResult(
                        "no_code",
                        "The device did not return a code this time. Your saved code was kept.",
                    )
                record.code_status = "not available"
                record.code_note = read.note
                return CodeSaveResult("no_code", read.note or "The device did not return a HomeKit code.")
            if record.homekit_code and record.homekit_code != code and not overwrite:
                return CodeSaveResult(
                    "conflict",
                    "The device returned a different code from the one already saved. "
                    "Nothing was changed. Confirm to replace the saved code.",
                )
            unchanged = record.homekit_code == code
            record.homekit_code = code
            payload = verified_payload(read.payload, code)
            if payload is not None:
                record.homekit_payload = read.payload or ""
                record.homekit_category = payload.category_name
            elif not unchanged:
                record.homekit_payload = ""
                record.homekit_category = ""
            record.code_status = "saved"
            record.code_note = ""
            record.code_retrieved_at = now_iso()
            record.code_source = {
                "mac": normalize_mac(read.mac),
                "serial": read.serial,
                "udn": read.udn,
                "via": read.source,
            }
            return CodeSaveResult("unchanged" if unchanged else "saved", "Code saved.")

    # ------------------------------------------------------------ user edits
    def update_user_fields(self, record_id: str, **changes: str) -> DeviceRecord:
        with self._lock:
            record = self.get(record_id)
            for key, value in changes.items():
                if key not in USER_FIELDS:
                    raise ValueError(f"{key} is not editable")
                value = (value or "").strip()
                if key == "paired_in_home" and value not in PAIRED_CHOICES:
                    raise ValueError("paired_in_home must be yes, no or unknown")
                setattr(record, key, value)
            return record

    def remove(self, record_id: str) -> DeviceRecord:
        """Callers must have asked the user to confirm first."""
        with self._lock:
            record = self.get(record_id)
            self.records.remove(record)
            return record

    # --------------------------------------------------------------- dedupe
    def _dedupe(self) -> int:
        """Fold together records that share an identifier. Returns merges."""
        merged = 0
        with self._lock:
            kept: list[DeviceRecord] = []
            for r in self.records:
                twin = next(
                    (k for k in kept if (k.mac and k.mac == r.mac)
                     or (k.serial and k.serial == r.serial)
                     or (k.udn and k.udn == r.udn)),
                    None,
                )
                if twin is None:
                    kept.append(r)
                    continue
                merged += 1
                for f, value in r.to_dict().items():
                    if f == "id":
                        continue
                    current = getattr(twin, f)
                    if current in ("", None, {}, "unknown", "not read") and value not in ("", None, {}):
                        setattr(twin, f, value)
            self.records = kept
        return merged
