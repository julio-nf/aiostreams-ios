#!/usr/bin/env python3
"""A stand-in for an AIOStreams server, for screenshots: the Jellyfin API calls the apps make,
answered from a catalogue of real films and shows that anyone may show (public domain, or the
Blender Foundation's Creative Commons open movies), so the pictures show no one's servers or
accounts. Their artwork is in artwork/ (fetch-artwork.py), credited in CREDITS.md.

    python3 tools/demo-server/server.py [--port 8096] [--video demo.mp4]

The API sits at http://127.0.0.1:8096/jellyfin, as an AIOStreams server's does.
"""

import argparse
import json
import re
import sys
import time
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

sys.path.insert(0, str(Path(__file__).parent))
import art  # noqa: E402

SERVER_ID = "d3m0d3m0d3m0d3m0d3m0d3m0d3m0d3m0"
TOKEN = "demo-token"
TICKS = 10_000_000

# name, colour of their initial's circle
USERS = [("Alex", (194, 181, 228)), ("Jordan", (184, 222, 242)), ("Sam", (255, 216, 224)), ("Kids", (210, 242, 214))]

# Real titles that anyone may show: films in the public domain and the Blender Foundation's open
# movies (Creative Commons). Their pictures are in artwork/, credited in CREDITS.md; the summaries
# are written here.
# name, year, artwork, genres, rating, official rating, minutes, cast, overview
MOVIES = [
    ("Sintel", 2010, "sintel", ["Animation", "Fantasy", "Adventure"], 7.4, "PG", 15,
     ["Halina Reijn", "Thom Hoffman"],
     "A young woman searches a frozen, hostile world for the baby dragon she once nursed back to health, "
     "and learns too late what the years have made of him."),
    ("Big Buck Bunny", 2008, "bbb", ["Animation", "Comedy", "Family"], 6.4, "G", 10, [],
     "A gentle giant of a rabbit has his perfect spring morning spoiled by three bullying rodents, "
     "and decides to teach them a lesson."),
    ("Tears of Steel", 2012, "tos", ["Science Fiction", "Action"], 6.0, "PG-13", 12,
     ["Derek de Lint", "Sergio Hasselbaink", "Rogier Schippers", "Vanja Rukavina", "Denise Rebergen"],
     "In a future Amsterdam overrun by machines, a band of scientists stages one moment from the past "
     "again, hoping to undo the breakup that started it all."),
    ("Cosmos Laundromat", 2015, "cosmos", ["Animation", "Fantasy", "Comedy"], 7.0, "PG", 12,
     ["Pierre Bokma", "Reinout Scholten van Aschat"],
     "On a bleak island, a despairing sheep named Franck is offered a way out by a fast-talking "
     "salesman: any life he likes, one after another."),
    ("Night of the Living Dead", 1968, "notld", ["Horror", "Thriller"], 7.8, "NR", 96,
     ["Duane Jones", "Judith O'Dea", "Karl Hardman", "Marilyn Eastman", "Keith Wayne"],
     "Strangers board themselves up in a Pennsylvania farmhouse as the recently dead rise and close in, "
     "and the night turns them against each other."),
    ("Charade", 1963, "charade", ["Comedy", "Mystery", "Romance"], 7.8, "NR", 113,
     ["Cary Grant", "Audrey Hepburn", "Walter Matthau", "James Coburn", "George Kennedy"],
     "Back in Paris to find her husband murdered and his fortune missing, a widow is shadowed by three "
     "of his old comrades, and by a charming stranger she can't quite trust."),
    ("His Girl Friday", 1940, "friday", ["Comedy", "Romance"], 7.8, "NR", 92,
     ["Cary Grant", "Rosalind Russell", "Ralph Bellamy"],
     "A hard-charging editor has one day to win back his star reporter, who happens to be his ex-wife "
     "and is about to remarry, with one last front-page story."),
    ("The General", 1926, "general", ["Comedy", "Action", "Adventure"], 8.1, "NR", 78,
     ["Buster Keaton", "Marion Mack"],
     "A railroad engineer chases his stolen locomotive, and the woman he loves, deep behind enemy lines."),
    ("Sherlock Jr.", 1924, "sherlock", ["Comedy", "Action"], 8.2, "NR", 45,
     ["Buster Keaton", "Kathryn McGuire", "Joe Keaton"],
     "A projectionist who dreams of being a detective is framed for a theft, then falls asleep and "
     "walks straight into the film he's showing."),
    ("Nosferatu", 1922, "nosferatu", ["Horror", "Fantasy"], 7.8, "NR", 94,
     ["Max Schreck", "Gustav von Wangenheim", "Greta Schröder"],
     "An estate agent travels to the Carpathians to sell a house to the reclusive Count Orlok, who has "
     "his eye on more than the property."),
]

