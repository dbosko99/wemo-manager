import json

import pytest

from tests.mocks import MockBackend, MockDevice, encode_payload, owner_devices
from wemo_manager.activity import ActivityLog, scrub
from wemo_manager.backup import (BackupError, apply_import, export_encrypted, import_encrypted,
                                 plan_import, printable_html)
from wemo_manager.engine import DeviceOffline, Engine
from wemo_manager.homekit import decode_payload, mask_code, normalize_code, verified_payload
from wemo_manager.models import DIMMER, PLUG, SWITCH, THREE_WAY, HomeKitRead
from wemo_manager.registry import Registry, RegistryCorruptError


@pytest.fixture(autouse=True)
def no_sleep(monkeypatch):
    monkeypatch.setattr("wemo_manager.engine.wait", lambda s: None)


@pytest.fixture
def home(tmp_path):
    return tmp_path


def make_engine(home, devices, **kw):
    reg = Registry(home / "registry.json")
    return Engine(reg, MockBackend(devices, **kw), ActivityLog(home / "activity.log"))


# ------------------------------------------------------------------ homekit
def test_normalize_and_mask():
    assert normalize_code("12345678") == "123-45-678"
    assert normalize_code("123-45-678") == "123-45-678"
    assert normalize_code(" 123 45 678 ") == "123-45-678"
    for bad in (None, "", "1234567", "abc-de-fgh", "123456789"):
        assert normalize_code(bad) is None
    masked = mask_code("123-45-678")
    assert not any(ch.isdigit() for ch in masked)
    assert mask_code("") == "—"


def test_payload_decodes_and_must_match_code():
    uri = encode_payload("123-45-678", category=5, setup_id="Z9Y8")
    p = decode_payload(uri)
    assert p.setup_code == "123-45-678" and p.category == 5 and p.category_name == "Lightbulb"
    assert p.setup_id == "Z9Y8" and p.flags == 0b1010 and p.version == 0
    assert verified_payload(uri, "123-45-678") is not None
    assert verified_payload(uri, "123-45-679") is None  # wrong code -> no QR
    assert decode_payload("X-HM://short") is None
    assert decode_payload("http://example") is None


# ------------------------------------------------------------ classification
def test_types_come_from_device_identity():
    types = {d.name: d.snapshot().device_type for d in owner_devices()}
    assert types == {"Wemo Dimmer": DIMMER, "Wemo Light Switch 3-Way": THREE_WAY,
                     "Kitchen Lights": SWITCH, "Plant Light": PLUG}


# --------------------------------------------------------------- merge/dedupe
def test_first_scan_on_empty_registry(home):
    eng = make_engine(home, owner_devices())
    res = eng.scan()
    assert len(res.found) == 4 and len(res.new) == 4 and not res.offline
    on_disk = json.loads((home / "registry.json").read_text())
    assert len(on_disk["devices"]) == 4


