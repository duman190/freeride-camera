#!/usr/bin/env python3
"""Builds FreerideCamera/Resources/Terrain/*.terrain, the height maps behind the slope angle.

    python3 Tools/build_terrain.py                 # every resort in resorts.json
    python3 Tools/build_terrain.py Kirkwood Vail   # only these
    python3 Tools/build_terrain.py --cache DIR     # keep / reuse downloads

US heights come from the USGS 3D Elevation Program (public domain), mostly laser scans. Canada comes from the
Terrain Tiles on AWS, which are built from Natural Resources Canada's elevation model there.

File format, little endian: "TER1", float32 cell size, west edge x and south edge y in metres from the resort centre,
int32 base height in decimetres, uint32 columns and rows, then a raw deflate stream. It holds the heights of the cell
centres in decimetres above the base, row by row from the south, each as the difference from (left + below - below left), zigzag coded, all low bytes before all high bytes.
"""
import argparse, array, concurrent.futures, json, math, pathlib, struct, sys, tempfile, time, urllib.parse, urllib.request, zlib

RESOURCES = pathlib.Path(__file__).resolve().parent.parent / "FreerideCamera/Resources"
CANADA = {"Whistler Blackcomb", "Revelstoke", "Kicking Horse", "Fernie", "Lake Louise", "Sunshine Village", "Big White",
          "Sun Peaks", "RED Mountain", "Whitewater", "Tremblant"}
USGS = "https://elevation.nationalmap.gov/arcgis/rest/services/3DEPElevation/ImageServer/exportImage"
TILES = "https://s3.amazonaws.com/elevation-tiles-prod/terrarium"
CELL = 10  # metres; averaged from samples half as far apart
MARGIN = 100  # metres around the boundary
ZOOM = 14
M_PER_LAT = 111_320.0


def download(url, file):
    if not file.exists():
        for attempt in range(4):
            try:
                request = urllib.request.Request(url, headers={"User-Agent": "ski-map-builder/1.0"})
                with urllib.request.urlopen(request, timeout=120) as response:
                    data = response.read()
                if data[:4] not in (b"II*\0", b"\x89PNG"):
                    raise ValueError(data[:200])
                partial = file.with_suffix(".part")
                partial.write_bytes(data)
                partial.rename(file)
                break
            except (OSError, ValueError) as error:
                print(f"  retry {attempt + 1}: {error}", file=sys.stderr)
                time.sleep(5 * (attempt + 1))
        else:
            raise SystemExit(f"No answer from {urllib.parse.urlsplit(url).netloc}. Run again with the same --cache.")
    return file.read_bytes()