# name, year, artwork, genres, rating, official rating, minutes an episode, cast,
# episodes (name, artwork), overview
SHOWS = [
    ("Caminandes", 2013, "caminandes", ["Animation", "Comedy", "Family"], 7.3, "TV-Y", 3, [],
     [("Llama Drama", "caminandes-1"), ("Gran Dillama", "caminandes-2"), ("Llamigos", "caminandes-3")],
     "Koro the llama is always trying to get to the other side of something in Patagonia: a road, "
     "a fence, a penguin with the last berry."),
    ("Bonanza", 1959, "bonanza", ["Western", "Drama"], 7.4, "TV-PG", 49,
     ["Lorne Greene", "Pernell Roberts", "Dan Blocker", "Michael Landon"],
     [("A Rose for Lotta", None), ("Death on Sun Mountain", None), ("The Newcomers", None),
      ("The Paiute War", None), ("Enter Mark Twain", None), ("The Julia Bulette Story", None)],
     "Ben Cartwright and his three very different sons run the Ponderosa, a thousand-square-mile ranch "
     "by Lake Tahoe, and keep the peace in Virginia City."),
]

# Collections, as AIOStreams makes them, with landscape art: name, artwork, members.
COLLECTIONS = [
    ("Blender Open Movies", "sintel", ["Sintel", "Big Buck Bunny", "Tears of Steel", "Cosmos Laundromat"]),
    ("Buster Keaton", "general", ["The General", "Sherlock Jr."]),
    ("Cary Grant", "charade", ["Charade", "His Girl Friday"]),
    ("Silent Horror", "nosferatu", ["Nosferatu"]),
]


def make_id(*parts):
    return re.sub(r"[^a-z0-9]", "", "".join(parts).lower())[:32].ljust(32, "0")


ITEMS = {}
# id -> (primary picture, backdrop picture), by their names in artwork/
ART = {}
# A collection's id -> its titles' ids
MEMBERS = {}
LIBRARY = {"Movie": make_id("view", "movies"), "Series": make_id("view", "shows"), "BoxSet": make_id("view", "collections")}


def _base(item_id, name, kind, year, genres, rating, official, minutes, overview, cast):
    return {
        "Id": item_id,
        "Name": name,
        "ServerId": SERVER_ID,
        "Type": kind,
        "ProductionYear": year,
        "PremiereDate": f"{year}-03-14T00:00:00.0000000Z",
        "Overview": overview,
        "Genres": genres,
        "CommunityRating": rating,
        "OfficialRating": official,
        "RunTimeTicks": minutes * 60 * TICKS,
        "ImageTags": {"Primary": "p1", "Logo": "l1", "Thumb": "t1"},
        "BackdropImageTags": ["b1"],
        "PrimaryImageAspectRatio": 2 / 3,
        "Taglines": [],
        "People": [{"Id": make_id("person", n), "Name": n, "Role": "", "Type": "Actor"} for n in cast],
        "IsFolder": kind in ("Series", "Season", "BoxSet"),
        "MediaType": "Video" if kind in ("Movie", "Episode") else None,
        "LocationType": "FileSystem",
        "UserData": {"PlaybackPositionTicks": 0, "PlayedPercentage": 0, "Played": False, "IsFavorite": False},
    }


for name, year, key, genres, rating, official, minutes, cast, overview in MOVIES:
    item = _base(make_id("movie", name), name, "Movie", year, genres, rating, official, minutes, overview, cast)
    item["ParentId"] = LIBRARY["Movie"]
    ART[item["Id"]] = (f"{key}-poster", f"{key}-backdrop")
    ITEMS[item["Id"]] = item

