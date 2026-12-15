#!/usr/bin/env python3
"""Downloads the demo catalogue's artwork (artwork.json) from Wikimedia Commons, each public domain
or Creative Commons, crops it to its use and writes CREDITS.md with each one's author and licence.

    python3 tools/demo-server/fetch-artwork.py            # the pictures missing from artwork/, and CREDITS.md
    python3 tools/demo-server/fetch-artwork.py --credits  # CREDITS.md only

The Screenshots workflow runs it before taking the pictures; artwork/ isn't kept in the repository.
"""

import html
import io
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
API = "https://commons.wikimedia.org/w/api.php"
HEADERS = {"User-Agent": "DemoArtworkFetcher/1.0 (one-off download of free-licensed artwork)"}

# What each kind of picture is cropped to: posters 2:3, the rest 16:9.
SIZES = {"poster": (600, 900), "backdrop": (1920, 1080)}


def fetch(url):
    request = urllib.request.Request(url, headers=HEADERS)
    for attempt in range(8):
        try:
            return urllib.request.urlopen(request, timeout=60).read()
        except urllib.error.HTTPError as error:
            if error.code != 429:
                raise
            time.sleep(int(error.headers.get("Retry-After") or 30) + attempt * 30)
        except urllib.error.URLError:
            time.sleep(10 + attempt * 10)
    raise SystemExit(f"rate limited: {url}")


def info(titles):
    out = {}
    for i in range(0, len(titles), 20):
        query = urllib.parse.urlencode({
            "action": "query", "format": "json", "titles": "|".join(titles[i:i + 20]), "prop": "imageinfo",
            "iiprop": "url|extmetadata",
            "iiextmetadatafilter": "LicenseShortName|LicenseUrl|Artist|Credit",
        })
        result = json.loads(fetch(f"{API}?{query}"))
        names = {n["to"]: n["from"] for n in result["query"].get("normalized", [])}
        for page in result["query"]["pages"].values():
            if "missing" in page:
                raise SystemExit(f"missing on Commons: {page['title']}")
            out[names.get(page["title"], page["title"])] = page
    return out


def plain(value):
    return html.unescape(re.sub(r"<[^>]+>", "", value or "")).strip()


def author(value):
    """Commons' author field as one short line for the table."""
    text = re.sub(r"\s+", " ", plain(value)).replace("|", "·")
    # A template repeats its own name: "Unknown authorUnknown author".
    text = re.sub(r"^(.+?)\1$", r"\1", text)
    # Its first sentence; an initial ("F. W. Murnau", "N. Y.") doesn't end one.
    first = re.split(r"(?<=[a-z]{3}[.;])\s", text)[0].rstrip(".;")
    return (first[:117] + "…" if len(first) > 120 else first) or "Unknown"


def cover(image, size):
    """Fills `size`, cropping the overflow evenly."""
    w, h = size
    scale = max(w / image.width, h / image.height)
    image = image.resize((round(image.width * scale), round(image.height * scale)), Image.LANCZOS)
    left, top = (image.width - w) // 2, (image.height - h) // 2
    return image.crop((left, top, left + w, top + h))


def main():
    files = json.loads((HERE / "artwork.json").read_text())["files"]
    pages = info(list(files.values()))
    out = HERE / "artwork"
    out.mkdir(exist_ok=True)
    credits = []
    for key, title in files.items():
        page = pages[title]
        image_info = page["imageinfo"][0]
        meta = image_info["extmetadata"]
        target = out / f"{key}.jpg"
        # Kept from an earlier run: only what's missing is downloaded.
        if "--credits" not in sys.argv and not target.exists():
            image = Image.open(io.BytesIO(fetch(image_info["url"]))).convert("RGB")
            kind = "poster" if key.endswith("poster") else "backdrop"
            cover(image, SIZES[kind]).save(target, "JPEG", quality=84, optimize=True)
            time.sleep(10)
        licence = plain(meta.get("LicenseShortName", {}).get("value"))
        by = author(meta.get("Artist", {}).get("value"))
        credits.append(f"| `{key}.jpg` | [{title[5:]}]({image_info['descriptionurl']}) | {by} | {licence} |")
        print(f"{key}: {licence}")
    (HERE / "CREDITS.md").write_text(
        "# Demo artwork\n\n"
        "The demo server's pictures, from Wikimedia Commons. Each is in the public domain or under the "
        "Creative Commons licence named, and was cropped to fit. Made by `fetch-artwork.py`.\n\n"
        "| File | Source | Author | Licence |\n|---|---|---|---|\n" + "\n".join(credits) + "\n"
    )


if __name__ == "__main__":
    main()