def tiff(data):
    """Rows of an uncompressed 32-bit float TIFF, north first."""
    start, = struct.unpack_from("<I", data, 4)
    tags = {}
    for i in range(struct.unpack_from("<H", data, start)[0]):
        tag, kind, count = struct.unpack_from("<HHI", data, start + 2 + 12 * i)
        if kind in (3, 4):
            code, size = ("H", 2) if kind == 3 else ("I", 4)
            place = start + 10 + 12 * i
            if count * size > 4:
                place, = struct.unpack_from("<I", data, place)
            tags[tag] = struct.unpack_from(f"<{count}{code}", data, place)
    width, height = tags[256][0], tags[257][0]
    assert tags[258][0] == 32 and tags.get(259, (1,))[0] == 1, "unexpected TIFF"
    if 322 not in tags:
        values = array.array("f", b"".join(data[o:o + n] for o, n in zip(tags[273], tags[279])))
        return [values[r * width:(r + 1) * width] for r in range(height)]
    rows = [array.array("f", bytes(4 * width)) for _ in range(height)]
    tile_w, tile_h = tags[322][0], tags[323][0]
    across = -(-width // tile_w)
    for i, offset in enumerate(tags[324]):
        values = array.array("f", data[offset:offset + tile_w * tile_h * 4])
        x, y = i % across * tile_w, i // across * tile_h
        n = min(tile_w, width - x)
        for r in range(min(tile_h, height - y)):
            rows[y + r][x:x + n] = values[r * tile_w:r * tile_w + n]
    return rows


def png(data):
    """Heights in a "terrarium" PNG tile."""
    place, packed = 8, b""
    while place < len(data):
        length, kind = struct.unpack_from(">I4s", data, place)
        if kind == b"IHDR":
            width, height, _, color = struct.unpack_from(">IIBB", data, place + 8)
        elif kind == b"IDAT":
            packed += data[place + 8:place + 8 + length]
        place += 12 + length
    n = {2: 3, 6: 4}[color]
    raw, stride = zlib.decompress(packed), width * n
    above, rows = bytearray(stride), []
    for r in range(height):
        kind = raw[r * (stride + 1)]
        line = bytearray(raw[r * (stride + 1) + 1:(r + 1) * (stride + 1)])
        for x in range(stride):
            a, b, c = (line[x - n], above[x], above[x - n]) if x >= n else (0, above[x], 0)
            if kind == 1: guess = a
            elif kind == 2: guess = b
            elif kind == 3: guess = (a + b) // 2
            elif kind == 4:
                da, db, dc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                guess = a if da <= db and da <= dc else b if db <= dc else c
            else: guess = 0
            line[x] = line[x] + guess & 255
        rows.append([line[x] * 256 + line[x + 1] + line[x + 2] / 256 - 32768 for x in range(0, stride, n)])
        above = line
    return rows


def from_usgs(key, south, west, north, east, columns, rows, cache):
    query = urllib.parse.urlencode({
        "bbox": f"{west},{south},{east},{north}", "bboxSR": 4326, "imageSR": 4326, "size": f"{columns},{rows}",
        "format": "tiff", "pixelType": "F32", "interpolation": "RSP_BilinearInterpolation",
        "adjustAspectRatio": "false",  # otherwise it answers with a larger area than asked for
        "f": "image"})
    grid = tiff(download(f"{USGS}?{query}", cache / f"{key}-{columns}x{rows}.tif"))
    assert (len(grid), len(grid[0])) == (rows, columns)
    return grid[::-1]


def from_tiles(key, south, west, north, east, columns, rows, cache):
    size = 256 * 2 ** ZOOM
    xs = [(west + (c + 0.5) * (east - west) / columns + 180) / 360 * size - 0.5 for c in range(columns)]
    ys = [(1 - math.asinh(math.tan(math.radians(south + (r + 0.5) * (north - south) / rows))) / math.pi) / 2 * size - 0.5
          for r in range(rows)]
    tiles = {(x, y): png(download(f"{TILES}/{ZOOM}/{x}/{y}.png", cache / f"{ZOOM}-{x}-{y}.png"))
             for x in range(int(xs[0]) // 256, int(xs[-1] + 1) // 256 + 1)
             for y in range(int(ys[-1]) // 256, int(ys[0] + 1) // 256 + 1)}

    def height(x, y):
        return tiles[x // 256, y // 256][y % 256][x % 256]

    grid = []
    for y in ys:
        j, v = int(y), y % 1
        grid.append([(height(int(x), j) * (1 - x % 1) + height(int(x) + 1, j) * (x % 1)) * (1 - v)
                     + (height(int(x), j + 1) * (1 - x % 1) + height(int(x) + 1, j + 1) * (x % 1)) * v for x in xs])
    return grid


def build(resort, cache):
    key = "".join(c for c in resort["name"].lower() if c.isalnum())
    xs, ys = resort["boundary"][::2], resort["boundary"][1::2]
    x0, y0 = min(xs) - MARGIN, min(ys) - MARGIN
    columns, rows = math.ceil((max(xs) + MARGIN - x0) / CELL), math.ceil((max(ys) + MARGIN - y0) / CELL)
    m_per_lon = M_PER_LAT * math.cos(math.radians(resort["lat"]))
    source = from_tiles if resort["name"] in CANADA else from_usgs
    fine = source(key, resort["lat"] + y0 / M_PER_LAT, resort["lon"] + x0 / m_per_lon,
                  resort["lat"] + (y0 + rows * CELL) / M_PER_LAT, resort["lon"] + (x0 + columns * CELL) / m_per_lon,
                  columns * 2, rows * 2, cache)
    low, high, below = bytearray(), bytearray(), [0] * (columns + 1)
    base = round(fine[0][0] * 10)
    least, most = math.inf, -math.inf
    for r in range(rows):
        a, b, line = fine[2 * r], fine[2 * r + 1], [0]
        for c in range(columns):
            height = (a[2 * c] + a[2 * c + 1] + b[2 * c] + b[2 * c + 1]) / 4
            least, most = min(least, height), max(most, height)
            line.append(round(height * 10) - base)
            difference = line[c + 1] - line[c] - below[c + 1] + below[c]
            code = difference * 2 if difference >= 0 else -difference * 2 - 1
            low.append(code & 255)
            high.append(code >> 8)
        below = line
    if not -50 < least < most < 4500:
        raise SystemExit(f"{resort['name']}: heights from {least} to {most} m can't be right")
    squeeze = zlib.compressobj(9, zlib.DEFLATED, -15)
    body = squeeze.compress(bytes(low + high)) + squeeze.flush()
    file = RESOURCES / "Terrain" / f"{key}.terrain"
    file.write_bytes(struct.pack("<4sfffiII", b"TER1", CELL, x0, y0, base, columns, rows) + body)
    return f"{resort['name']}: {columns} x {rows}, {least:.0f} to {most:.0f} m, {file.stat().st_size // 1024} KB"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("names", nargs="*")
    parser.add_argument("--cache", type=pathlib.Path, default=pathlib.Path(tempfile.gettempdir()) / "freeride-terrain")
    options = parser.parse_args()
    options.cache.mkdir(parents=True, exist_ok=True)
    (RESOURCES / "Terrain").mkdir(exist_ok=True)
    resorts = json.loads((RESOURCES / "resorts.json").read_text())["resorts"]
    chosen = [r for r in resorts if not options.names or r["name"] in options.names]
    with concurrent.futures.ProcessPoolExecutor(4) as pool:  # few at once, to go easy on free services
        for line in pool.map(build, chosen, [options.cache] * len(chosen)):
            print(line, flush=True)


if __name__ == "__main__":
    main()