for i, (name, year, key, genres, rating, official, minutes, cast, episodes, overview) in enumerate(SHOWS):
    show = _base(make_id("show", name), name, "Series", year, genres, rating, official, minutes, overview, cast)
    show["ParentId"] = LIBRARY["Series"]
    show["Status"] = "Ended"
    show["UserData"]["UnplayedItemCount"] = len(episodes)
    ART[show["Id"]] = (f"{key}-poster", f"{key}-backdrop")
    ITEMS[show["Id"]] = show
    season = _base(make_id("season", name, "1"), "Season 1", "Season", year, genres, rating, official, 0, "", [])
    season.update({"SeriesId": show["Id"], "SeriesName": name, "IndexNumber": 1, "ParentId": show["Id"]})
    ART[season["Id"]] = ART[show["Id"]]
    ITEMS[season["Id"]] = season
    for e, (title, still) in enumerate(episodes, start=1):
        episode = _base(make_id("ep", name, "1", str(e)), title, "Episode", year, genres,
                        round(rating - 0.3 + (e % 3) * 0.2, 1), official, minutes,
                        f"Episode {e} of {name}. {overview}", [])
        episode.update({
            "SeriesId": show["Id"], "SeriesName": name, "SeasonId": season["Id"], "SeasonName": season["Name"],
            "IndexNumber": e, "ParentIndexNumber": 1, "ParentId": season["Id"],
            "ParentBackdropItemId": show["Id"], "ParentBackdropImageTags": ["b1"],
            "ParentLogoItemId": show["Id"], "ParentLogoImageTag": "l1",
            "SeriesPrimaryImageTag": "p1", "PrimaryImageAspectRatio": 16 / 9,
            "ImageTags": {"Primary": "p1"}, "BackdropImageTags": [],
        })
        ART[episode["Id"]] = (still or f"{key}-backdrop", f"{key}-backdrop")
        ITEMS[episode["Id"]] = episode

for name, key, members in COLLECTIONS:
    box = _base(make_id("collection", name), name, "BoxSet", None, [], None, None, 0, "", [])
    box.update({"ParentId": LIBRARY["BoxSet"], "PrimaryImageAspectRatio": 16 / 9, "ChildCount": len(members)})
    del box["ProductionYear"], box["PremiereDate"], box["CommunityRating"], box["OfficialRating"]
    box["ImageTags"] = {"Primary": "p1", "Thumb": "t1"}
    ART[box["Id"]] = (f"{key}-backdrop", f"{key}-backdrop")
    ITEMS[box["Id"]] = box
    MEMBERS[box["Id"]] = [make_id("movie", m) for m in members]

# Some of the catalogue is under way, watched or a favourite. Caminandes is watched up to the
# middle of its second episode.
_movie = lambda n: ITEMS[make_id("movie", n)]
_episode = lambda show, e: ITEMS[make_id("ep", show, "1", str(e))]
_movie("Sintel")["UserData"].update({"PlaybackPositionTicks": 8 * 60 * TICKS, "PlayedPercentage": 56})
_movie("Charade")["UserData"].update({"PlaybackPositionTicks": 35 * 60 * TICKS, "PlayedPercentage": 31})
_movie("Big Buck Bunny")["UserData"].update({"Played": True, "PlayedPercentage": 100, "IsFavorite": True})
_movie("The General")["UserData"]["IsFavorite"] = True
_episode("Caminandes", 1)["UserData"].update({"Played": True, "PlayedPercentage": 100})
_episode("Caminandes", 2)["UserData"].update({"PlaybackPositionTicks": 75 * TICKS, "PlayedPercentage": 46})
ITEMS[make_id("show", "Caminandes")]["UserData"].update({"IsFavorite": True, "UnplayedItemCount": 2})

VIEWS = [
    {"Id": LIBRARY["Movie"], "Name": "Movies", "Type": "CollectionFolder", "CollectionType": "movies",
     "ServerId": SERVER_ID, "IsFolder": True, "ImageTags": {}, "BackdropImageTags": []},
    {"Id": LIBRARY["Series"], "Name": "Shows", "Type": "CollectionFolder", "CollectionType": "tvshows",
     "ServerId": SERVER_ID, "IsFolder": True, "ImageTags": {}, "BackdropImageTags": []},
    {"Id": LIBRARY["BoxSet"], "Name": "Collections", "Type": "CollectionFolder", "CollectionType": "boxsets",
     "ServerId": SERVER_ID, "IsFolder": True, "ImageTags": {}, "BackdropImageTags": []},
]
VIEW_TYPES = {view_id: kind for kind, view_id in LIBRARY.items()}

