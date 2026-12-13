#!/usr/bin/env python3
"""Extract named POIs from a Geofabrik Israel .osm.pbf (pure python,
no pyosmium available) into osm-raw/<city>.json in the exact shape
osm_fetch.py writes, so osm_process.py works unchanged.

Why: public Overpass instances were at capacity (502/504) on
2026-12-13; the Geofabrik extract is the same OSM data, free.
POI filter mirrors osm_fetch.build_groups: named (name/name:he/
name:ru/name:en) restaurant/fast_food/cafe/ice_cream/bar/pub/
nightclub/biergarten, leisure park/beach_resort/sports_centre/
fitness_centre, natural=beach, shop=marketplace, tourism
viewpoint/attraction/museum/gallery. A POI is filed under every
city centre within 6000 m (same as the Overpass around: queries).
"""
import json, math, os, struct, sys, zlib
from collections import defaultdict

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(BASE)
RAW_DIR = os.path.join(BASE, "osm-raw")
PBF = os.path.join(BASE, "israel.osm.pbf")
RADIUS = 6000.0

AMENITY = {"restaurant", "fast_food", "cafe", "ice_cream", "bar",
           "pub", "nightclub", "biergarten"}
LEISURE = {"park", "beach_resort", "sports_centre", "fitness_centre"}
TOURISM = {"viewpoint", "attraction", "museum", "gallery"}


def is_poi(tags):
    if not any(tags.get(k) for k in ("name", "name:he", "name:ru", "name:en")):
        return False
    return (tags.get("amenity") in AMENITY
            or tags.get("leisure") in LEISURE
            or tags.get("tourism") in TOURISM
            or tags.get("natural") == "beach"
            or tags.get("shop") == "marketplace")


# ---------- minimal protobuf wire reader ----------
def varint(buf, pos):
    result = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, pos
        shift += 7


def fields(buf):
    """Yield (field_no, wire_type, value) — value int or bytes."""
    pos, n = 0, len(buf)
    while pos < n:
        key, pos = varint(buf, pos)
        no, wt = key >> 3, key & 7
        if wt == 0:
            v, pos = varint(buf, pos)
            yield no, wt, v
        elif wt == 2:
            ln, pos = varint(buf, pos)
            yield no, wt, buf[pos:pos + ln]
            pos += ln
        elif wt == 5:
            yield no, wt, buf[pos:pos + 4]
            pos += 4
        elif wt == 1:
            yield no, wt, buf[pos:pos + 8]
            pos += 8
        else:
            raise ValueError(f"bad wire type {wt}")


def packed_ints(data):
    out, pos, n = [], 0, len(data)
    while pos < n:
        v, pos = varint(data, pos)
        out.append(v)
    return out


def zigzag(v):
    return (v >> 1) ^ -(v & 1)


def blocks(path):
    """Yield decompressed PrimitiveBlock bytes."""
    with open(path, "rb") as f:
        while True:
            head = f.read(4)
            if len(head) < 4:
                return
            hlen = struct.unpack(">I", head)[0]
            header = f.read(hlen)
            btype, dsize = None, None
            for no, wt, v in fields(header):
                if no == 1:
                    btype = v.decode()
                elif no == 3:
                    dsize = v
            blob = f.read(dsize)
            if btype != "OSMData":
                continue
            raw = None
            for no, wt, v in fields(blob):
                if no == 1:
                    raw = v
                elif no == 3:
                    raw = zlib.decompress(v)
            if raw is not None:
                yield raw


def parse_block(raw):
    """Return (strings, groups, granularity, lat_off, lon_off)."""
    strings, groups = [], []
    gran, lat_off, lon_off = 100, 0, 0
    for no, wt, v in fields(raw):
        if no == 1:  # stringtable
            for n2, w2, v2 in fields(v):
                if n2 == 1:
                    strings.append(v2.decode("utf-8", "replace"))
        elif no == 2:
            groups.append(v)
        elif no == 17:
            gran = v
        elif no == 19:
            lat_off = zigzag(v) if False else v  # int64, two's complement below
            if lat_off >= 1 << 63:
                lat_off -= 1 << 64
        elif no == 20:
            lon_off = v
            if lon_off >= 1 << 63:
                lon_off -= 1 << 64
    return strings, groups, gran, lat_off, lon_off


def tags_of(strings, keys, vals):
    return {strings[k]: strings[v] for k, v in zip(keys, vals)}


