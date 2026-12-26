#!/usr/bin/env python3
"""Builds FreerideCamera/Resources/resorts.json from OpenStreetMap.

    python3 Tools/build_resorts.py                 # rebuild everything
    python3 Tools/build_resorts.py --cache DIR     # keep / reuse raw Overpass answers

To add a resort, append (short name, OSM element) to RESORTS. The element is the
`landuse=winter_sports` way ("w…") or relation ("r…") that outlines the resort.
Data © OpenStreetMap contributors, ODbL 1.0.
"""
import argparse, json, math, pathlib, sys, tempfile, time, urllib.parse, urllib.request

RESORTS = [
    # Tahoe and California
    ("Kirkwood", "w319472357"), ("Heavenly", "r12152028"), ("Northstar", "r7095958"),
    ("Palisades Tahoe", "r13336421"), ("Alpine Meadows", "r6704136"),
    ("Sierra-at-Tahoe", "r9963336"), ("Sugar Bowl", "r10326057"), ("Bear Valley", "r16792393"),
    ("Dodge Ridge", "w242382005"), ("Mammoth", "w682231907"), ("June Mountain", "r14100275"),
    ("Mt. Rose", "w534160668"), ("Homewood", "r8391726"), ("Diamond Peak", "w467831000"),
    # Colorado and New Mexico
    ("Vail", "w531009607"), ("Beaver Creek", "w531009608"), ("Breckenridge", "w531005985"),
    ("Keystone", "w531000583"), ("Copper Mountain", "w531005986"), ("Arapahoe Basin", "w461239598"),
    ("Loveland", "w184326673"), ("Winter Park", "w460246666"), ("Steamboat", "w530998526"),
    ("Snowmass", "w1144096092"), ("Aspen Mountain", "w530531925"), ("Aspen Highlands", "w530531926"),
    ("Buttermilk", "w530538581"), ("Crested Butte", "w530521512"), ("Telluride", "w528965906"),
    ("Wolf Creek", "w530503256"), ("Purgatory", "w529997955"), ("Monarch", "w308152532"),
    ("Taos", "r13573224"),
    # Utah
    ("Park City", "w918681867"), ("Deer Valley", "w682241434"), ("Snowbird", "w1023308078"),
    ("Alta", "w1023308077"), ("Solitude", "w682230006"), ("Brighton", "w682230007"),
    ("Snowbasin", "w1201185853"), ("Powder Mountain", "w1124250244"),
    # Wyoming, Montana, Idaho
    ("Jackson Hole", "w1074335726"), ("Grand Targhee", "w952802401"), ("Big Sky", "w1254863688"),
    ("Bridger Bowl", "w1228627171"), ("Whitefish", "w1388573249"), ("Sun Valley", "w1244099443"),
    ("Schweitzer", "w1388583977"), ("Brundage", "w1472725361"),
    # Pacific Northwest and Alaska
    ("Crystal Mountain", "r11518092"), ("Stevens Pass", "w1564558952"), ("Mt. Baker", "r19108017"),
    ("White Pass", "w1254864194"), ("Mission Ridge", "r15657511"), ("Mt. Bachelor", "w1306486693"),
    ("Mt. Hood Meadows", "w866496711"), ("Timberline", "w679189584"), ("Alyeska", "w934351306"),
    # Canada
    ("Whistler Blackcomb", "w474288286"), ("Revelstoke", "w475720359"), ("Kicking Horse", "w476843455"),
    ("Fernie", "w1388612283"), ("Lake Louise", "w1388611703"), ("Sunshine Village", "w739168515"),
    ("Big White", "w476836855"), ("Sun Peaks", "w1138470815"), ("RED Mountain", "w397735832"),
    ("Whitewater", "w475723205"), ("Tremblant", "w671144531"),
    # East
    ("Killington", "w1228774360"), ("Stowe", "w620836496"), ("Sugarbush", "w1094579154"),
    ("Jay Peak", "w1094522661"), ("Stratton", "w682228180"), ("Mount Snow", "w860260235"),
    ("Okemo", "w1236284348"), ("Smugglers' Notch", "w1228354294"), ("Sunday River", "r14637842"),
    ("Sugarloaf", "r18484946"), ("Loon", "w334246239"), ("Whiteface", "w428125408"),
]

