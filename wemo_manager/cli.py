"""Command line for Wemo Manager (Phase 1).

    python -m wemo_manager scan            find devices and update the saved list
    python -m wemo_manager scan --codes    ...and read + save every HomeKit code
    python -m wemo_manager list            show the saved list (codes masked)
    python -m wemo_manager reveal ID       print one device's saved code
    python -m wemo_manager where           show where data is stored

Codes are masked unless you ask for one with ``reveal``.
"""

from __future__ import annotations

import argparse
import sys

from . import paths
from .activity import ActivityLog
from .devices import PywemoBackend
from .engine import Engine
from .homekit import mask_code
from .models import format_mac
from .registry import Registry, RegistryCorruptError


def _engine() -> Engine:
    return Engine(Registry(paths.registry_path()), PywemoBackend(), ActivityLog(paths.activity_log_path()))


def _print_table(records) -> None:
    if not records:
        print("No devices saved yet. Run:  scan")
        return
    cols = ("ID", "Name", "Room", "Type", "Model", "IP", "MAC", "State", "Code", "Online")
    rows = []
    for r in records:
        state = "—" if r.last_state is None else ("on" if r.last_state else "off")
        if r.last_brightness is not None and r.device_type == "dimmer":
            state += f" {r.last_brightness}%"
        code = mask_code(r.homekit_code) if r.homekit_code else r.code_status
        rows.append((r.id, r.label, r.room or "—", r.device_type, r.model_name, r.last_ip,
                     format_mac(r.mac) or "—", state, code, "yes" if r.online else "NO"))
    widths = [max(len(str(x)) for x in col) for col in zip(cols, *rows)]
    line = lambda vals: "  ".join(str(v).ljust(w) for v, w in zip(vals, widths))  # noqa: E731
    print(line(cols))
    print(line("-" * w for w in widths))
    for row in rows:
        print(line(row))


def cmd_scan(args) -> int:
    eng = _engine()
    print(f"Scanning your network for Wemo devices (up to {args.timeout:g} seconds)...")
    result = eng.scan(timeout=args.timeout)
    for err in result.errors:
        print("  ! " + err)
    print(f"Found {len(result.found)} device(s); {len(result.new)} new; "
          f"{len(result.offline)} saved device(s) not found right now.\n")
    if args.codes:
        for r in result.found:
            res = eng.fetch_code(r.id)
            print(f"  {r.label:30s} HomeKit code: {res.status.replace('_', ' ')}"
                  + ("" if res.status in ("saved", "unchanged") else f" — {res.message}"))
        print()
    _print_table(eng.registry.records)
    print(f"\nSaved list: {paths.registry_path()}")
    return 0


def cmd_list(args) -> int:
    reg = Registry(paths.registry_path())
    _print_table(reg.records)
    print(f"\nSaved list: {paths.registry_path()}")
    return 0


def cmd_reveal(args) -> int:
    reg = Registry(paths.registry_path())
    try:
        r = reg.get(args.id)
    except KeyError:
        print("No saved device with that ID. Run 'list' to see IDs.")
        return 1
    if not r.homekit_code:
        print(f"{r.label}: no code saved ({r.code_status}). {r.code_note}")
        return 1
    print(f"{r.label}  ({r.device_type}, {format_mac(r.mac)})")
    print(f"HomeKit code: {r.homekit_code}")
    print(f"Retrieved {r.code_retrieved_at} from MAC {format_mac(r.code_source.get('mac', ''))} "
          f"via {r.code_source.get('via', '?')}")
    if r.homekit_category:
        print(f"Apple Home will show it as: {r.homekit_category}")
    return 0


def cmd_where(args) -> int:
    print(f"Data folder:  {paths.data_dir()}")
    print(f"Saved list:   {paths.registry_path()}")
    print(f"Activity log: {paths.activity_log_path()}")
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="wemo-manager", description="Local Wemo manager")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("scan", help="find devices on the network")
    p.add_argument("--timeout", type=float, default=8)
    p.add_argument("--codes", action="store_true", help="also read and save HomeKit codes")
    p.set_defaults(func=cmd_scan)
    sub.add_parser("list", help="show saved devices").set_defaults(func=cmd_list)
    p = sub.add_parser("reveal", help="show one saved code")
    p.add_argument("id")
    p.set_defaults(func=cmd_reveal)
    sub.add_parser("where", help="show data locations").set_defaults(func=cmd_where)
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except RegistryCorruptError as exc:
        print(f"\nPROBLEM: {exc}")
        return 2


if __name__ == "__main__":
    sys.exit(main())