def scan_pois():
    """Pass 1: POI nodes (with coords) + POI ways (refs, no coords yet)."""
    poi_nodes, poi_ways = [], []
    for raw in blocks(PBF):
        strings, groups, gran, lat_off, lon_off = parse_block(raw)
        for g in groups:
            for no, wt, v in fields(g):
                if no == 2:  # dense nodes
                    ids, lats, lons, kv = [], [], [], []
                    for n2, w2, v2 in fields(v):
                        if n2 == 1:
                            ids = packed_ints(v2)
                        elif n2 == 8:
                            lats = packed_ints(v2)
                        elif n2 == 9:
                            lons = packed_ints(v2)
                        elif n2 == 10:
                            kv = packed_ints(v2)
                    nid = lat = lon = 0
                    ki = 0
                    for i in range(len(ids)):
                        nid += zigzag(ids[i])
                        lat += zigzag(lats[i])
                        lon += zigzag(lons[i])
                        keys, vals = [], []
                        while ki < len(kv) and kv[ki] != 0:
                            keys.append(kv[ki])
                            vals.append(kv[ki + 1])
                            ki += 2
                        ki += 1
                        if keys:
                            tags = tags_of(strings, keys, vals)
                            if is_poi(tags):
                                poi_nodes.append({
                                    "type": "node", "id": nid, "tags": tags,
                                    "lat": 1e-9 * (lat_off + gran * lat),
                                    "lon": 1e-9 * (lon_off + gran * lon),
                                })
                elif no == 3:  # ways
                    wid, keys, vals, refs = None, [], [], []
                    for n2, w2, v2 in fields(v):
                        if n2 == 1:
                            wid = v2
                        elif n2 == 2:
                            keys = packed_ints(v2)
                        elif n2 == 3:
                            vals = packed_ints(v2)
                        elif n2 == 8:
                            refs = [zigzag(x) for x in packed_ints(v2)]
                    if keys:
                        tags = tags_of(strings, keys, vals)
                        if is_poi(tags):
                            # delta-decode refs
                            acc, out = 0, []
                            for r in refs:
                                acc += r
                                out.append(acc)
                            poi_ways.append({"type": "way", "id": wid,
                                             "tags": tags, "refs": out})
    return poi_nodes, poi_ways


def resolve_way_centers(poi_ways):
    """Pass 2: node coords only for refs of POI ways."""
    want = set()
    for w in poi_ways:
        want.update(w["refs"])
    coords = {}
    for raw in blocks(PBF):
        if len(coords) >= len(want):
            break
        strings, groups, gran, lat_off, lon_off = parse_block(raw)
        for g in groups:
            for no, wt, v in fields(g):
                if no != 2:
                    continue
                ids, lats, lons = [], [], []
                for n2, w2, v2 in fields(v):
                    if n2 == 1:
                        ids = packed_ints(v2)
                    elif n2 == 8:
                        lats = packed_ints(v2)
                    elif n2 == 9:
                        lons = packed_ints(v2)
                nid = lat = lon = 0
                for i in range(len(ids)):
                    nid += zigzag(ids[i])
                    lat += zigzag(lats[i])
                    lon += zigzag(lons[i])
                    if nid in want:
                        coords[nid] = (1e-9 * (lat_off + gran * lat),
                                       1e-9 * (lon_off + gran * lon))
    out = []
    for w in poi_ways:
        pts = [coords[r] for r in w["refs"] if r in coords]
        if not pts:
            continue
        out.append({
            "type": "way", "id": w["id"], "tags": w["tags"],
            "center": {"lat": sum(p[0] for p in pts) / len(pts),
                       "lon": sum(p[1] for p in pts) / len(pts)},
        })
    return out


def haversine(lat1, lng1, lat2, lng2):
    R = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * R * math.asin(math.sqrt(a))


def main():
    cities = json.load(open(os.path.join(ROOT, "app-flutter/assets/cities.json")))
    print("pass 1: scanning POIs...", flush=True)
    nodes, ways = scan_pois()
    print(f"poi nodes={len(nodes)} poi ways={len(ways)}", flush=True)
    print("pass 2: way centres...", flush=True)
    way_els = resolve_way_centers(ways)
    print(f"ways resolved={len(way_els)}", flush=True)
    elements = nodes + way_els
    per_city = defaultdict(list)
    for el in elements:
        if el["type"] == "node":
            lat, lng = el["lat"], el["lon"]
        else:
            lat, lng = el["center"]["lat"], el["center"]["lon"]
        for c in cities:
            if abs(lat - c["lat"]) > 0.09 or abs(lng - c["lng"]) > 0.11:
                continue
            if haversine(lat, lng, c["lat"], c["lng"]) <= RADIUS:
                per_city[c["id"]].append(el)
    os.makedirs(RAW_DIR, exist_ok=True)
    for c in cities:
        cid = c["id"]
        rec = {"city": cid, "lat": c["lat"], "lng": c["lng"],
               "elements": per_city.get(cid, []), "errors": [],
               "source": "geofabrik-pbf-2026-12-13"}
        with open(os.path.join(RAW_DIR, cid + ".json"), "w", encoding="utf-8") as f:
            json.dump(rec, f, ensure_ascii=False)
        print(f"{cid}: {len(rec['elements'])}", flush=True)
    print("DONE", flush=True)


if __name__ == "__main__":
    main()