CONFIGURATION = {
    "AudioLanguagePreference": "eng",
    "SubtitleLanguagePreference": "eng",
    "SubtitleMode": "Always",
    "PlayDefaultAudioTrack": True,
    "EnableNextEpisodeAutoPlay": True,
}


def user_dto(index=0):
    name, _ = USERS[index]
    return {
        "Id": make_id("user", name), "Name": name, "ServerId": SERVER_ID, "HasPassword": False,
        "HasConfiguredPassword": False, "PrimaryImageTag": "a1",
        "Configuration": CONFIGURATION, "Policy": {"IsAdministrator": False},
    }


def episodes_of(series_id, season_id=None):
    out = [i for i in ITEMS.values() if i["Type"] == "Episode" and i["SeriesId"] == series_id
           and (season_id is None or i["SeasonId"] == season_id)]
    return sorted(out, key=lambda e: (e["ParentIndexNumber"], e["IndexNumber"]))


def next_up(series_id=None):
    out = []
    for show in (i for i in ITEMS.values() if i["Type"] == "Series"):
        if series_id and show["Id"] != series_id:
            continue
        eps = episodes_of(show["Id"])
        if any(e["UserData"]["Played"] or e["UserData"]["PlaybackPositionTicks"] for e in eps):
            following = next((e for e in eps if not e["UserData"]["Played"] and not e["UserData"]["PlaybackPositionTicks"]), None)
            if following:
                out.append(following)
    return out


def resume():
    return [i for i in ITEMS.values() if i["UserData"]["PlaybackPositionTicks"] > 0]


def versions(item):
    """Versions as AIOStreams formats them, described plainly, from a demo provider."""
    stem = re.sub(r"[^a-z0-9]+", "-", item.get("SeriesName", item["Name"]).lower()).strip("-")
    if item["Type"] == "Episode":
        stem += f"-s{item['ParentIndexNumber']:02d}e{item['IndexNumber']:02d}"
    rows = [
        ("4K · Dolby Vision", "2160p 🎞 HEVC", "Dolby Vision · HDR10 🎧 Dolby Atmos 🔊 5.1", "18.4 GiB · 32.1 Mbps", "2160p-dolby-vision"),
        ("4K · HDR10", "2160p 🎞 HEVC", "HDR10 🎧 Dolby Digital Plus 🔊 5.1", "14.2 GiB · 24.8 Mbps", "2160p-hdr10"),
        ("1080p", "1080p 🎞 AVC", "SDR 🎧 Dolby Digital Plus 🔊 5.1", "6.1 GiB · 10.6 Mbps", "1080p"),
        ("720p", "720p 🎞 AVC", "SDR 🎧 AAC 🔊 Stereo", "2.3 GiB · 4.0 Mbps", "720p"),
    ]
    out = []
    for n, (name, line1, line2, size, release) in enumerate(rows):
        # The version's number first: ids are cut to 32 characters, which would drop it at the end.
        source_id = make_id("src", str(n), item["Id"])
        out.append({
            "Id": item["Id"] if n == 0 else source_id,
            "Name": name,
            "Path": None,
            "Protocol": "Http",
            "Container": "mp4",
            "Size": int(float(size.split()[0]) * 1024 ** 3),
            "SupportsDirectPlay": True,
            "MediaStreams": [
                {"Type": "Video", "Index": 0, "Codec": "h264"},
                {"Type": "Audio", "Index": 1, "Codec": "aac", "Language": "eng", "DisplayTitle": "English - AAC - Stereo"},
                {"Type": "Subtitle", "Index": 2, "Codec": "srt", "Language": "eng", "DisplayTitle": "English",
                 "IsExternal": True, "DeliveryUrl": f"/Videos/{item['Id']}/{source_id}/Subtitles/2/0/Stream.srt"},
            ],
            "aiostreams": {
                "id": source_id,
                "name": name,
                "description": f"🎥 {line1}\n📺 {line2}\n📦 {size}\n📁 {stem}-{release}.mkv\n🔍 Demo server",
            },
        })
    return out


SUBTITLES = """1
00:00:00,500 --> 00:01:00,000
This is how subtitles look in AIOStreams.

"""


