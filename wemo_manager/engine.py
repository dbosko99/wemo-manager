"""The core actions, shared by the command line and (later) the web UI.

Each action verifies its end state instead of trusting a library's success:
scans save and re-read the registry, codes are re-read from the saved file,
and on/off/brightness changes are read back from the device.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

from .activity import ActivityLog, now_iso
from .devices import Backend, DeviceHandle, wait
from .models import DIMMER, DeviceRecord
from .registry import CodeSaveResult, Registry


@dataclass
class ScanResult:
    found: list[DeviceRecord] = field(default_factory=list)
    new: list[DeviceRecord] = field(default_factory=list)
    offline: list[DeviceRecord] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)


class DeviceOffline(Exception):
    pass


class Engine:
    def __init__(self, registry: Registry, backend: Backend, activity: ActivityLog):
        self.registry = registry
        self.backend = backend
        self.activity = activity
        self.live: dict[str, DeviceHandle] = {}  # record id -> handle from last scan

    # ------------------------------------------------------------------ scan
    def scan(self, timeout: float = 8) -> ScanResult:
        result = ScanResult()
        self.activity.add("Scan started", f"timeout {timeout}s")
        try:
            handles = list(self.backend.discover(timeout))
        except Exception as exc:
            result.errors.append(f"Network discovery failed: {exc}")
            handles = []

        snaps = []
        for h in handles:
            try:
                snaps.append((h, h.snapshot()))
            except Exception as exc:
                result.errors.append(f"A device answered discovery but then stopped responding ({exc}).")

        # Saved devices that SSDP missed: probe their last IP on ports 49151-49159.
        seen_udns = {s.udn for _, s in snaps}
        missing = [r for r in self.registry.records if r.last_ip and r.udn not in seen_udns]
        if missing:
            with ThreadPoolExecutor(max_workers=8) as pool:
                for record, handle in zip(missing, pool.map(self._safe_probe, [r.last_ip for r in missing])):
                    if handle is None:
                        continue
                    try:
                        snap = handle.snapshot()
                    except Exception:
                        continue
                    if snap.udn not in seen_udns:
                        snaps.append((handle, snap))
                        seen_udns.add(snap.udn)

        found_ids = set()
        for handle, snap in snaps:
            record, created = self.registry.upsert_snapshot(snap)
            found_ids.add(record.id)
            self.live[record.id] = handle
            result.found.append(record)
            if created:
                result.new.append(record)
                self.activity.add("New device found", f"{record.label} ({record.device_type}) at {snap.ip}")
        result.offline = self.registry.mark_offline_except(found_ids)
        for r in result.offline:
            self.live.pop(r.id, None)
        self.registry.save()
        self.registry.load()  # verify what is on disk
        self.activity.add(
            "Scan finished",
            f"{len(result.found)} found, {len(result.new)} new, {len(result.offline)} saved but not found",
        )
        return result

    def _safe_probe(self, host: str) -> DeviceHandle | None:
        try:
            return self.backend.probe(host)
        except Exception:
            return None

    def handle(self, record_id: str) -> DeviceHandle:
        h = self.live.get(record_id)
        if h is None:
            raise DeviceOffline("This device was not found in the last scan. Scan again first.")
        return h

    # ----------------------------------------------------------------- codes
    def fetch_code(self, record_id: str, overwrite: bool = False) -> CodeSaveResult:
        record = self.registry.get(record_id)
        read = self.handle(record_id).read_homekit()
        result = self.registry.save_code(record_id, read, overwrite=overwrite)
        if result.status in ("saved", "unchanged", "no_code"):
            self.registry.save()
            self.registry.load()
            saved = self.registry.get(record_id)
            if read.code and result.status != "no_code" and saved.homekit_code != read.code:
                return CodeSaveResult("error", "The code did not read back from the registry file correctly.")
        self.activity.add(f"HomeKit code {result.status.replace('_', ' ')}", record.label)
        return result

    # --------------------------------------------------------------- control
    def refresh(self, record_id: str) -> DeviceRecord:
        record = self.registry.get(record_id)
        state, brightness = self.handle(record_id).read_state()
        record.last_state, record.last_brightness, record.last_state_at = state, brightness, now_iso()
        record.online = True
        self.registry.save()
        return record

    def set_power(self, record_id: str, on: bool) -> DeviceRecord:
        record = self.registry.get(record_id)
        h = self.handle(record_id)
        h.set_power(on)
        wait(0.6)
        state, brightness = h.read_state()  # read back, do not assume
        record.last_state, record.last_brightness, record.last_state_at = state, brightness, now_iso()
        self.registry.save()
        ok = state == (1 if on else 0)
        self.activity.add(
            f"Turned {'on' if on else 'off'}" if ok else "Power change not confirmed",
            f"{record.label}: device now reports {'on' if state else 'off'}",
        )
        return record

    def set_brightness(self, record_id: str, level: int) -> DeviceRecord:
        record = self.registry.get(record_id)
        if record.device_type != DIMMER:
            raise ValueError("Brightness is only available on dimmers.")
        h = self.handle(record_id)
        h.set_brightness(level)
        wait(0.6)
        state, brightness = h.read_state()
        record.last_state, record.last_brightness, record.last_state_at = state, brightness, now_iso()
        self.registry.save()
        self.activity.add("Brightness set", f"{record.label}: device now reports {brightness}%")
        return record