def test_rescan_never_duplicates_and_tracks_ip_change(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    devs[0].ip = "192.168.1.200"  # DHCP gave the dimmer a new address
    devs[0].name = "Renamed On Device"
    res = eng.scan()
    assert len(eng.registry.records) == 4 and not res.new
    dimmer = eng.registry.find_match(mac="24F5A2000001")
    assert dimmer.last_ip == "192.168.1.200"
    assert dimmer.reported_name == "Renamed On Device"
    assert dimmer.name == "Wemo Dimmer"  # your label is not overwritten


def test_match_by_mac_then_serial_then_udn(home):
    reg = Registry(home / "registry.json")
    snap = owner_devices()[0].snapshot()
    rec, created = reg.upsert_snapshot(snap)
    assert created
    snap.mac = ""  # some reads may miss the MAC; serial still matches
    assert reg.upsert_snapshot(snap) == (rec, False)
    snap.serial = ""
    assert reg.upsert_snapshot(snap) == (rec, False)  # UDN still matches
    assert len(reg.records) == 1
    assert rec.mac == "24F5A2000001"  # identifier kept, not blanked


def test_missing_devices_go_offline_not_deleted(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    eng.fetch_code(eng.registry.find_match(mac="24F5A2000004").id)
    eng.backend.devices = devs[:3]  # plug unplugged
    eng.backend.probe_only = []
    res = eng.scan()
    plug = eng.registry.find_match(mac="24F5A2000004")
    assert plug is not None and plug.online is False
    assert plug.homekit_code == "444-55-666"
    assert [r.id for r in res.offline] == [plug.id]
    with pytest.raises(DeviceOffline):
        eng.set_power(plug.id, True)


def test_probe_fallback_finds_device_missed_by_discovery(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    eng.backend = MockBackend(devs[:3], probe_only=[devs[3]])
    res = eng.scan()
    assert len(res.found) == 4 and not res.offline


def test_device_failing_mid_scan_is_reported_not_fatal(home):
    devs = owner_devices()
    devs[1].fail_snapshot = True
    eng = make_engine(home, devs)
    res = eng.scan()
    assert len(res.found) == 3 and res.errors


def test_duplicate_names_are_separate_devices(home):
    devs = owner_devices()
    devs[2].name = devs[1].name = "Wemo Light Switch"
    eng = make_engine(home, devs)
    eng.scan()
    assert len(eng.registry.records) == 4


def test_dedupe_on_load(home):
    reg = Registry(home / "registry.json")
    snap = owner_devices()[0].snapshot()
    reg.upsert_snapshot(snap)
    reg.records.append(type(reg.records[0])(id="dupe", mac=snap.mac, room="Hall"))
    reg.save()
    reg2 = Registry(home / "registry.json")
    assert len(reg2.records) == 1 and reg2.records[0].room == "Hall"


# --------------------------------------------------------------------- codes
def test_fetch_code_saves_with_provenance_and_payload(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000001").id
    assert eng.fetch_code(rid).status == "saved"
    rec = Registry(home / "registry.json").get(rid)  # read back from disk
    assert rec.homekit_code == "111-22-333"
    assert rec.homekit_category == "Lightbulb"
    assert rec.code_source["mac"] == "24F5A2000001" and rec.code_retrieved_at
    assert eng.fetch_code(rid).status == "unchanged"


def test_empty_code_never_overwrites_saved_code(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000002").id
    eng.fetch_code(rid)
    devs[1].code = None
    res = eng.fetch_code(rid)
    assert res.status == "no_code"
    assert Registry(home / "registry.json").get(rid).homekit_code == "222-33-444"


def test_different_code_needs_confirmation(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000002").id
    eng.fetch_code(rid)
    devs[1].code, devs[1].payload = "999-88-777", None
    assert eng.fetch_code(rid).status == "conflict"
    assert eng.registry.get(rid).homekit_code == "222-33-444"
    assert eng.fetch_code(rid, overwrite=True).status == "saved"
    assert Registry(home / "registry.json").get(rid).homekit_code == "999-88-777"


def test_code_from_another_device_is_refused(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000001").id
    other = HomeKitRead(code="555-55-555", payload=None, source="x", mac="24F5A2000009",
                        serial="OTHER", udn="uuid:Socket-1_0-OTHER")
    assert eng.registry.save_code(rid, other).status == "identity_mismatch"
    assert eng.registry.get(rid).homekit_code == ""


def test_device_without_code_is_kept_and_explained(home):
    old = MockDevice("Old Plug", "Switch", "uuid:Socket-1_0-OLD", "24F5A2000010", "OLD", "192.168.1.90",
                     model_name="Socket", code=None)
    eng = make_engine(home, [old])
    eng.scan()
    rid = eng.registry.records[0].id
    assert eng.fetch_code(rid).status == "no_code"
    rec = Registry(home / "registry.json").get(rid)
    assert rec.code_status == "not available" and "HomeKit" in rec.code_note


def test_mismatched_payload_is_dropped(home):
    devs = owner_devices()
    devs[0].payload = encode_payload("000-00-001", 5)
    eng = make_engine(home, devs)
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000001").id
    eng.fetch_code(rid)
    rec = eng.registry.get(rid)
    assert rec.homekit_code == "111-22-333" and rec.homekit_payload == ""


# ------------------------------------------------------------------- control
def test_power_and_brightness_are_read_back(home):
    devs = owner_devices()
    eng = make_engine(home, devs)
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000001").id
    assert eng.set_brightness(rid, 35).last_brightness == 35
    assert eng.set_power(rid, False).last_state == 0
    devs[0].ignore_commands = True  # device ignores us: we must not pretend it worked
    assert eng.set_power(rid, True).last_state == 0
    plug = eng.registry.find_match(mac="24F5A2000004").id
    with pytest.raises(ValueError):
        eng.set_brightness(plug, 50)


def test_user_fields_survive_rescan(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000002").id
    eng.registry.update_user_fields(rid, name="Hall 3-way", room="Hallway", notes="by stairs",
                                    paired_in_home="yes")
    eng.registry.save()
    eng.scan()
    rec = eng.registry.get(rid)
    assert (rec.name, rec.room, rec.notes, rec.paired_in_home) == ("Hall 3-way", "Hallway", "by stairs", "yes")
    with pytest.raises(ValueError):
        eng.registry.update_user_fields(rid, paired_in_home="maybe")
    with pytest.raises(ValueError):
        eng.registry.update_user_fields(rid, homekit_code="000-00-000")


# --------------------------------------------------------- corrupt / backups
def test_corrupt_registry_is_preserved_not_wiped(home):
    path = home / "registry.json"
    path.write_text("{ this is not json")
    with pytest.raises(RegistryCorruptError) as info:
        Registry(path)
    assert path.read_text() == "{ this is not json"
    assert info.value.copy.read_text() == "{ this is not json"


def test_save_keeps_previous_version(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    eng.scan()
    assert (home / "registry.json.bak").exists()
    assert oct((home / "registry.json").stat().st_mode)[-3:] == "600"


def test_encrypted_roundtrip_and_wrong_password(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    for r in list(eng.registry.records):
        eng.fetch_code(r.id)
    blob = export_encrypted(eng.registry.records, "correct horse")
    assert b"111-22-333" not in blob and b"Wemo Dimmer" not in blob
    back = import_encrypted(blob, "correct horse")
    assert {r.homekit_code for r in back} == {"111-22-333", "222-33-444", "333-44-555", "444-55-666"}
    with pytest.raises(BackupError):
        import_encrypted(blob, "wrong password")
    with pytest.raises(BackupError):
        import_encrypted(b"not a backup", "whatever1")
    with pytest.raises(BackupError):
        export_encrypted([], "short")


def test_import_into_empty_registry_restores_everything(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    for r in list(eng.registry.records):
        eng.fetch_code(r.id)
    blob = export_encrypted(eng.registry.records, "correct horse")
    fresh = Registry(home / "other.json")
    plan = plan_import(fresh, import_encrypted(blob, "correct horse"))
    assert len(plan.new) == 4
    apply_import(fresh, plan)
    assert len(Registry(home / "other.json").records) == 4


def test_import_warns_and_does_not_overwrite_without_confirmation(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    rid = eng.registry.find_match(mac="24F5A2000001").id
    eng.registry.update_user_fields(rid, room="Living room")
    backup = [r.__class__.from_dict(r.to_dict()) for r in eng.registry.records]
    b = next(r for r in backup if r.id == rid)
    b.room, b.homekit_code, b.notes = "Den", "111-22-333", "from backup"
    plan = plan_import(eng.registry, backup)
    assert len(plan.conflicts) == 1 and not plan.new
    _, _, fields = plan.conflicts[0]
    assert "room" in fields
    apply_import(eng.registry, plan, overwrite=False)
    rec = eng.registry.get(rid)
    assert rec.room == "Living room"  # conflicting value kept
    assert rec.homekit_code == "111-22-333" and rec.notes == "from backup"  # gaps filled
    apply_import(eng.registry, plan_import(eng.registry, backup), overwrite=True)
    assert eng.registry.get(rid).room == "Den"
    assert len(eng.registry.records) == 4  # never duplicated


def test_printable_sheet_is_labelled_sensitive(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    for r in list(eng.registry.records):
        eng.fetch_code(r.id)
    page = printable_html(eng.registry.records)
    assert "SENSITIVE" in page and "111-22-333" in page


# ------------------------------------------------------------ activity log
def test_activity_log_never_contains_codes(home):
    eng = make_engine(home, owner_devices())
    eng.scan()
    for r in list(eng.registry.records):
        eng.fetch_code(r.id)
    eng.activity.add("oops", "code 123-45-678 or 12345678 X-HM://ABCDEFGHI1234")
    text = (home / "activity.log").read_text()
    for code in ("111-22-333", "222-33-444", "123-45-678", "12345678", "X-HM://"):
        assert code not in text
    assert scrub("192.168.50.11 port 49153") == "192.168.50.11 port 49153"
