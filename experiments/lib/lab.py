#!/usr/bin/env python3
"""Helpers for the kind etcd lab. Stdout is either a byte count or shell assignments."""

import json
import sys


def _shell_quote(value: str) -> str:
    return "'" + value.replace("'", "'\"'\"'") + "'"


def status_shell(raw: str) -> None:
    data = json.loads(raw)
    if isinstance(data, list):
        if not data:
            raise SystemExit("empty etcd endpoint status")
        data = data[0]
    status = data.get("Status", data)
    header = status.get("header") or {}
    db = int(status.get("dbSize") or 0)
    used = int(status.get("dbSizeInUse") or 0)
    gap = max(db - used, 0)
    pct = (100.0 * gap / db) if db else 0.0
    errors = status.get("errors") or []
    if isinstance(errors, str):
        err = errors
    else:
        err = ",".join(str(item) for item in errors)
    version = str(status.get("version") or "")
    print(f"dbSize={db}")
    print(f"dbSizeInUse={used}")
    print(f"dbGap={gap}")
    print(f"fragPct={pct:.1f}")
    print(f"revision={int(header.get('revision') or 0)}")
    print(f"version={_shell_quote(version)}")
    print(f"errors={_shell_quote(err)}")


def manifest_quota(path: str, mode: str) -> None:
    quota = None if mode == "default" else mode
    if quota is not None and not quota.lstrip("-").isdigit():
        raise SystemExit(f"quota must be an integer byte count or 'default', got {mode}")
    lines = open(path).read().splitlines()
    already = any(line.strip().startswith("- --quota-backend-bytes") for line in lines)
    out = []
    written = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("- --quota-backend-bytes"):
            if quota is None or written:
                continue
            indent = line[: len(line) - len(line.lstrip())]
            out.append(f"{indent}- --quota-backend-bytes={quota}")
            written = True
            continue
        out.append(line)
        if quota is not None and not already and not written and stripped == "- etcd":
            indent = line[: len(line) - len(line.lstrip())]
            out.append(f"{indent}- --quota-backend-bytes={quota}")
            written = True
    if quota is not None and not written:
        raise SystemExit("etcd command entry not found in manifest")
    with open(path, "w") as fh:
        fh.write("\n".join(out) + "\n")


def _walk_strings(obj, acc):
    if isinstance(obj, str):
        acc.append(obj)
    elif isinstance(obj, dict):
        for value in obj.values():
            _walk_strings(value, acc)
    elif isinstance(obj, list):
        for value in obj:
            _walk_strings(value, acc)


def inspect_quota(raw: str) -> None:
    strings = []
    _walk_strings(json.loads(raw), strings)
    quota = "default"
    for item in strings:
        marker = "--quota-backend-bytes="
        if marker in item:
            quota = item.split(marker, 1)[1].split()[0].strip("\"'")
    print(quota)


def manifest_fields(path: str) -> None:
    name = peer = token = image = ""
    for line in open(path):
        stripped = line.strip()
        body = stripped[1:].strip() if stripped.startswith("- ") else stripped
        if body.startswith("--name="):
            name = body.split("=", 1)[1]
        elif body.startswith("--initial-advertise-peer-urls="):
            peer = body.split("=", 1)[1]
        elif body.startswith("--initial-cluster-token="):
            token = body.split("=", 1)[1]
        elif stripped.startswith("image:") and "imagePullPolicy" not in stripped:
            image = stripped.split("image:", 1)[1].strip()
    print(f"etcd_name={_shell_quote(name)}")
    print(f"etcd_peer={_shell_quote(peer)}")
    print(f"etcd_token={_shell_quote(token)}")
    print(f"etcd_image={_shell_quote(image)}")


def main() -> None:
    cmd = sys.argv[1]
    if cmd == "status":
        status_shell(sys.stdin.read())
    elif cmd == "manifest-quota":
        manifest_quota(sys.argv[2], sys.argv[3])
    elif cmd == "inspect-quota":
        inspect_quota(sys.stdin.read())
    elif cmd == "manifest-fields":
        manifest_fields(sys.argv[2])
    else:
        raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
