"""Talking to real Wemo devices through pywemo.

Every pywemo call here was checked against pywemo 2.1.2's source:

* ``pywemo.discover_devices(timeout=...)``: SSDP discovery; kwargs go to
  ``pywemo.ssdp.scan``.
* ``pywemo.setup_url_for_address(host)`` + ``pywemo.device_from_description``:
  find a device at a known IP. With no port given, pywemo probes ports
  49153, 49152, 49154, 49151, 49155 ... 49159 (``PROBE_PORTS``). DEVICE QUIRK:
  the owner's dimmer listened on 49153 rather than 49152 during setup, which
  this covers.
* Device attributes ``name, model_name, model, udn, mac, serial_number,
  firmware_version, host, port`` come from setup.xml.
* ``get_state(force_update=True)`` reads ``basicevent.GetBinaryState``;
  ``on()``, ``off()`` and ``Dimmer.set_brightness(n)`` call
  ``basicevent.SetBinaryState``; ``Dimmer.get_brightness(force_update=True)``.
* ``basicevent.GetHKSetupInfo()``: a read-only UPnP action that the device
  itself advertises (pywemo builds service methods from the device's own
  service description). Returns ``HKSetupCode`` and ``HKSetupKey``.

This module never calls reset, factory_reset, removeHomekitData,
setHKSetupState or any other action that changes pairing or settings.
"""

from __future__ import annotations

import logging
import time
from typing import Protocol

import requests
from lxml import etree

from .homekit import normalize_code, verified_payload
from .models import HomeKitRead, Snapshot, normalize_mac

# pywemo's DEBUG logs include Wi-Fi network names and device details. Keep it
# quiet; our own messages go to the activity log instead.
logging.getLogger("pywemo").setLevel(logging.WARNING)

HTTP_TIMEOUT = 6


class DeviceHandle(Protocol):
    """What the rest of the app needs from one device (real or mock)."""

    def snapshot(self) -> Snapshot: ...
    def read_homekit(self) -> HomeKitRead: ...
    def read_state(self) -> tuple[int, int | None]: ...
    def set_power(self, on: bool) -> None: ...
    def set_brightness(self, level: int) -> None: ...


class Backend(Protocol):
    def discover(self, timeout: float) -> list[DeviceHandle]: ...
    def probe(self, host: str) -> DeviceHandle | None: ...


class PywemoDevice:
    def __init__(self, dev):
        self.dev = dev

    @property
    def udn(self) -> str:
        return self.dev.udn

    def _config(self) -> dict:
        # Extra setup.xml fields (firmwareVersion, hwVersion, hkSetupCode ...).
        # pywemo keeps them in the private ``_config_any``; read defensively.
        cfg = getattr(self.dev, "_config_any", None)
        return dict(cfg) if isinstance(cfg, dict) else {}

    def read_state(self) -> tuple[int, int | None]:
        state = int(self.dev.get_state(force_update=True))
        brightness = None
        if hasattr(self.dev, "get_brightness"):
            brightness = int(self.dev.get_brightness(force_update=True))
        return state, brightness

    def snapshot(self) -> Snapshot:
        d = self.dev
        snap = Snapshot(
            reported_name=d.name,
            model_name=d.model_name,
            model_description=d.model,
            pywemo_class=type(d).__name__,
            udn=d.udn,
            mac=normalize_mac(d.mac),
            serial=d.serial_number or "",
            ip=d.host,
            port=int(d.port),
            firmware=d.firmware_version or "",
            hw_version=self._config().get("hwVersion", ""),
        )
        try:
            snap.state, snap.brightness = self.read_state()
        except Exception:  # device went quiet mid-scan; identity is still useful
            snap.state, snap.brightness = None, None
        return snap

    def _setup_xml_code(self) -> str | None:
        """Fetch setup.xml fresh and read its ``hkSetupCode`` element."""
        url = f"http://{self.dev.host}:{self.dev.port}/setup.xml"
        resp = requests.get(url, timeout=HTTP_TIMEOUT)
        resp.raise_for_status()
        root = etree.fromstring(resp.content, parser=etree.XMLParser(resolve_entities=False, no_network=True))
        for el in root.iter():
            if isinstance(el.tag, str) and etree.QName(el).localname == "hkSetupCode":
                return (el.text or "").strip() or None
        return None

    def read_homekit(self) -> HomeKitRead:
        d = self.dev
        identity = dict(mac=normalize_mac(d.mac), serial=d.serial_number or "", udn=d.udn)
        code = payload = None
        sources = []
        # 1) Live, read-only UPnP action (gives code and QR payload).
        try:
            info = d.basicevent.GetHKSetupInfo()
            code = normalize_code(info.get("HKSetupCode"))
            payload = (info.get("HKSetupKey") or "").strip() or None
            if code:
                sources.append("GetHKSetupInfo")
        except Exception:
            pass
        # 2) setup.xml hkSetupCode (what the October rescue script used).
        try:
            xml_code = normalize_code(self._setup_xml_code())
        except Exception:
            xml_code = None
        if xml_code:
            sources.append("setup.xml")
            if code and code != xml_code:
                return HomeKitRead(
                    code=None, payload=None, source="mismatch", note=(
                        "The device reported two different codes through two different "
                        "channels, so neither was saved. Please try again; if it repeats, "
                        "this device needs a closer look."
                    ), **identity)
            code = code or xml_code
        if not code:
            return HomeKitRead(
                code=None, payload=None, source="none",
                note=("This device did not report a HomeKit setup code. It may be an older "
                      "model or firmware without built-in HomeKit. See Help for bridging "
                      "options (Home Assistant, Homebridge)."),
                **identity)
        if not verified_payload(payload, code):
            payload = None  # never keep a QR payload that disagrees with the code
        return HomeKitRead(code=code, payload=payload, source="+".join(sources), **identity)

    def set_power(self, on: bool) -> None:
        self.dev.on() if on else self.dev.off()

    def set_brightness(self, level: int) -> None:
        if not hasattr(self.dev, "set_brightness"):
            raise ValueError("This device is not a dimmer.")
        self.dev.set_brightness(max(1, min(100, int(level))))


class PywemoBackend:
    def discover(self, timeout: float = 8) -> list[DeviceHandle]:
        import pywemo

        found: dict[str, PywemoDevice] = {}
        for dev in pywemo.discover_devices(timeout=timeout):
            found.setdefault(dev.udn, PywemoDevice(dev))
        return list(found.values())

    def probe(self, host: str) -> DeviceHandle | None:
        """Look for a Wemo at a known IP, trying ports 49151-49159."""
        import pywemo

        url = pywemo.setup_url_for_address(host)
        if not url:
            return None
        dev = pywemo.device_from_description(url)
        return PywemoDevice(dev) if dev else None


def wait(seconds: float) -> None:  # separated so tests can patch it out
    time.sleep(seconds)
