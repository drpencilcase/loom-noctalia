#!/usr/bin/env python3
"""loom-bridge: loomd's socket in the message shapes the Noctalia Roon plugin already speaks.

Reads JSON lines on stdin (commands), writes JSON lines on stdout (events); see lib/client.luau and service.luau for the
vocabulary. Everything goes over one `full` connection to loomd (docs/ipc-protocol.md in the loom repo): state from its
props and models, commands as `call`s, search through the request/reply `search` command. No `loom` CLI is involved.
"""
import itertools
import json
import re
import os
import socket
import sys
import threading
import time

SOCK = os.environ.get("LOOM_DAEMON_SOCKET") or "/tmp/codes.noa.Loomd-%d" % os.getuid()
if not SOCK.startswith("/"):
    SOCK = "/tmp/" + SOCK
TIMEOUT = 20  # seconds a search or library request may take before it is answered with an error
QUEUE_ROWS = 100  # queue rows shown, from the current track on
WAVE_BARS = 200  # waveform bars the panel draws (loomd sends 2000 points)

out_lock = threading.Lock()


def emit(msg):
    with out_lock:
        sys.stdout.write(json.dumps(msg, separators=(",", ":")) + "\n")
        sys.stdout.flush()


def later(seconds, fn, *args):
    t = threading.Timer(seconds, fn, args)
    t.daemon = True
    t.start()


def log(level, message):
    emit({"type": "log", "level": level, "message": message})


# ---- Browse: pages built from loomd's typed models and detail props ----------------------------------------------------------
# loomd has no generic browse tree (the extension API's Explore hierarchy), so each page kind is assembled from what loomd offers:
# the library models (albums, artists, library:tracks), the playlist rail, loadList lists (genres, myliveradio), the album / artist /
# genre / playlist detail props that the open* calls fill, and streaming shelves. A page goes to the plugin as
#   {type: "page", id, title, subtitle, imageKey, artUrl, loading, more, play, sections: [{title, items}]}
# and is sent again whenever what it shows changes (detail props arrive in several steps). Every item carries `open` (a page to go to)
# and / or `play` (a descriptor the plugin hands back with "browse_play"), so the Luau side never needs to know loomd's calls.

PAGE_ROWS = 100  # rows of a paged list shown at first; "Load more" adds as many again

# Roon's Qobuz page (Loom's GTK frontend, pages/service.cpp qobuzTabs): section, then (title, Core method, row kind).
QOBUZ = [
    ("New releases", [("Grand Selection", "GetNewAlbums", "album"), ("Still trending", "GetStillTrendingAlbums", "album"),
                      ("Press awards", "GetPressAwardsAlbums", "album"), ("Top albums", "GetTopAlbums", "album")]),
    ("Playlists", [("New playlists", "GetNewPlaylists", "playlist"), ("Focus", "GetFocusPlaylists", "playlist"),
                   ("Moods", "GetMoodPlaylists", "playlist"), ("Listening with", "GetListeningWithPlaylists", "playlist")]),
    ("Taste of Qobuz", [("Ideal discography", "GetIdealDiscographyAlbums", "album"), ("Qobuzissimes", "GetQobuzissimesAlbums", "album")]),
    ("My Qobuz", [("My playlists", "GetMyPlaylists", "playlist"), ("Favorite albums", "GetFavoriteAlbums", "album"),
                  ("Favorite artists", "GetFavoriteArtists", "artist"), ("Favorite tracks", "GetFavoriteTracks", "track")]),
]

LIBRARY_MODELS = {"albums": ("albums", "album", "Albums"), "artists": ("artists", "artist", "Artists"),
                  "tracks": ("library:tracks", "track", "Tracks")}


def nav(title, page, glyph, subtitle=""):
    return {"kind": "nav", "title": title, "subtitle": subtitle, "glyph": glyph, "open": page}


