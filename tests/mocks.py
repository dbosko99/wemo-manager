"""Fake Wemo devices that behave like the real ones seen on the owner's LAN.

Fixture values (names, UDN families, models, firmware) mirror what the real
devices reported in December 2026. MACs, serials and codes are made up.
"""

from __future__ import annotations

from wemo_manager.homekit import normalize_code
from wemo_manager.models import HomeKitRead, Snapshot


def encode_payload(code: str, category: int, flags: int = 0b1010, setup_id: str = "AB12") -> str:
    """Build an X-HM:// payload for tests only (the app never builds one)."""
    value = int(code.replace("-", "")) | (flags << 27) | (category << 31)
    digits = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    out = ""
    while value:
        value, rem = divmod(value, 36)
        out = digits[rem] + out
    return "X-HM://" + out.rjust(9, "0") + setup_id


class MockDevice:
    def __init__(self, name, cls, udn, mac, serial, ip, port=49153, model_name="LightSwitch",
                 code=None, category=8, state=0, brightness=None, payload=None):
        self.name, self.cls, self.udn, self.mac, self.serial = name, cls, udn, mac, serial
        self.ip, self.port, self.model_name = ip, port, model_name
        self.code, self.category = code, category
        self.payload = payload if payload is not None else (encode_payload(code, category) if code else None)
        self.state, self.brightness = state, brightness
        self.fail_snapshot = False
        self.ignore_commands = False

    def snapshot(self):
        if self.fail_snapshot:
            raise ConnectionError("device stopped responding")
        return Snapshot(
            reported_name=self.name, model_name=self.model_name, model_description="Belkin Plugin Socket 1.0",
            pywemo_class=self.cls, udn=self.udn, mac=self.mac, serial=self.serial, ip=self.ip,
            port=self.port, firmware="WeMo_WW_2.00.11563.PVT-OWRT-LIGHTV2", hw_version="v3",
            state=self.state, brightness=self.brightness,
        )

    def read_homekit(self):
        code = normalize_code(self.code)
        return HomeKitRead(code=code, payload=self.payload if code else None,
                           source="GetHKSetupInfo+setup.xml" if code else "none",
                           mac=self.mac, serial=self.serial, udn=self.udn,
                           note="" if code else "This device did not report a HomeKit setup code.")

    def read_state(self):
        return self.state, self.brightness

    def set_power(self, on):
        if not self.ignore_commands:
            self.state = 1 if on else 0

    def set_brightness(self, level):
        if not self.ignore_commands:
            self.state, self.brightness = 1, level


class MockBackend:
    def __init__(self, devices, probe_only=()):
        self.devices = list(devices)  # answer SSDP
        self.probe_only = list(probe_only)  # only reachable by probing their IP

    def discover(self, timeout):
        return list(self.devices)

    def probe(self, host):
        for d in self.devices + self.probe_only:
            if d.ip == host:
                return d
        return None


def owner_devices():
    return [
        MockDevice("Wemo Dimmer", "DimmerLongPress", "uuid:Dimmer-1_0-231XXXK0100001", "24F5A2000001",
                   "231XXXK0100001", "192.168.50.11", model_name="Dimmer", code="111-22-333", category=5,
                   state=1, brightness=60),
        MockDevice("Wemo Light Switch 3-Way", "LightSwitchLongPress", "uuid:Lightswitch-3_0-221XXXS0300002",
                   "24F5A2000002", "221XXXS0300002", "192.168.50.12", code="222-33-444", state=1),
        MockDevice("Kitchen Lights", "LightSwitchLongPress", "uuid:Lightswitch-2_0-221XXXS0200003",
                   "24F5A2000003", "221XXXS0200003", "192.168.50.13", port=49154, code="333-44-555"),
        MockDevice("Plant Light", "Switch", "uuid:Socket-1_0-221XXXU0100004", "24F5A2000004",
                   "221XXXU0100004", "192.168.50.14", port=49152, model_name="Socket", code="444-55-666",
                   category=7),
    ]
