#!/usr/bin/env python3
"""Process osm-raw/*.json -> osm-places.json + osm-report.md.
- maps OSM tags to TiradA types
- name preference: name:ru else name (original script) else name:he/name:en
- dedupe vs existing Google places (60 m + similar name) and OSM vs OSM (40 m, same name)
"""
import json, os, math
from collections import Counter, defaultdict

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(BASE)
RAW_DIR = os.path.join(BASE, "osm-raw")

PLACES = json.load(open(os.path.join(BASE, "places-backup-pre-osm.json")))  # Google-only base for dedupe

def haversine(lat1, lng1, lat2, lng2):
    R = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * R * math.asin(math.sqrt(a))

def map_type(tags):
    a = tags.get("amenity")
    if a in ("restaurant", "fast_food"):
        return "restaurant"
    if a in ("cafe", "ice_cream"):
        return "cafe"
    if a in ("bar", "pub", "biergarten"):
        return "bar"
    if a == "nightclub":
        return "club"
    l = tags.get("leisure")
    if l == "park":
        return "park"
    if l == "beach_resort":
        return "beach"
    if l in ("sports_centre", "fitness_centre"):
        return "sport"
    if tags.get("natural") == "beach":
        return "beach"
    if tags.get("shop") == "marketplace":
        return "market"
    t = tags.get("tourism")
    if t == "viewpoint":
        return "view"
    if t in ("museum", "gallery", "attraction"):
        return "culture"
    return "other"

def pick_name(tags):
    for k in ("name:ru", "name", "name:he", "name:en"):
        v = (tags.get(k) or "").strip()
        if v:
            return v
    return None

def name_similar(a, b):
    a, b = a.lower().strip(), b.lower().strip()
    if not a or not b:
        return False
    if a in b or b in a:
        return True
    wa, wb = a.split(), b.split()
    if wa and wb and wa[0] == wb[0] and len(wa[0]) >= 3:
        return True
    return False

# index existing google places per city
google_by_city = defaultdict(list)
for p in PLACES:
    google_by_city[p["city"]].append(p)

def main():
    out = []
    report_rows = []
    totals = Counter()
    failures = []
    kept_by_city = {}
    for fn in sorted(os.listdir(RAW_DIR)):
        if not fn.endswith(".json"):
            continue
        cid = fn[:-5]
        rec = json.load(open(os.path.join(RAW_DIR, fn), encoding="utf-8"))
        elements = rec.get("elements", [])
        if rec.get("errors"):
            failures.append((cid, rec["errors"]))
        seen_osm_ids = set()
        candidates = []
        for el in elements:
            key = (el.get("type"), el.get("id"))
            if key in seen_osm_ids:
                continue
            seen_osm_ids.add(key)
            tags = el.get("tags") or {}
            name = pick_name(tags)
            if not name:
                continue
            if el.get("type") == "node":
                lat, lng = el.get("lat"), el.get("lon")
            else:
                c = el.get("center") or {}
                lat, lng = c.get("lat"), c.get("lon")
            if lat is None or lng is None:
                continue
            street = (tags.get("addr:street") or "").strip()
            house = (tags.get("addr:housenumber") or "").strip()
            address = (street + " " + house).strip()
            candidates.append({
                "city": cid, "name": name, "type": map_type(tags),
                "lat": round(float(lat), 6), "lng": round(float(lng), 6),
                "rating": None, "reviews": None, "priceLevel": None,
                "address": address,
            })
        fetched = len(candidates)
        # dedupe vs google (60 m + similar name)
        kept = []
        dropped_google = 0
        for c in candidates:
            dup = False
            for g in google_by_city.get(cid, []):
                if haversine(c["lat"], c["lng"], g["lat"], g["lng"]) <= 60 and name_similar(c["name"], g["name"]):
                    dup = True
                    break
            if dup:
                dropped_google += 1
            else:
                kept.append(c)
        # dedupe OSM vs OSM (40 m, same/similar name)
        final = []
        dropped_osm = 0
        for c in kept:
            dup = False
            for k in final:
                if c["name"].lower() == k["name"].lower() and haversine(c["lat"], c["lng"], k["lat"], k["lng"]) <= 40:
                    dup = True
                    break
            if dup:
                dropped_osm += 1
            else:
                final.append(c)
        for i, c in enumerate(final):
            c2 = {"id": f"osm-{cid}-{i}"}
            c2.update(c)
            out.append(c2)
            totals[c["type"]] += 1
        kept_by_city[cid] = len(final)
        report_rows.append((cid, fetched, dropped_google, dropped_osm, len(final)))
        print(f"{cid}: fetched={fetched} dup_google={dropped_google} dup_osm={dropped_osm} kept={len(final)}", flush=True)

    out_path = os.path.join(BASE, "osm-places.json")
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(out, f, ensure_ascii=False, indent=1)
    print(f"WROTE {out_path}: {len(out)} places")

    lines = []
    lines.append("# OSM places expansion — report")
    lines.append("")
    lines.append(f"Source: OpenStreetMap via Overpass API (free), radius 6000 m around each of the 87 city centres, named POIs only.")
    lines.append(f"Existing Google places: {len(PLACES)}. New OSM places kept after dedupe: **{len(out)}**.")
    lines.append("")
    lines.append("## Type breakdown (new OSM places)")
    lines.append("")
    lines.append("| type | count |")
    lines.append("|---|---|")
    for t, n in totals.most_common():
        lines.append(f"| {t} | {n} |")
    lines.append("")
    lines.append("## Per-city")
    lines.append("")
    lines.append("| city | fetched (named) | dropped: dup of Google | dropped: dup OSM | kept |")
    lines.append("|---|---|---|---|---|")
    for cid, f_, dg, do, k in sorted(report_rows, key=lambda r: -r[4]):
        lines.append(f"| {cid} | {f_} | {dg} | {do} | {k} |")
    lines.append("")
    lines.append("## Failures / partial errors")
    lines.append("")
    if failures:
        for cid, errs in failures:
            lines.append(f"- {cid}: {'; '.join(errs)}")
    else:
        lines.append("- none")
    lines.append("")
    lines.append("## Notes")
    lines.append("")
    lines.append("- rating/reviews/priceLevel are null for all OSM places (OSM has no ratings/prices).")
    lines.append("- Name preference: name:ru, else name (original script), else name:he/name:en.")
    lines.append("- Dedupe vs Google: within 60 m AND similar name (case-insensitive containment or shared first word ≥3 chars). Dedupe OSM vs OSM: within 40 m AND identical name (case-insensitive).")
    lines.append("- Raw per-city responses are preserved in osm-raw/ for audit/re-runs.")
    with open(os.path.join(BASE, "osm-report.md"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print("WROTE osm-report.md")
    top = sorted(kept_by_city.items(), key=lambda kv: -kv[1])[:10]
    print("TOP CITIES:", top)

if __name__ == "__main__":
    main()