class Browser:
    def __init__(self, bridge):
        self.b = bridge
        self.cur = None  # {"id", "page", "limit"}
        self.models = {}  # model id -> {"total", "rows": {index: row}}
        self.search_ids = {}  # our search id -> query
        self.search_results = {}  # query -> results map, or {"error": text}

    # -- models ------------------------------------------------------------------------------------------------------------
    def model(self, mid):
        return self.models.setdefault(mid, {"total": 0, "rows": {}, "loaded": False})

    def model_event(self, ev, j):
        """Keep every non-queue model loomd sends; True when the open page uses it."""
        mid = j.get("id")
        m = self.model(mid)
        if ev == "modelReset":
            m["rows"] = dict(enumerate(j.get("rows") or []))
            m["total"] = j.get("total", len(m["rows"]))
            m["loaded"] = True
        elif ev == "modelMeta":
            m["total"] = j.get("total", 0)
            if j.get("reset"):
                m["rows"] = {}
                if self.uses(mid):
                    self.fetch(mid, 0, self.cur["limit"])
        elif ev == "modelRows":
            for i, r in enumerate(j.get("rows") or []):
                m["rows"][j.get("start", 0) + i] = r
            m["loaded"] = True
        return self.uses(mid)

    def snapshot(self, models):
        for mid, m in (models or {}).items():
            if mid != "queue":
                self.models[mid] = {"total": m.get("total", 0), "rows": dict(enumerate(m.get("rows") or [])), "loaded": bool(m.get("rows"))}

    def uses(self, mid):
        return self.cur is not None and self.model_of(self.cur["page"]) == mid

    def model_of(self, page):
        k = page.get("kind")
        if k in LIBRARY_MODELS:
            return LIBRARY_MODELS[k][0]
        return {"liveradio": "list:myliveradio", "genres": "list:genres", "playlist": "list:playlist",
                "shelf": "shelf:%s/%s" % (page.get("service"), page.get("method"))}.get(k)

    def fetch(self, mid, start, count):
        m = self.model(mid)
        missing = [i for i in range(start, min(start + count, m["total"] or start + count)) if i not in m["rows"]]
        if missing:
            self.b.send({"cmd": "fetchRows", "id": mid, "start": missing[0], "count": missing[-1] - missing[0] + 1})

    def rows(self, mid, limit):
        m = self.model(mid)
        return [m["rows"][i] for i in range(min(limit, m["total"] or len(m["rows"]))) if i in m["rows"]]

    # -- requests from the plugin ------------------------------------------------------------------------------------------
    def open(self, m):
        page = m.get("page") or {"kind": "root"}
        self.cur = {"id": m.get("id"), "page": page, "limit": PAGE_ROWS}
        self.load(page, refresh=bool(m.get("refresh")))
        self.b.last.pop("page", None)
        self.publish()

    def more(self, m):
        if self.cur is None or self.cur["id"] != m.get("id"):
            return
        page = self.cur["page"]
        start = self.cur["limit"]
        self.cur["limit"] += PAGE_ROWS
        if page.get("kind") == "shelf":
            self.b.call("shelf", {"service": page["service"], "method": page["method"], "key": "%s/%s" % (page["service"], page["method"]),
                                  "more": True})
        elif self.model_of(page):
            self.fetch(self.model_of(page), start, PAGE_ROWS)
        self.publish()

    def load(self, page, refresh=False):
        k = page.get("kind")
        call = self.b.call
        if k in LIBRARY_MODELS:
            self.fetch(LIBRARY_MODELS[k][0], 0, PAGE_ROWS)
        elif k == "liveradio":
            call("loadList", {"name": "myliveradio"})
        elif k == "genres":
            call("loadList", {"name": "genres"})
        elif k == "album":
            call("openAlbum", {"key": page.get("key")})
        elif k == "artist":
            call("openArtist", {"key": page.get("key")})
        elif k == "genre":
            call("openGenre", {"name": page.get("name")})
        elif k == "playlist":
            self.models.pop("list:playlist", None)
            call("openPlaylist", {"oid": page.get("oid")})
        elif k == "shelf":
            mid = self.model_of(page)
            if refresh or not self.model(mid)["loaded"]:
                self.models.pop(mid, None)
                call("shelf", {"service": page["service"], "method": page["method"], "key": "%s/%s" % (page["service"], page["method"]),
                               "count": PAGE_ROWS})
        elif k == "search":
            q = page.get("query", "")
            if refresh or q not in self.search_results:
                ours = "noctalia-loom:browse:%d" % next(self.b.ids)
                self.search_ids[ours] = q
                self.search_results.pop(q, None)
                self.b.send({"cmd": "search", "query": q, "id": ours})

    def search_result(self, ours, results):
        q = self.search_ids.pop(ours, None)
        if q is None:
            return False
        if results.get("state") in ("timeout", "error") and not any(results.get(k) for k in ("albums", "artists", "tracks", "playlists")):
            self.search_results[q] = {"error": "Roon search %s" % results.get("state")}
        else:
            self.search_results[q] = results
        if self.cur and self.cur["page"].get("kind") == "search" and self.cur["page"].get("query") == q:
            self.publish()
        return True

    def play(self, m):
        d, how = m.get("play") or {}, m.get("how") or "now"
        via, call = d.get("via"), self.b.call
        if via == "selection":
            call("playSelection", {"kind": d.get("kind"), "oids": [str(d.get("oid"))], "how": how})
        elif via == "albumTrack":
            call("playAlbumTrack", {"index": d.get("index", 0), "how": "nowFromHere" if how == "now" else how})
        elif via == "playlist":
            call("playPlaylist", {"playlist": str(d.get("playlist")), "how": how})
        elif via == "playlistTrack":
            call("playPlaylist", {"playlist": str(d.get("playlist")), "from": str(d.get("from")), "how": "nowFromHere" if how == "now" else how})
        elif via == "station":
            call("activateRow", {"kind": "station", "oid": str(d.get("oid")), "title": d.get("title", "")})
        elif via == "genre":
            call("playGenre", {"name": d.get("name"), "how": how})
        elif via == "artist":
            call("playArtist", {"how": how})

    # -- items -------------------------------------------------------------------------------------------------------------
    def row(self, r, kind=None):
        """One list row of loomd's (library, shelf, detail prop, search) as a browse item; None for kinds there is nothing to do with."""
        if not isinstance(r, dict):
            return None
        kind = r.get("kind") or kind
        img = r.get("image") or r.get("avatar") or ""
        title = r.get("title") or r.get("name") or ""
        it = {"kind": kind, "title": title, "imageKey": img, "artUrl": self.b.art(img, 128), "length": r.get("length") or 0,
              "subtitle": r.get("subtitle") or r.get("artist") or ""}
        oid = r.get("oid")
        if kind == "album":
            it["subtitle"] = " · ".join(x for x in (r.get("artist") or "", str(r.get("year") or "")) if x and x != "None") or it["subtitle"]
            if r.get("key"):
                it["open"] = {"kind": "album", "key": str(r["key"]), "title": title}
            if oid:
                it["play"] = {"via": "selection", "kind": "album", "oid": oid}
        elif kind == "artist":
            it["subtitle"] = r.get("subtitle") or ""
            if r.get("key"):
                it["open"] = {"kind": "artist", "key": str(r["key"]), "title": title}
            if oid:
                it["play"] = {"via": "selection", "kind": "artist", "oid": oid}
        elif kind == "track":
            it["subtitle"] = r.get("artist") or r.get("subtitle") or ""
            if r.get("albumTitle") and r.get("albumTitle") not in it["subtitle"]:
                it["subtitle"] = " · ".join(x for x in (it["subtitle"], r["albumTitle"]) if x)
            if not oid:
                return None
            it["play"] = {"via": "selection", "kind": "track", "oid": oid}
        elif kind == "playlist":
            it["subtitle"] = r.get("subtitle") or r.get("artist") or r.get("service") or ""
            if not oid:
                return None
            it["open"] = {"kind": "playlist", "oid": str(oid), "title": title, "image": img}
            it["play"] = {"via": "playlist", "playlist": oid}
        elif kind == "station":
            if not oid:
                return None
            it["play"] = {"via": "station", "oid": oid, "title": title}
        elif kind == "genre":
            name = r.get("key") or r.get("name") or title
            it["subtitle"] = r.get("trailing") or ("%s albums" % r["albums"] if r.get("albums") else "")
            it["open"] = {"kind": "genre", "name": name, "title": title}
            it["play"] = {"via": "genre", "name": name}
        else:
            return None
        return it

    def items(self, rows, kind=None, limit=None):
        out = []
        for r in rows[:limit] if limit else rows:
            it = self.row(r, kind)
            if it:
                out.append(it)
        return out

    # -- pages -------------------------------------------------------------------------------------------------------------
    def publish(self):
        if self.cur is None:
            return
        page = self.build(self.cur["page"], self.cur["limit"])
        page.update({"type": "page", "id": self.cur["id"]})
        page.setdefault("title", self.cur["page"].get("title", ""))
        self.b.push("page", page)

    def build(self, page, limit):
        k = page.get("kind")
        fn = getattr(self, "page_" + str(k), None)
        if fn is None:
            return {"title": "Explore", "sections": [], "loading": False}
        out = fn(page, limit)
        out.setdefault("loading", False)
        out.setdefault("sections", [])
        if out.get("imageKey") and not out.get("artUrl"):
            out["artUrl"] = self.b.art(out["imageKey"], 256)
        return out

    def page_root(self, page, limit):
        items = [nav("Library", {"kind": "library", "title": "Library"}, "books"),
                 nav("Playlists", {"kind": "playlists", "title": "Playlists"}, "playlist"),
                 nav("My Live Radio", {"kind": "liveradio", "title": "My Live Radio"}, "radio"),
                 nav("Genres", {"kind": "genres", "title": "Genres"}, "category")]
        for svc in self.b.props.get("services") or []:
            if svc.get("id") == "qobuz":
                items.append(nav(svc.get("name") or "Qobuz", {"kind": "qobuz", "title": svc.get("name") or "Qobuz"}, "wave-sine"))
        return {"title": "Explore", "sections": [{"title": "", "items": items}]}

    def page_library(self, page, limit):
        items = []
        for k, glyph in (("albums", "disc"), ("artists", "user"), ("tracks", "music")):
            mid, _, title = LIBRARY_MODELS[k]
            total = self.model(mid)["total"]
            items.append(nav(title, {"kind": k, "title": title}, glyph, "%d %s" % (total, title.lower()) if total else ""))
        return {"title": "Library", "sections": [{"title": "", "items": items}]}

    def paged(self, mid, kind, title, limit):
        m = self.model(mid)
        rows = self.rows(mid, limit)
        return {"title": title, "subtitle": "%d %s" % (m["total"], title.lower()) if m["total"] else "",
                "loading": len(rows) < min(limit, m["total"]) or (not m["loaded"] and not m["total"]),
                "more": m["total"] > limit, "sections": [{"title": "", "items": self.items(rows, kind)}]}

    def page_albums(self, page, limit):
        return self.paged("albums", "album", "Albums", limit)

    def page_artists(self, page, limit):
        return self.paged("artists", "artist", "Artists", limit)

    def page_tracks(self, page, limit):
        return self.paged("library:tracks", "track", "Tracks", limit)

    def page_playlists(self, page, limit):
        seen, rows = set(), []
        for mid in ("railPlaylists", "playlists"):
            for r in self.rows(mid, 1000):
                if r.get("oid") not in seen:
                    seen.add(r.get("oid"))
                    rows.append(r)
        return {"title": "Playlists", "sections": [{"title": "", "items": self.items(rows, "playlist")}]}

    def page_liveradio(self, page, limit):
        m = self.model("list:myliveradio")
        return {"title": "My Live Radio", "loading": not m["loaded"], "empty": "No stations in My Live Radio",
                "sections": [{"title": "", "items": self.items(self.rows("list:myliveradio", 1000), "station")}]}

    def page_genres(self, page, limit):
        m = self.model("list:genres")
        return {"title": "Genres", "loading": not m["loaded"],
                "sections": [{"title": "", "items": self.items(self.rows("list:genres", 1000), "genre")}]}

    def page_qobuz(self, page, limit):
        return {"title": page.get("title") or "Qobuz", "sections": [
            {"title": sec, "items": [nav(t, {"kind": "shelf", "service": "qobuz", "method": meth, "rowKind": rk, "title": t},
                                         {"album": "disc", "playlist": "playlist", "artist": "user", "track": "music"}[rk])
                                     for t, meth, rk in shelves]} for sec, shelves in QOBUZ]}

    def page_shelf(self, page, limit):
        mid = self.model_of(page)
        m = self.model(mid)
        rows = self.rows(mid, limit)
        return {"title": page.get("title", ""), "loading": not m["loaded"], "more": m["total"] > limit,
                "sections": [{"title": "", "items": self.items(rows, page.get("rowKind"))}]}

    def page_album(self, page, limit):
        a = self.b.props.get("album") or {}
        if str(a.get("key")) != str(page.get("key")):
            return {"title": page.get("title", ""), "loading": True}
        tracks = a.get("tracks") or []
        discs = {}
        for i, t in enumerate(tracks):
            if not t.get("oid"):
                continue
            it = {"kind": "track", "title": t.get("title", ""), "length": t.get("length") or 0, "number": t.get("number"),
                  "subtitle": t.get("artist") or "", "play": {"via": "albumTrack", "index": i}, "trackOid": t.get("oid")}
            discs.setdefault(t.get("disc") or 1, []).append(it)
        multi = len(discs) > 1
        sections = [{"title": ("Disc %s" % d) if multi else "", "items": discs[d]} for d in sorted(discs)]
        if a.get("moreFromArtist"):
            sections.append({"title": "More from " + (a.get("artist") or "this artist"), "items": self.items(a["moreFromArtist"], "album", 12)})
        year = a.get("year") or ""
        return {"title": a.get("title", ""), "subtitle": " · ".join(str(x) for x in (a.get("artist"), year) if x),
                "detail": " · ".join(x for x in (a.get("formatName") or "", "%d tracks" % len(tracks) if tracks else "") if x),
                "imageKey": a.get("image", ""), "loading": a.get("status") == "InProgress" and not tracks,
                "play": {"via": "selection", "kind": "album", "oid": a.get("oid")} if a.get("oid") else None,
                "artistOpen": {"kind": "artist", "key": str(a["artists"][0]["key"]), "title": a["artists"][0].get("name", "")}
                if a.get("artists") and a["artists"][0].get("key") else None,
                "sections": sections}

    def page_artist(self, page, limit):
        a = self.b.props.get("artist") or {}
        if str(a.get("key")) != str(page.get("key")):
            return {"title": page.get("title", ""), "loading": True}
        sections = []
        if a.get("popularTracks"):
            sections.append({"title": "Popular tracks", "items": self.items(a["popularTracks"], "track", 10)})
        for g in a.get("libraryGroups") or []:
            sections.append({"title": "In your library · " + (g.get("title") or "Albums"), "items": self.items(g.get("albums") or [], "album")})
        for g in a.get("discography") or []:
            # loomd titles a collaborator group "WithCollaboratorAlbums with <name>"; Roon says "With <name>".
            title = ("With " + g["collaborator"]) if g.get("collaborator") else (g.get("title") or "Discography")
            sections.append({"title": title, "items": self.items(g.get("albums") or [], "album")})
        if a.get("appearsOn"):
            sections.append({"title": "Appears on", "items": self.items(a["appearsOn"], "album", 20)})
        return {"title": a.get("name") or page.get("title", ""), "subtitle": ", ".join((a.get("genres") or [])[:3]),
                "detail": a.get("from") or "", "imageKey": a.get("avatar") or a.get("image") or "",
                "loading": a.get("status") == "InProgress" or bool(a.get("discographyLoading")),
                "play": {"via": "artist"}, "sections": sections}

    def page_genre(self, page, limit):
        g = self.b.props.get("genre") or {}
        if g.get("name") != page.get("name"):
            return {"title": page.get("title", ""), "loading": True}
        sub = [{"kind": "genre", "title": s.get("name", ""), "subtitle": "%s albums" % s["albums"] if s.get("albums") else "",
                "imageKey": s.get("image", ""), "artUrl": self.b.art(s.get("image", ""), 128),
                "open": {"kind": "genre", "name": s.get("name"), "title": s.get("name")}, "play": {"via": "genre", "name": s.get("name")}}
               for s in g.get("subgenres") or [] if s.get("name")]
        sections = [x for x in (
            {"title": "Subgenres", "items": sub},
            {"title": "Recommended albums", "items": self.items(g.get("recommended") or [], "album", 20)},
            {"title": "Artists", "items": self.items(g.get("recommendedArtists") or [], "artist", 20)},
            {"title": "Live radio", "items": self.items(g.get("stations") or [], "station")},
            {"title": "New releases", "items": self.items(g.get("newReleases") or [], "album", 20)},
        ) if x["items"]]
        counts = [("%d albums" % g["albumCount"]) if g.get("albumCount") else "", ("%d artists" % g["artistCount"]) if g.get("artistCount") else ""]
        return {"title": g.get("name", ""), "subtitle": " · ".join(c for c in counts if c), "imageKey": g.get("image", ""),
                "loading": bool(g.get("loading")), "play": {"via": "genre", "name": g.get("name")}, "playLabel": "Start radio",
                "sections": sections}

    def page_playlist(self, page, limit):
        info = self.b.props.get("playlistInfo") or {}
        m = self.model("list:playlist")
        if str(info.get("oid")) != str(page.get("oid")):
            return {"title": page.get("title", ""), "loading": True}
        rows = self.rows("list:playlist", 1000)
        items = []
        for r in rows:
            it = self.row(r, "track")
            if it:
                it["play"] = {"via": "playlistTrack", "playlist": page.get("oid"), "from": r.get("oid")}
                items.append(it)
        return {"title": info.get("title") or page.get("title", ""), "subtitle": info.get("subtitle", ""),
                "imageKey": page.get("image", ""), "loading": info.get("status") == "InProgress" or not m["loaded"],
                "play": {"via": "playlist", "playlist": page.get("oid")}, "sections": [{"title": "", "items": items}]}

    def page_search(self, page, limit):
        q = page.get("query", "")
        res = self.search_results.get(q)
        if res is None:
            return {"title": "“%s”" % q, "loading": True}
        if res.get("error"):
            return {"title": "“%s”" % q, "error": res["error"]}
        sections = [{"title": t, "items": self.items(res.get(f) or [], k, 12)}
                    for t, k, f in (("Artists", "artist", "artists"), ("Albums", "album", "albums"), ("Tracks", "track", "tracks"),
                                    ("Playlists", "playlist", "playlists"))]
        return {"title": "“%s”" % q, "sections": [x for x in sections if x["items"]], "empty": "No results for “%s”" % q}