def query_items(q):
    get = lambda k: (q.get(k) or q.get(k.lower()) or [None])[0]
    ids = get("Ids")
    if ids:
        return [ITEMS[i] for i in ids.split(",") if i in ITEMS]
    pool = list(ITEMS.values())
    types = get("IncludeItemTypes")
    parent = get("ParentId")
    if parent in MEMBERS:
        pool = [ITEMS[i] for i in MEMBERS[parent]]
    elif parent in VIEW_TYPES:
        types = types or VIEW_TYPES[parent]
        pool = [i for i in pool if i.get("ParentId") == parent]
    elif parent:
        pool = [i for i in pool if i.get("ParentId") == parent]
    if types:
        allowed = set(types.split(","))
        pool = [i for i in pool if i["Type"] in allowed]
    elif not parent:
        pool = [i for i in pool if i["Type"] in ("Movie", "Series")]
    term = get("SearchTerm")
    if term:
        pool = [i for i in pool if term.lower() in i["Name"].lower()]
    filters = get("Filters") or ""
    if "IsFavorite" in filters:
        pool = [i for i in pool if i["UserData"].get("IsFavorite")]
    start = int(get("StartIndex") or 0)
    limit = int(get("Limit") or 100)
    return pool[start:start + limit]


ARTWORK = Path(__file__).parent / "artwork"


@lru_cache(maxsize=None)
def image(item_id, kind):
    if kind == "avatar":
        index = next((n for n, (name, _) in enumerate(USERS) if make_id("user", name) == item_id), 0)
        return art.jpeg(art.avatar(*USERS[index]))
    item = ITEMS.get(item_id, {})
    if kind == "logo":
        return art.png(art.logo(item.get("Name", "Demo")))
    primary, backdrop = ART.get(item_id, ("sintel-poster", "sintel-backdrop"))
    return (ARTWORK / f"{primary if kind == 'primary' else backdrop}.jpg").read_bytes()


def person_image(person_id):
    return art.jpeg(art.avatar("·", (60, 60, 70)))


