"""HomeKit setup code helpers: normalising, masking and checking the QR payload.

Where the code comes from (verified against real devices, Dec 2026):

* Each later-model Wemo answers the read-only UPnP action
  ``basicevent.GetHKSetupInfo`` with two fields:
    - ``HKSetupCode``: the 8-digit setup code, e.g. ``123-45-678``
    - ``HKSetupKey``:  the full HomeKit setup payload, ``X-HM://`` + 9 base-36
      characters + a 4-character setup ID. This is exactly what Apple's QR code
      on an accessory label encodes.
* The same code is also published in the device's ``setup.xml`` as the
  non-standard element ``hkSetupCode``. That is what the original rescue
  script read (via pywemo's private ``_config_any``).

Setup payload layout (HomeKit Accessory Protocol setup payload, as implemented
in Apple's open-source HomeKit ADK, HAPAccessorySetup.c): the 9 base-36 digits
encode a 45-bit integer:

    bits 43-45  version (0)
    bits 39-42  reserved (0)
    bits 31-38  accessory category (5 = Lightbulb, 7 = Outlet, 8 = Switch ...)
    bits 27-30  flags (transport bits)
    bits 0-26   the 8-digit setup code as an integer

We never *build* a payload ourselves. We only show a QR code for the payload
the device itself supplied, and only after checking that the code embedded in
it equals the device's reported setup code. A wrong QR code is worse than none.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

PAYLOAD_PREFIX = "X-HM://"
_PAYLOAD_RE = re.compile(r"^X-HM://([0-9A-Z]{9})([0-9A-Z]{4})$")

# HomeKit accessory categories we expect from Wemo devices.
CATEGORY_NAMES = {
    1: "Other",
    2: "Bridge",
    5: "Lightbulb",
    7: "Outlet",
    8: "Switch",
}


def normalize_code(raw: str | None) -> str | None:
    """Return the code as ``XXX-XX-XXX`` or None if it is not a valid code."""
    if raw is None:
        return None
    digits = re.sub(r"[\s-]", "", str(raw))
    if not re.fullmatch(r"\d{8}", digits):
        return None
    return f"{digits[:3]}-{digits[3:5]}-{digits[5:]}"


def mask_code(code: str | None) -> str:
    """What the UI shows before you click "reveal". Never reveals any digit."""
    return "•••-••-•••" if code else "—"


@dataclass(frozen=True)
class SetupPayload:
    setup_code: str  # XXX-XX-XXX
    category: int
    flags: int
    version: int
    setup_id: str

    @property
    def category_name(self) -> str:
        return CATEGORY_NAMES.get(self.category, f"Category {self.category}")


def decode_payload(uri: str | None) -> SetupPayload | None:
    """Decode an ``X-HM://`` payload; return None if it is not well formed."""
    if not uri:
        return None
    match = _PAYLOAD_RE.match(uri.strip())
    if not match:
        return None
    value = int(match.group(1), 36)
    if value >> 46:
        return None
    code_int = value & ((1 << 27) - 1)
    if code_int > 99_999_999:
        return None
    return SetupPayload(
        setup_code=normalize_code(f"{code_int:08d}"),  # type: ignore[arg-type]
        category=(value >> 31) & 0xFF,
        flags=(value >> 27) & 0xF,
        version=(value >> 43) & 0x7,
        setup_id=match.group(2),
    )


def verified_payload(uri: str | None, code: str | None) -> SetupPayload | None:
    """Return the decoded payload only if it embeds exactly ``code``."""
    payload = decode_payload(uri)
    if payload is None or normalize_code(code) is None:
        return None
    if payload.setup_code != normalize_code(code):
        return None
    return payload