class Bridge:
    def __init__(self):
        self.sock = None
        self.props = {}
        self.queue_rows = []
        self.queue_start = 0  # queue index of queue_rows[0]
        self.queue_total = 0
        self.lyrics = {}
        self.last = {}
        self.queue_wanted = False
        self.last_pos = None
        self.feedback_seq = None
        self.wlock = threading.Lock()
        # Requests waiting for loomd: search by our own id, library in arrival order. Guarded by plock.
        self.plock = threading.Lock()
        self.ids = itertools.count(1)
        self.pending_search = {}
        self.pending_library = []
        self.browser = Browser(self)

    # ---- loomd -> plugin -------------------------------------------------------------------------------------------------
    def art(self, key, size):
        """DaemonState::artUrl: URLs as they are, `api:` keys from the extension API, other keys from the Core's image server."""
        if not key:
            return ""
        if key.startswith(("http://", "https://")):
            return key
        base = self.props.get("artBase") or ""
        if not base:
            return ""
        if key.startswith("api:"):
            return "%s/api/image/%s?scale=fit&width=%d&height=%d" % (base, key[4:], size, size)
        return "%s/image/%s.1by1_%d.jpg" % (base, key, size)

    def zone(self, z):
        np_ = z.get("nowPlaying") or {}
        has = bool(np_.get("title"))
        outs = []
        for o in z.get("outputs") or []:
            vol = None
            if o.get("hasVolume"):
                vol = {"type": o.get("type") if o.get("type") in ("number", "db", "incremental") else "number",
                       "min": o.get("min"), "max": o.get("max"), "value": o.get("volume"),
                       "step": o.get("step"), "isMuted": bool(o.get("muted"))}
            outs.append({"outputId": o.get("id"), "zoneId": z.get("id"), "name": o.get("name", ""), "state": "", "volume": vol})
        key = np_.get("image") or ""
        return {
            "zoneId": z.get("id"), "name": z.get("name", ""), "state": z.get("state") or "stopped", "iconKey": z.get("iconKey") or "",
            "isPlayAllowed": bool(z.get("canPlay")), "isPauseAllowed": bool(z.get("canPause")),
            "isNextAllowed": bool(z.get("canNext")), "isPreviousAllowed": bool(z.get("canPrevious")),
            "isSeekAllowed": bool(z.get("canSeek")), "queueItemsRemaining": 0, "queueTimeRemaining": 0,
            "settings": {"loop": z.get("loop") or "disabled", "shuffle": bool(z.get("shuffle")), "autoRadio": bool(z.get("radio"))},
            "outputs": outs,
            "nowPlaying": {
                "title": np_.get("title", ""), "artist": np_.get("artist", ""), "album": np_.get("album", ""),
                "line1": np_.get("title", ""), "line2": np_.get("artist", ""), "line3": np_.get("album", ""),
                "oneLine": np_.get("title", ""), "twoLine1": np_.get("title", ""), "twoLine2": np_.get("artist", ""),
                "imageKey": key, "artUrl": self.art(key, 512), "length": np_.get("length", 0), "position": np_.get("position", 0),
            } if has else None,
        }

    def push(self, name, msg):
        s = json.dumps(msg, sort_keys=True)
        if self.last.get(name) != s:
            self.last[name] = s
            emit(msg)

    def publish(self):
        p = self.props
        if p.get("internalLink") == "connected" or p.get("zones"):
            self.push("status", {"type": "status", "state": "paired", "coreName": p.get("coreName", ""), "message": "", "host": p.get("manualCoreHost", "")})
        else:
            self.push("status", {"type": "status", "state": "searching", "coreName": "", "message": "loomd is looking for a Roon Core", "host": ""})
        self.push("zones", {"type": "zones", "zones": [self.zone(z) for z in p.get("zones") or []]})
        qi, ri = p.get("queueInfo") or {}, p.get("radioInfo") or {}
        self.push("info", {"type": "info", "zoneId": p.get("currentZoneId", ""),
                           "queueRemaining": qi.get("trackCountRemaining", 0), "queueSecondsRemaining": qi.get("lengthSecondsRemaining", 0),
                           "liveRadio": bool(qi.get("liveRadio")), "radioRunning": bool(ri.get("running")), "radioSeed": ri.get("seed", ""),
                           "radioPaused": bool(ri.get("paused")), "clearLabel": qi.get("clearLabel") or ""})
        ms = p.get("mprisStatus") or {}
        self.push("mpris", {"type": "mpris", "active": bool(ms.get("active")), "enabled": bool(ms.get("enabled")),
                            "autoDisabled": bool(ms.get("autoDisabled"))})
        self.publish_waveform()
        if self.queue_wanted:
            self.publish_queue()

    def publish_waveform(self):
        """loomd's 2000 waveform points (0..255) as WAVE_BARS bars of 0..1, scaled to the loudest bar. Each bar samples one point (the mean of
        it and its neighbour, as Roon draws it) rather than averaging its whole slice, which would flatten the peaks."""
        w = self.props.get("waveform") or {}
        pts = w.get("points") or []
        bars = []
        if w.get("available") and len(pts) >= WAVE_BARS:
            n = len(pts)
            for i in range(WAVE_BARS):
                j = min(n - 2, (2 * i + 1) * n // (2 * WAVE_BARS))
                bars.append((pts[j] + pts[j + 1]) / 2)
            top = max(bars) or 1
            bars = [round(b / top, 3) for b in bars]
        self.push("waveform", {"type": "waveform", "zoneId": self.props.get("currentZoneId", ""), "bars": bars})

    def publish_lyrics(self):
        """The playing track's lyrics: LRC parsed into timed lines when synced, else the plain text split into lines."""
        lrc = self.lyrics.get("lrc") or ""
        lines = []
        for raw in lrc.splitlines():
            stamps = re.findall(r"\[(\d+):(\d+(?:\.\d+)?)\]", raw)
            text = re.sub(r"\[[^\]]*\]", "", raw).strip()
            for m, sec in stamps:
                lines.append({"t": round(int(m) * 60 + float(sec), 2), "text": text})
        lines.sort(key=lambda l: l["t"])
        synced = bool(lines)
        if not synced:
            lines = [{"t": -1, "text": l.strip()} for l in (self.lyrics.get("plain") or "").splitlines()]
            while lines and not lines[-1]["text"]:
                lines.pop()
        credit = self.props.get("lyricsCredit") or {}
        self.push("lyrics", {"type": "lyrics", "zoneId": self.props.get("currentZoneId", ""), "synced": synced, "lines": lines,
                             "source": self.lyrics.get("source", ""), "author": credit.get("author", ""),
                             "publisher": credit.get("publisher", "")})

    def queue_from(self):
        """Where the shown queue starts: the current track (queueInfo.currentIndex), else the first row."""
        idx = (self.props.get("queueInfo") or {}).get("currentIndex", -1)
        return idx if isinstance(idx, int) and idx >= 0 else 0

    def fetch_queue(self):
        start = self.queue_from()
        if start != self.queue_start or not self.queue_rows:
            self.queue_start = start
            self.queue_rows = []
        self.send({"cmd": "fetchRows", "id": "queue", "start": start, "count": QUEUE_ROWS})

    def publish_queue(self):
        items = [{"queueItemId": r.get("id"), "title": r.get("title", ""), "subtitle": r.get("artist", ""), "album": r.get("album", ""),
                  "imageKey": r.get("image", ""), "artUrl": self.art(r.get("image", ""), 128), "length": r.get("length", 0)}
                 for r in self.queue_rows if r and r.get("kind") not in ("played", "skipped")]
        self.push("queue", {"type": "queue", "zoneId": self.props.get("currentZoneId", ""), "items": items})

    def position(self, sec):
        sec = int(sec or 0)
        if sec != self.last_pos:
            self.last_pos = sec
            emit({"type": "seek", "zoneId": self.props.get("currentZoneId", ""), "position": sec})

    def feedback(self):
        """playFeedback {seq, text} after every play (Roon's toast: "1 track will play next"), passed on as a log line."""
        fb = self.props.get("playFeedback") or {}
        if fb.get("text") and fb.get("seq") != self.feedback_seq:
            self.feedback_seq = fb.get("seq")
            emit({"type": "toast", "text": fb["text"]})

    def event(self, j):
        ev = j.get("event")
        if ev == "snapshot":
            self.props = dict(j.get("props") or {})
            self.feedback_seq = (self.props.get("playFeedback") or {}).get("seq")
            self.lyrics = j.get("lyrics") or {}
            self.browser.snapshot(j.get("models"))
            self.queue_rows, self.queue_start = [], -1
            self.position((j.get("position") or {}).get("sec"))
            self.publish()
            self.publish_lyrics()
            self.fetch_queue()
        elif ev == "props":
            changes = j.get("changes") or {}
            self.props.update(changes)
            if "playFeedback" in changes:
                self.feedback()
            if "queueInfo" in changes and self.queue_from() != self.queue_start:
                self.fetch_queue()
            if "lyricsCredit" in changes:
                self.publish_lyrics()
            self.publish()
            if changes.keys() & {"album", "artist", "genre", "playlistInfo", "services"}:
                self.browser.publish()
        elif ev == "position":
            self.position(j.get("sec"))
        elif ev == "lyrics":
            self.lyrics = j
            self.publish_lyrics()
        elif ev == "modelReset" and j.get("id") == "queue":
            # A small queue comes whole: keep the part from the current track on.
            self.queue_start = self.queue_from()
            self.queue_rows = (j.get("rows") or [])[self.queue_start:self.queue_start + QUEUE_ROWS]
            self.publish()
        elif ev == "modelMeta" and j.get("id") == "queue":
            self.queue_total = j.get("total", 0)
            self.queue_start = -1
            self.fetch_queue()
        elif ev == "modelRows" and j.get("id") == "queue":
            rows = j.get("rows") or []
            off = j.get("start", 0) - self.queue_start
            if 0 <= off <= len(self.queue_rows):
                self.queue_rows = (self.queue_rows[:off] + rows)[:QUEUE_ROWS]
                self.publish()
        elif ev in ("modelReset", "modelMeta", "modelRows") and j.get("id") != "queue":
            if self.browser.model_event(ev, j) or j.get("id") in ("albums", "artists", "library:tracks"):
                self.browser.publish()
            if ev == "modelRows" and j.get("id") == "albums":
                self.library_rows(j.get("rows") or [])
            elif ev == "modelMeta" and j.get("id") == "albums":
                self.library_refetch()
        elif ev == "searchResult":
            if not self.browser.search_result(j.get("id"), j.get("results") or {}):
                self.search_result(j.get("id"), j.get("results") or {})
        elif ev == "message" and j.get("text"):
            log("info", j["text"])

    def send(self, obj):
        """One message to loomd; False (and a warning) when it is not connected."""
        with self.wlock:
            if self.sock is not None:
                try:
                    self.sock.sendall((json.dumps(obj) + "\n").encode())
                    return True
                except OSError:
                    pass
        log("warn", "loomd is not connected; dropped %s" % (obj.get("method") or obj.get("cmd")))
        return False

    def call(self, method, args=None):
        return self.send({"cmd": "call", "method": method, "args": args or {}})

    def connect_loop(self):
        while True:
            try:
                s = socket.socket(socket.AF_UNIX)
                s.connect(SOCK)
                self.sock = s
                s.sendall(b'{"v":1,"cmd":"hello","client":"noctalia-loom","role":"bridge","subscribe":"full"}\n')
                emit({"type": "hello"})
                buf = b""
                while True:
                    d = s.recv(1 << 20)
                    if not d:
                        break
                    buf += d
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        if line:
                            try:
                                self.event(json.loads(line))
                            except json.JSONDecodeError:
                                pass
            except OSError:
                pass
            self.sock = None
            self.last.clear()
            self.fail_pending("loomd went away")
            emit({"type": "status", "state": "searching", "coreName": "", "message": "Waiting for loomd (systemctl --user status loomd)", "host": "", "httpPort": 0})
            time.sleep(3)

    # ---- requests answered later: search, library ------------------------------------------------------------------------
    def item(self, kind, r):
        """A search or library row for the plugin. `key` carries the row's oid: play_item hands it back to playSelection."""
        key = r.get("image") or ""
        return {"kind": r.get("kind") or kind, "key": str(r.get("oid") or ""), "title": r.get("title") or r.get("name") or "",
                "subtitle": r.get("subtitle") or r.get("artist") or "", "imageKey": key, "artUrl": self.art(key, 128),
                "length": r.get("length", 0)}

    def launcher_item(self, kind, r):
        """A search row for the launcher: play_item's fields, plus the Browse page an album, artist or playlist opens."""
        it = self.item(kind, r)
        row = self.browser.row(r, kind) or {}
        if row.get("open"):
            it["open"] = row["open"]
        return it

    def reply(self, rid, data=None, error=None):
        if error is None:
            emit({"type": "reply", "id": rid, "ok": True, "data": data})
        else:
            emit({"type": "reply", "id": rid, "ok": False, "error": error})

    def expire(self, kind, key):
        """The timer of one pending request: answer it with an error unless loomd already did."""
        with self.plock:
            if kind == "search":
                p = self.pending_search.pop(key, None)
            else:
                p = next((x for x in self.pending_library if x[0] == key), None)
                if p:
                    self.pending_library.remove(p)
        if p:
            self.reply(p[0] if kind == "search" else key, error="loomd did not answer in %d s" % TIMEOUT)

    def fail_pending(self, why):
        with self.plock:
            searches, self.pending_search = self.pending_search, {}
            libs, self.pending_library = self.pending_library, []
        for rid, _ in searches.values():
            self.reply(rid, error=why)
        for rid, _ in libs:
            self.reply(rid, error=why)

    def search(self, m):
        ours = "noctalia-loom:%d" % next(self.ids)
        limit = int(m.get("limit") or 8)
        with self.plock:
            self.pending_search[ours] = (m.get("id"), limit)
        later(TIMEOUT, self.expire, "search", ours)
        if not self.send({"cmd": "search", "query": str(m.get("query", "")), "id": ours}):
            self.expire("search", ours)

    def search_result(self, ours, results):
        with self.plock:
            p = self.pending_search.pop(ours, None)
        if not p:
            return
        rid, limit = p
        if results.get("state") in ("timeout", "error") and not any(results.get(k) for k in ("albums", "artists", "tracks", "playlists")):
            self.reply(rid, error="Roon search %s" % results.get("state"))
            return
        groups = [("Albums", "album", "albums"), ("Artists", "artist", "artists"), ("Tracks", "track", "tracks"),
                  ("Playlists", "playlist", "playlists")]
        data = {"groups": [{"category": c, "items": [self.launcher_item(k, r) for r in rows[:limit]]}
                           for c, k, f in groups if (rows := results.get(f) or [])]}
        self.reply(rid, data)

    def library(self, m):
        rid = m.get("id")
        limit = int(m.get("limit") or 40)
        with self.plock:
            self.pending_library.append((rid, limit))
        later(TIMEOUT, self.expire, "library", rid)
        if not self.send({"cmd": "fetchRows", "id": "albums", "start": 0, "count": limit}):
            self.expire("library", rid)

    def library_rows(self, rows):
        with self.plock:
            waiting, self.pending_library = self.pending_library, []
        for rid, limit in waiting:
            self.reply(rid, {"groups": [{"category": "Albums", "items": [self.item("album", r) for r in rows[:limit] if r]}]})

    def library_refetch(self):
        """The albums model (re)loaded while a request waited on rows it did not have yet: ask again."""
        with self.plock:
            limit = max((lim for _, lim in self.pending_library), default=0)
        if limit:
            self.send({"cmd": "fetchRows", "id": "albums", "start": 0, "count": limit})

    # ---- plugin -> loomd -------------------------------------------------------------------------------------------------
    def zone_by_id(self, zid):
        for z in self.props.get("zones") or []:
            if z.get("id") == zid:
                return z
        return None

    def cur(self):
        return self.zone_by_id(self.props.get("currentZoneId")) or {}

    def output(self, oid):
        for o in self.cur().get("outputs") or []:
            if o.get("id") == oid:
                return o
        return None

    def play_item(self, m):
        how = {"play_now": "now", "add_next": "next", "queue": "queue", "shuffle": "shuffle", "start_radio": "radio"}.get(m.get("mode"), "now")
        oid = str(m.get("key", ""))
        ok = bool(oid) and self.call("playSelection", {"kind": m.get("kind", "track"), "oids": [oid], "how": how})
        if m.get("id") is not None:
            self.reply(m["id"], {"ok": True}) if ok else self.reply(m["id"], error="nothing to play")

    def command(self, m):
        t = m.get("type")
        if t == "select_zone" and m.get("zoneId"):
            self.send({"cmd": "setProp", "name": "currentZoneId", "value": m["zoneId"]})
        elif t == "control":
            a = m.get("action")
            if a in ("play", "pause"):
                if (self.cur().get("state") == "playing") != (a == "play"):
                    self.call("playpause")
            elif a in ("playpause", "next", "previous", "stop"):
                # With a zoneId, that zone (the Zones tab's per-zone play / pause); else the selected one.
                self.call(a, {"zone": m["zoneId"]} if m.get("zoneId") else None)
        elif t == "seek":
            s = float(m.get("seconds") or 0)
            if m.get("how") == "relative":
                length = ((self.cur().get("nowPlaying") or {}).get("length")) or 0
                s = (self.last_pos or 0) + s
                s = max(0.0, min(s, float(length))) if length else max(0.0, s)
            self.call("seek", {"seconds": round(s)})
        elif t == "volume":
            out = self.output(m.get("outputId"))
            if not out or not out.get("hasVolume"):
                return
            v = float(m.get("value") or 0)
            if m.get("how") == "absolute":
                lo, hi = out.get("min"), out.get("max")
                if lo is not None and hi is not None and hi > lo:
                    v = max(float(lo), min(float(hi), v))
                self.call("volume", {"output": out["id"], "value": v})
            elif v:
                # Roon's own +/- button: the output's step, the soft limit, and a press unmutes.
                self.call("volumeStep", {"output": out["id"], "dir": "up" if v > 0 else "down", "limit": "softlimit"})
        elif t == "mute":
            out = self.output(m.get("outputId"))
            if out and out.get("hasVolume"):
                want = {"mute": True, "unmute": False}.get(m.get("how"), not out.get("muted"))
                if bool(out.get("muted")) != want:
                    self.call("mute", {"output": out["id"]})  # loomd toggles
        elif t == "settings":
            z = self.cur()
            if "shuffle" in m:
                self.call("shuffle", {"on": bool(m["shuffle"])})
            if "loop" in m:
                mode = m["loop"]
                if mode == "next":
                    mode = {"disabled": "loop", "loop": "loop_one"}.get(z.get("loop") or "disabled", "disabled")
                self.call("loop", {"mode": mode})
            if "autoRadio" in m:
                self.call("radio", {"on": bool(m["autoRadio"])})
        elif t == "transfer":
            if m.get("toZoneId"):
                self.call("transfer", {"to": m["toZoneId"]})
        elif t == "play_from_here":
            if m.get("queueItemId") is not None:
                self.call("queueFrom", {"id": str(m["queueItemId"])})
        elif t == "mpris":
            # loomd's own MPRIS player (org.mpris.MediaPlayer2.loom), a loomd-wide setting the Loom apps share.
            want = bool(m.get("enabled"))
            if bool((self.props.get("mprisStatus") or {}).get("enabled")) != want:
                self.call("setMprisEnabled", {"enabled": want})
        elif t == "queue_clear":
            self.call("clearQueueAuto")  # Roon's "Clear upcoming" / "Clear all" (queueInfo.clearLabel says which)
        elif t == "zone_icon" and m.get("zoneId") and m.get("key"):
            # zoneIcon acts on loomd's selected zone: select the zone, set its icon, and put the selection back, all in order on this socket.
            prev = self.props.get("currentZoneId")
            if m["zoneId"] != prev:
                self.send({"cmd": "setProp", "name": "currentZoneId", "value": m["zoneId"]})
            self.call("zoneIcon", {"key": m["key"]})
            if prev and m["zoneId"] != prev:
                self.send({"cmd": "setProp", "name": "currentZoneId", "value": prev})
        elif t == "queue_subscribe":
            self.queue_wanted = True
            self.publish_queue()
        elif t == "queue_unsubscribe":
            self.queue_wanted = False
        elif t == "search":
            self.search(m)
        elif t == "library":
            self.library(m)
        elif t == "browse":
            self.browser.open(m)
        elif t == "browse_more":
            self.browser.more(m)
        elif t == "browse_play":
            self.browser.play(m)
        elif t == "play_item":
            self.play_item(m)
        elif t == "open":
            self.send({"cmd": "open", "raise": True, "page": "nowplaying"})
        elif t == "shutdown":
            os._exit(0)
        elif m.get("id") is not None:
            self.reply(m["id"], error="not supported by the loomd bridge")


def main():
    b = Bridge()
    threading.Thread(target=b.connect_loop, daemon=True).start()
    for line in sys.stdin:
        try:
            m = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(m, dict):
            b.command(m)


main()
