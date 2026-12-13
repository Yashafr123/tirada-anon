#!/usr/bin/env python3
"""Fetch OSM POIs around TiradA cities via Overpass API (free).
Saves one raw JSON per city into osm-raw/ so restarts lose nothing.
Queries are split into 5 light groups per city (the Overpass server is
loaded; big combined queries return 502). Repair passes refetch only the
groups recorded in a saved file's "errors".
Polite: serial requests, sleeps, proper UA, one retry after 30s on failure.
"""
import json, os, sys, time, urllib.request, urllib.error, urllib.parse

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(BASE)
RAW_DIR = os.path.join(BASE, "osm-raw")
os.makedirs(RAW_DIR, exist_ok=True)

CITIES = json.load(open(os.path.join(ROOT, "app-flutter/assets/cities.json")))
OVERPASS_ENDPOINTS = [
    "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.private.coffee/api/interpreter",
]
UA = "TiradA-anon research (places database expansion)"
RADIUS = 6000
NF = '[~"^name(:he|:ru|:en)?$"~"."]'  # has name / name:he / name:ru / name:en

def build_groups(lat, lng):
    a = f"(around:{RADIUS},{lat},{lng})"
    def q(body):
        return f"[out:json][timeout:120];\n(\n{body}\n);\nout center 4000;"
    return [
        ("restaurant", q(f'  nwr["amenity"="restaurant"]{NF}{a};')),
        ("fastfood", q(f'  nwr["amenity"="fast_food"]{NF}{a};')),
        ("cafe", q(f'  nwr["amenity"~"^(cafe|ice_cream)$"]{NF}{a};')),
        ("drink", q(f'  nwr["amenity"~"^(bar|pub|nightclub|biergarten)$"]{NF}{a};')),
        ("leisure", q(f'  nwr["leisure"~"^(park|beach_resort)$"]{NF}{a};\n'
                      f'  nwr["natural"="beach"]{NF}{a};\n'
                      f'  nwr["shop"="marketplace"]{NF}{a};')),
        ("culture", q(f'  nwr["leisure"~"^(sports_centre|fitness_centre)$"]{NF}{a};\n'
                        f'  nwr["tourism"~"^(viewpoint|attraction|museum|gallery)$"]{NF}{a};')),
    ]

# group labels used by earlier script versions -> their successor groups
LEGACY_MAP = {
    "food": ["restaurant", "fastfood"],
    "amenity": ["restaurant", "fastfood", "cafe", "drink"],
    "other": ["leisure", "culture"],
}

def post(query, endpoint):
    data = ("data=" + urllib.parse.quote(query)).encode("utf-8")
    req = urllib.request.Request(endpoint, data=data, headers={
        "User-Agent": UA, "Content-Type": "application/x-www-form-urlencoded"})
    with urllib.request.urlopen(req, timeout=150) as resp:
        return json.loads(resp.read().decode("utf-8"))

def fetch_with_retry(query):
    last = None
    for round_ in range(2):
        for ep in OVERPASS_ENDPOINTS:
            try:
                return post(query, ep), None
            except Exception as e:
                last = e
                code = getattr(e, "code", None)
                print(f"    {ep.split('/')[2]} failed ({type(e).__name__} {code or e})", flush=True)
                time.sleep(3)
        if round_ == 0:
            print("    all endpoints failed; pause 30s and retry round 2", flush=True)
            time.sleep(30)
    return None, f"{type(last).__name__}: {getattr(last, 'code', '') or last}"

def main():
    only = sys.argv[1:] or None
    for city in CITIES:
        cid = city["id"]
        if only and cid not in only:
            continue
        out_path = os.path.join(RAW_DIR, cid + ".json")
        groups = build_groups(city["lat"], city["lng"])
        group_map = dict(groups)
        elements, todo = [], [label for label, _ in groups]
        if os.path.exists(out_path):
            prev = json.load(open(out_path, encoding="utf-8"))
            if not prev.get("errors"):
                print(f"[{cid}] skip (already saved)", flush=True)
                continue
            elements = prev.get("elements", [])
            todo = []
            for e in prev["errors"]:
                label = e.split(":")[0].strip()
                for t in LEGACY_MAP.get(label, [label]):
                    if t in group_map and t not in todo:
                        todo.append(t)
            print(f"[{cid}] repair pass for groups: {todo}", flush=True)
        else:
            print(f"[{cid}] fetching...", flush=True)
        errors = []
        for label in todo:
            res, err = fetch_with_retry(group_map[label])
            if res is not None:
                elements.extend(res.get("elements", []))
                print(f"    {label}: {len(res.get('elements', []))} elements", flush=True)
            else:
                errors.append(f"{label}: {err}")
                print(f"    {label}: FAILED {err}", flush=True)
            time.sleep(2)
        rec = {"city": cid, "lat": city["lat"], "lng": city["lng"],
               "elements": elements, "errors": errors}
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump(rec, f, ensure_ascii=False)
        print(f"[{cid}] saved {len(elements)} elements, errors={errors}", flush=True)
        time.sleep(3)
    print("DONE", flush=True)

if __name__ == "__main__":
    main()
