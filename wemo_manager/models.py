"""Data shapes shared by the device layer, the registry and the UI."""

from __future__ import annotations

import re
from dataclasses import asdict, dataclass, field
from typing import Optional

# Device kinds shown to the user.
DIMMER = "dimmer"
THREE_WAY = "3-way switch"
SWITCH = "light switch"
PLUG = "plug"
OTHER = "other"

PAIRED_CHOICES = ("yes", "no", "unknown")


def normalize_mac(mac: str | None) -> str:
    """Upper-case hex, no separators ('' if missing or malformed)."""
    if not mac:
        return ""
    hexchars = re.sub(r"[^0-9A-Fa-f]", "", mac).upper()
    return hexchars if len(hexchars) == 12 else ""


def format_mac(mac: str) -> str:
    return ":".join(mac[i : i + 2] for i in range(0, 12, 2)) if mac else ""


def udn_family(udn: str | None) -> str:
    """'uuid:Lightswitch-3_0-221...' -> 'Lightswitch-3_0'."""
    if not udn or not udn.startswith("uuid:"):
        return ""
    parts = udn[5:].split("-")
    return "-".join(parts[:2]) if len(parts) >= 2 else parts[0]


def classify(pywemo_class: str, udn: str) -> str:
    """Work out what kind of device this is from what the device reports.

    pywemo chooses its class from the device's UDN prefix (see
    pywemo/discovery.py: device_from_uuid_and_location). pywemo has no
    separate class for the 3-way switch: both the regular light switch and
    the 3-way come back as LightSwitchLongPress with modelName "LightSwitch".

    DEVICE QUIRK: on the owner's network (Dec 2026) the 3-way switch (LS3W)
    reports UDN family "Lightswitch-3_0" and hwVersion v3, while the regular
    light switch reports "Lightswitch-2_0". We use that to tell them apart.
    The HomeKit category inside the device's setup payload is a second,
    independent signal (both switches are category 8 "Switch"; the dimmer is
    category 5 "Lightbulb", which is why Apple Home should give it brightness).
    """
    family = udn_family(udn)
    if pywemo_class.startswith("Dimmer") or family.startswith("Dimmer"):
        return DIMMER
    if family.startswith("Lightswitch-3_0"):
        return THREE_WAY
    if pywemo_class.startswith("LightSwitch") or family.startswith("Lightswitch"):
        return SWITCH
    if pywemo_class in ("Switch", "Insight", "OutdoorPlug") or family.startswith(
        ("Socket", "Insight", "OutdoorPlug")
    ):
        return PLUG
    return OTHER


@dataclass
class Snapshot:
    """What one device told us during a scan or refresh. No secrets here."""

    reported_name: str
    model_name: str
    model_description: str
    pywemo_class: str
    udn: str
    mac: str
    serial: str
    ip: str
    port: int
    firmware: str = ""
    hw_version: str = ""
    state: Optional[int] = None  # 0 off, 1 on, None unknown
    brightness: Optional[int] = None  # dimmers only

    @property
    def device_type(self) -> str:
        return classify(self.pywemo_class, self.udn)


@dataclass
class HomeKitRead:
    """The result of reading a device's HomeKit code. Contains secrets."""

    code: Optional[str]  # XXX-XX-XXX or None if the device has none
    payload: Optional[str]  # X-HM://... only if verified against code
    source: str  # which read path produced the code
    mac: str  # identity of the device the code was read from
    serial: str
    udn: str
    note: str = ""  # plain-English explanation when code is None


@dataclass
class DeviceRecord:
    """One saved device in the registry."""

    id: str
    name: str = ""  # your label (editable)
    reported_name: str = ""  # the name the device itself reports
    room: str = ""
    device_type: str = OTHER
    model_name: str = ""
    model_description: str = ""
    pywemo_class: str = ""
    udn: str = ""
    mac: str = ""
    serial: str = ""
    last_ip: str = ""
    last_port: int = 0
    firmware: str = ""
    hw_version: str = ""
    homekit_code: str = ""  # XXX-XX-XXX, secret
    homekit_payload: str = ""  # X-HM://..., secret (encodes the code)
    homekit_category: str = ""  # e.g. "Lightbulb"; how Apple Home shows it
    code_status: str = "not read"  # "saved" | "not available" | "not read"
    code_retrieved_at: str = ""
    code_source: dict = field(default_factory=dict)  # {mac, serial, udn, via}
    code_note: str = ""
    paired_in_home: str = "unknown"
    notes: str = ""
    first_seen: str = ""
    last_seen: str = ""
    online: bool = False
    last_state: Optional[int] = None
    last_brightness: Optional[int] = None
    last_state_at: str = ""

    def to_dict(self) -> dict:
        return asdict(self)

    @classmethod
    def from_dict(cls, data: dict) -> "DeviceRecord":
        known = {f for f in cls.__dataclass_fields__}  # type: ignore[attr-defined]
        return cls(**{k: v for k, v in data.items() if k in known})

    @property
    def label(self) -> str:
        return self.name or self.reported_name or self.id