class Handler(BaseHTTPRequestHandler):
    # Keep-alive and ranges, as Apple's player expects of a video server.
    protocol_version = "HTTP/1.1"
    video: Path = None

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.command, self.path[:160]))

    def _send(self, status, body=b"", kind="application/json", extra=None):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, value, status=200):
        self._send(status, json.dumps(value).encode())

    def do_OPTIONS(self):
        self._send(204)

    def do_HEAD(self):
        self.do_GET()

    def _route(self):
        url = urlparse(self.path)
        path = re.sub(r"^/jellyfin", "", url.path, flags=re.I) or "/"
        return path, parse_qs(url.query)

    def _video(self):
        data_len = self.video.stat().st_size
        start, end = 0, data_len - 1
        match = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range") or "")
        status = 200
        if match:
            status = 206
            if match.group(1):
                start = int(match.group(1))
                end = int(match.group(2)) if match.group(2) else end
            else:
                start = data_len - int(match.group(2))
        end = min(end, data_len - 1)
        with open(self.video, "rb") as f:
            f.seek(start)
            body = f.read(end - start + 1)
        extra = {"Accept-Ranges": "bytes"}
        if status == 206:
            extra["Content-Range"] = f"bytes {start}-{end}/{data_len}"
        self._send(status, body, "video/mp4", extra)

    def do_GET(self):
        path, q = self._route()
        lower = path.lower()
        if lower == "/system/info/public":
            return self._json({"ServerName": "Demo Server", "Version": "10.10.0", "Id": SERVER_ID,
                               "ProductName": "Jellyfin Server", "StartupWizardCompleted": True,
                               "aiostreams": {"features": {}}})
        if lower == "/users/public":
            return self._json([{**user_dto(n), "Configuration": None} for n in range(len(USERS))])
        if lower in ("/users/me",) or re.fullmatch(r"/users/[0-9a-z]+", lower):
            return self._json(user_dto())
        if lower == "/quickconnect/enabled":
            return self._json(True)
        if lower == "/userviews" or re.fullmatch(r"/users/[0-9a-z]+/views", lower):
            return self._json({"Items": VIEWS, "TotalRecordCount": len(VIEWS)})
        if lower in ("/useritems/resume",) or re.fullmatch(r"/users/[0-9a-z]+/items/resume", lower):
            items = resume()
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        if lower == "/shows/nextup":
            items = next_up((q.get("SeriesId") or q.get("seriesId") or [None])[0])
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        m = re.fullmatch(r"/shows/([0-9a-z]+)/seasons", lower)
        if m:
            items = sorted((i for i in ITEMS.values() if i["Type"] == "Season" and i["SeriesId"] == m.group(1)),
                           key=lambda s: s["IndexNumber"])
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        m = re.fullmatch(r"/shows/([0-9a-z]+)/episodes", lower)
        if m:
            items = episodes_of(m.group(1), (q.get("SeasonId") or q.get("seasonId") or [None])[0])
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        m = re.fullmatch(r"/items/([0-9a-z]+)/similar", lower)
        if m:
            kind = ITEMS.get(m.group(1), {}).get("Type", "Movie")
            items = [i for i in ITEMS.values() if i["Type"] == kind and i["Id"] != m.group(1)][:8]
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        if lower == "/items" or re.fullmatch(r"/users/[0-9a-z]+/items", lower):
            items = query_items(q)
            return self._json({"Items": items, "TotalRecordCount": len(items)})
        m = re.fullmatch(r"/(?:users/[0-9a-z]+/)?items/([0-9a-z]+)", lower)
        if m and m.group(1) in ITEMS:
            return self._json(ITEMS[m.group(1)])
        m = re.fullmatch(r"/items/([0-9a-z]+)/images/(primary|backdrop|logo|thumb)(?:/\d+)?", lower)
        if m:
            item_id, kind = m.group(1), m.group(2)
            if item_id.startswith("person"):
                return self._send(200, person_image(item_id), "image/jpeg")
            if kind == "thumb":
                kind = "backdrop"
            body = image(item_id, kind)
            return self._send(200, body, "image/png" if kind == "logo" else "image/jpeg")
        m = re.fullmatch(r"/users/([0-9a-z]+)/images/primary", lower)
        if m:
            return self._send(200, image(m.group(1), "avatar"), "image/jpeg")
        if lower.startswith("/displaypreferences/"):
            return self._json({"Id": "aiostreams-web", "CustomPrefs": {"saved": "1"}})
        if lower == "/aiostreams/history":
            played = [i for i in ITEMS.values() if i["UserData"]["Played"] or i["UserData"]["PlaybackPositionTicks"]]
            now = int(time.time() * 1000)
            entries = [{"userId": user_dto()["Id"], "itemKey": i["Id"], "kind": i["Type"].lower(),
                        "played": i["UserData"]["Played"], "playCount": 1, "positionMs": 0, "durationMs": 0,
                        "favorite": False, "lastPlayedAt": now - n * 86_400_000, "sortAt": now - n * 86_400_000,
                        "origin": "local", "tracker": None, "item": i} for n, i in enumerate(played)]
            return self._json({"items": entries, "cursor": None})
        if "/subtitles/" in lower:
            return self._send(200, SUBTITLES.encode(), "text/plain; charset=utf-8")
        if re.fullmatch(r"/videos/[0-9a-z]+/stream(\.\w+)?", lower) or lower == "/media/demo.mp4":
            return self._video()
        if lower in ("/aiostreams/users",):
            return self._json([])
        # Anything else answers as an empty list, which every page shows as nothing to show.
        return self._json({"Items": [], "TotalRecordCount": 0})

    def do_POST(self):
        path, q = self._route()
        lower = path.lower()
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        if lower == "/users/authenticatebyname" or lower == "/users/authenticatewithquickconnect":
            return self._json({"AccessToken": TOKEN, "ServerId": SERVER_ID, "User": user_dto(),
                               "SessionInfo": {"Id": "demo-session"}})
        if lower == "/quickconnect/initiate":
            return self._json({"Secret": "demo-secret", "Code": "428913", "Authenticated": False})
        m = re.fullmatch(r"/items/([0-9a-z]+)/playbackinfo", lower)
        if m and m.group(1) in ITEMS:
            return self._json({"MediaSources": versions(ITEMS[m.group(1)]), "PlaySessionId": "demo-play"})
        return self._send(204)

    def do_DELETE(self):
        return self._send(204)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8096)
    parser.add_argument("--video", type=Path, default=Path(__file__).parent / "demo.mp4")
    args = parser.parse_args()
    Handler.video = args.video
    server = ThreadingHTTPServer(("0.0.0.0", args.port), Handler)
    print(f"demo server on http://127.0.0.1:{args.port}/jellyfin", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
