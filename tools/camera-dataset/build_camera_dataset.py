#!/usr/bin/env python3
"""Build a compact enforcement-camera dataset from OpenStreetMap (ODbL).

Spike for the camera layer designed in docs/ALPHA-FEATURE-FEASIBILITY.md §10:
fetch speed cameras and enforcement relations for a bounding box via the
Overpass API, normalize them to the schema the app consumes, and write JSON.

Output schema (consumed by CameraPin in navapp/Sources/Core/AlphaFeatures.swift):
  {"generated": "<iso8601>", "bbox": [south, west, north, east],
   "source": "OpenStreetMap via Overpass API (ODbL)",
   "cameras": [{"id": "osm:node:123", "lat": 21.0, "lon": 105.8,
                "kind": "speed"|"redLightSpeed"|"enforcement"|"other",
                "dir_deg": null | 0..360, "source": "osm"}]}

Notes:
- OSM coverage is sparse (measured 2026-12-15: 8 speed_camera nodes in
  greater Hanoi). This is a starting layer, not enforcement coverage.
- Production refresh path (not yet scripted): Geofabrik Vietnam PBF ->
  `osmium tags-filter` for the same objects -> feed the elements through
  the same normalization below. The Overpass mode here is the spike path;
  it is rate-limited and dies with 502s under load (retries included).

Usage:
  python3 tools/camera-dataset/build_camera_dataset.py [--bbox S,W,N,E]
      [--out tools/camera-dataset/cameras-hanoi.json]
"""
import argparse
import json
import sys
import time
import urllib.parse
import urllib.request
from datetime import datetime, timezone

ENDPOINTS = [
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.nchc.org.tw/api/interpreter",
]
QUERIES = {
    # `out body`, not `out tags`: tags-only replies omit lat/lon.
    "nodes": '[out:json][timeout:120]; node[highway=speed_camera]({bbox}); out body;',
    "enforcement": '[out:json][timeout:120]; '
                   'relation[type=enforcement]({bbox}); '
                   'out body; node(r); '
                   'out body;',
}


def fetch(query, label):
    data = urllib.parse.urlencode({"data": query}).encode()
    last = None
    for attempt in range(3):
        for ep in ENDPOINTS:
            try:
                req = urllib.request.Request(
                    ep, data=data, headers={"User-Agent": "pebbleopennav-camera-dataset-spike"})
                with urllib.request.urlopen(req, timeout=150) as r:
                    body = r.read().decode()
                parsed = json.loads(body)  # mirrors sometimes answer HTML error pages
                print(f"  {label}: ok via {ep.split('/')[2]}", file=sys.stderr)
                return parsed.get("elements", [])
            except Exception as e:  # noqa: BLE001 - retry across mirrors on purpose
                last = e
                print(f"  {label}: {ep} failed ({e}); trying next", file=sys.stderr)
                time.sleep(2)
        print(f"  {label}: attempt {attempt + 1} failed, backing off", file=sys.stderr)
        time.sleep(5 * (attempt + 1))
    raise RuntimeError(f"{label}: all Overpass endpoints failed: {last}")


CARDINAL_DEG = {
    "N": 0.0, "NNE": 22.5, "NE": 45.0, "ENE": 67.5,
    "E": 90.0, "ESE": 112.5, "SE": 135.0, "SSE": 157.5,
    "S": 180.0, "SSW": 202.5, "SW": 225.0, "WSW": 247.5,
    "W": 270.0, "WNW": 292.5, "NW": 315.0, "NNW": 337.5,
}
VALID_KINDS = {
    "speed", "redLightSpeed", "enforcement", "busLane", "hov",
    "phoneUse", "followingDistance", "noise", "dummy", "other",
}


def kind_for(tags):
    enforcement = (tags.get("enforcement") or "").strip().lower()
    if "traffic_light" in enforcement or "traffic_signals" in enforcement or "red_light" in enforcement:
        return "redLightSpeed" if ("speed" in enforcement or "maxspeed" in enforcement) else "enforcement"
    if enforcement in ("speed_camera", "maxspeed", "average_speed") or tags.get("highway") == "speed_camera":
        return "speed"
    if enforcement in ("bus_lane", "buslane"):
        return "busLane"
    if enforcement == "hov":
        return "hov"
    if enforcement in ("phone", "phone_use", "mobile_phone"):
        return "phoneUse"
    if enforcement in ("distance", "following_distance", "tailgating"):
        return "followingDistance"
    if enforcement == "noise":
        return "noise"
    if enforcement == "dummy":
        return "dummy"
    return "other"