# Any public Overpass instance works; see wiki.openstreetmap.org/wiki/Overpass_API#Public_Overpass_API_instances
ENDPOINTS = ["https://overpass.kumi.systems/api/interpreter", "https://overpass.private.coffee/api/interpreter"]
PAUSE = 5  # seconds between requests, to go easy on a free service
LIFTS = "chair_lift|gondola|cable_car|mixed_lift|t-bar|j-bar|platter|drag_lift|rope_tow|magic_carpet"
OUT = pathlib.Path(__file__).resolve().parent.parent / "FreerideCamera/Resources/resorts.json"
M_PER_LAT = 111_320.0


def overpass(query, cache):
    if cache.exists():
        return json.loads(cache.read_text())["elements"]
    body = urllib.parse.urlencode({"data": query}).encode()
    for attempt in range(4 if ENDPOINTS else 0):
        try:
            request = urllib.request.Request(ENDPOINTS[attempt % len(ENDPOINTS)], body, {"User-Agent": "ski-map-builder/1.0"})
            with urllib.request.urlopen(request, timeout=180) as response:
                text = response.read().decode()
            answer = json.loads(text)
            if "remark" in answer:  # Overpass reports timeouts with HTTP 200
                raise ValueError(answer["remark"])
            cache.write_text(text)
            time.sleep(PAUSE)
            return answer["elements"]
        except (OSError, ValueError) as error:
            print(f"  retry {attempt + 1}: {error}", file=sys.stderr)
            time.sleep(10 * (attempt + 1))
    return None


def points(geometry):
    return [(p["lat"], p["lon"]) for p in geometry or [] if p]


def outer_ring(element):
    """The longest closed outline of a way or multipolygon relation."""
    if element["type"] == "way":
        return points(element["geometry"])
    parts = [points(m.get("geometry")) for m in element["members"]
             if m["type"] == "way" and m.get("role") != "inner"]
    parts = [p for p in parts if len(p) > 1]
    rings = []
    while parts:
        ring = parts.pop()
        while ring[0] != ring[-1]:
            for i, part in enumerate(parts):
                if part[0] == ring[-1]:
                    ring = ring + parts.pop(i)[1:]
                    break
                if part[-1] == ring[-1]:
                    ring = ring + parts.pop(i)[::-1][1:]
                    break
            else:
                break
        rings.append(ring)
    return max(rings, key=len)


def simplify(line, tolerance):
    """Douglas-Peucker on points in metres."""
    if len(line) < 3:
        return line
    (ax, ay), (bx, by) = line[0], line[-1]
    dx, dy = bx - ax, by - ay
    length2 = dx * dx + dy * dy
    worst, index = -1.0, 0
    for i in range(1, len(line) - 1):
        px, py = line[i]
        t = max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / length2)) if length2 else 0
        distance = math.hypot(px - ax - t * dx, py - ay - t * dy)
        if distance > worst:
            worst, index = distance, i
    if worst <= tolerance:
        return [line[0], line[-1]]
    return simplify(line[:index + 1], tolerance)[:-1] + simplify(line[index:], tolerance)


def inside(point, ring):
    x, y = point
    hit = False
    for (x1, y1), (x2, y2) in zip(ring, ring[1:] + ring[:1]):
        if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            hit = not hit
    return hit