def dir_deg(tags):
    for key in ("direction", "bearing"):
        raw = tags.get(key)
        if raw is None:
            continue
        parts = [p.strip() for p in str(raw).split(";") if p.strip()]
        if not parts:
            continue
        if any(p.lower() in ("both", "all", "forward", "backward") for p in parts) and len(parts) > 1:
            return None
        for part in parts:
            up = part.upper()
            if up in CARDINAL_DEG:
                return CARDINAL_DEG[up]
            try:
                return float(part) % 360
            except ValueError:
                continue
    return None


def self_test():
    assert kind_for({"highway": "speed_camera"}) == "speed"
    assert kind_for({"enforcement": "maxspeed"}) == "speed"
    assert kind_for({"enforcement": "average_speed"}) == "speed"
    assert kind_for({"enforcement": "traffic_signals"}) == "enforcement"
    assert kind_for({"enforcement": "traffic_signals;maxspeed"}) == "redLightSpeed"
    assert kind_for({"enforcement": "bus_lane"}) == "busLane"
    assert kind_for({"enforcement": "unknown_future_tag"}) == "other"
    assert kind_for({}) == "other"

    assert dir_deg({"direction": "90"}) == 90.0
    assert dir_deg({"direction": "-30"}) == 330.0
    assert dir_deg({"direction": "NE"}) == 45.0
    assert dir_deg({"bearing": "ssw"}) == 202.5
    assert dir_deg({"direction": "120;300"}) == 120.0
    assert dir_deg({"direction": "forward;backward"}) is None
    assert dir_deg({}) is None

    sample_path = "tools/camera-dataset/cameras-hanoi.json"
    with open(sample_path, "r") as f:
        data = json.load(f)
    for cam in data["cameras"]:
        assert cam["kind"] in VALID_KINDS, f"Invalid kind: {cam['kind']}"
    print("camera-dataset self-test OK")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bbox", default="20.9,105.6,21.25,106.1",
                    help="south,west,north,east (default: greater Hanoi)")
    ap.add_argument("--out", default="tools/camera-dataset/cameras-hanoi.json")
    ap.add_argument("--self-test", action="store_true", help="run offline schema/parser checks and exit")
    args = ap.parse_args()
    if args.self_test:
        self_test()
        return
    bbox = [float(v) for v in args.bbox.split(",")]
    bbox_s = ",".join(str(v) for v in bbox)

    cameras = {}

    for el in fetch(QUERIES["nodes"].format(bbox=bbox_s), "speed_camera nodes"):
        if el.get("type") != "node":
            continue
        tags = el.get("tags", {})
        cameras[f"osm:node:{el['id']}"] = {
            "id": f"osm:node:{el['id']}", "lat": el["lat"], "lon": el["lon"],
            "kind": kind_for(tags), "dir_deg": dir_deg(tags), "source": "osm",
        }

    # Enforcement relations: the device node is a member with role "device"
    # (older mappings use no role); fall back to any member node.
    elements = fetch(QUERIES["enforcement"].format(bbox=bbox_s), "enforcement relations")
    nodes_by_id = {e["id"]: e for e in elements if e.get("type") == "node"}
    for el in elements:
        if el.get("type") != "relation":
            continue
        tags = el.get("tags", {})
        members = el.get("members", [])
        device = next((m for m in members if m.get("role") == "device"), None)
        if device is None:
            device = next((m for m in members if m.get("type") == "node"), None)
        if device is None or device.get("ref") not in nodes_by_id:
            continue
        # Full node output follows the relation in the same response; if the
        # mirror returned only counts, skip rather than guess coordinates.
        node = nodes_by_id[device["ref"]]
        if "lat" not in node:
            continue
        merged = {**node.get("tags", {}), **tags}
        cameras[f"osm:relation:{el['id']}"] = {
            "id": f"osm:relation:{el['id']}", "lat": node["lat"], "lon": node["lon"],
            "kind": kind_for(merged), "dir_deg": dir_deg(merged), "source": "osm",
        }

    # An enforcement relation's device is often the speed_camera node itself:
    # dedupe same point + kind, preferring the node entry.
    deduped = {}
    for cam in sorted(cameras.values(), key=lambda c: c["id"]):
        key = (round(cam["lat"], 7), round(cam["lon"], 7), cam["kind"])
        deduped.setdefault(key, cam)

    out = {
        "generated": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "bbox": bbox,
        "source": "OpenStreetMap via Overpass API (ODbL)",
        "cameras": sorted(deduped.values(), key=lambda c: (c["lat"], c["lon"], c["id"])),
    }
    with open(args.out, "w") as f:
        json.dump(out, f, indent=1, ensure_ascii=False)
        f.write("\n")
    kinds = {}
    for c in out["cameras"]:
        kinds[c["kind"]] = kinds.get(c["kind"], 0) + 1
    print(f"wrote {args.out}: {len(out['cameras'])} cameras {kinds}")


if __name__ == "__main__":
    main()