def build(name, area, features):
    ring = outer_ring(area)
    lats, lons = [p[0] for p in ring], [p[1] for p in ring]
    lat0, lon0 = (min(lats) + max(lats)) / 2, (min(lons) + max(lons)) / 2
    m_per_lon = M_PER_LAT * math.cos(math.radians(lat0))

    def metres(line):  # east, north of the resort centre
        return [((lon - lon0) * m_per_lon, (lat - lat0) * M_PER_LAT) for lat, lon in line]

    def flat(line):
        return [round(v) for p in line for v in p]

    boundary = metres(ring)
    lifts, runs, up_x, up_y = [], [], 0.0, 0.0
    for way in features:
        line, tags = metres(points(way.get("geometry"))), way.get("tags", {})
        if len(line) < 2 or not (inside(line[len(line) // 2], boundary) or inside(line[0], boundary)):
            continue
        if tags.get("abandoned") == "yes" or tags.get("disused") == "yes":
            continue
        dx, dy = line[-1][0] - line[0][0], line[-1][1] - line[0][1]
        title = tags.get("name") or tags.get("piste:name") or ""
        if "aerialway" in tags:
            up_x, up_y = up_x + dx, up_y + dy  # lifts are mapped bottom to top
            lifts.append({"n": title, "p": flat(simplify(line, 8))})
        else:
            up_x, up_y = up_x - dx, up_y - dy  # runs are mapped top to bottom
            closed = line[0] == line[-1]
            half = len(line) // 2
            shape = simplify(line[:half + 1], 8)[:-1] + simplify(line[half:], 8) if closed else simplify(line, 8)
            runs.append({"n": title, "d": tags.get("piste:difficulty", ""), "p": flat(shape)})
    half = len(boundary) // 2
    outline = simplify(boundary[:half + 1], 25)[:-1] + simplify(boundary[half:], 25)
    return {
        "name": name, "lat": round(lat0, 6), "lon": round(lon0, 6),
        "uphill": round(math.degrees(math.atan2(up_x, up_y)) % 360),
        "boundary": flat(outline), "lifts": lifts, "runs": runs,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--offline", action="store_true", help="use only what is already in the cache")
    parser.add_argument("--cache", type=pathlib.Path, default=pathlib.Path(tempfile.gettempdir()) / "freeride-osm")
    options = parser.parse_args()
    cache = options.cache
    if options.offline:
        ENDPOINTS.clear()
    cache.mkdir(parents=True, exist_ok=True)

    def ids(kind):
        return ",".join(ref[1:] for _, ref in RESORTS if ref[0] == kind)

    outlines = overpass(f'[out:json][timeout:120];(way(id:{ids("w")});rel(id:{ids("r")}););out geom;',
                        cache / "outlines.json")
    if outlines is None:
        raise SystemExit("Overpass is not answering; try again later")
    areas = {element["type"][0] + str(element["id"]): element for element in outlines}

    resorts, missing = [], []
    for name, ref in RESORTS:
        area = areas.get(ref)
        if not area:
            print(f"{name}: {ref} is gone from OpenStreetMap, skipped", file=sys.stderr)
            continue
        key = "".join(c for c in name.lower() if c.isalnum())
        b = area["bounds"]
        box = f'{b["minlat"]},{b["minlon"]},{b["maxlat"]},{b["maxlon"]}'
        features = overpass(
            f'[out:json][timeout:120];(way["piste:type"="downhill"]({box});'
            f'way["aerialway"~"^({LIFTS})$"]({box}););out tags geom;', cache / f"{key}-ways.json")
        if features is None:
            missing.append(name)
            continue
        resort = build(name, area, features)
        print(f'{name}: {area["tags"].get("name")} | {len(resort["lifts"])} lifts, '
              f'{len(resort["runs"])} runs, uphill {resort["uphill"]}°', flush=True)
        if resort["lifts"] or resort["runs"]:
            resorts.append(resort)
    OUT.write_text(json.dumps({"attribution": "© OpenStreetMap contributors, ODbL 1.0", "resorts": resorts},
                              ensure_ascii=False, separators=(",", ":")))
    print(f"{len(resorts)} resorts, {OUT.stat().st_size // 1024} KB")
    if missing:
        raise SystemExit(f"No answer for {', '.join(missing)}. Run again with the same --cache to fetch just those.")


if __name__ == "__main__":
    main()
