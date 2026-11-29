"""Walk Tracker / RUNO PC server.

Receives walks and live updates from the watch, relays pause/stop from the website,
keeps RUNO accounts, and serves the web app in ../docs. Same API as the cloud relay (cloud/src/index.js),
except that the watch needs no key here and any key links the watch.

Run:  python pc/server.py     then open http://localhost:8765
      python pc/server.py --lan   (also reachable from other devices on your Wi-Fi)
For a phone or the real watch use HTTPS: run tunnel.bat (cloudflared) and use the URL it prints.
No packages to install, only the Python standard library.
"""
import datetime
import hashlib
import hmac
import json
import os
import re
import secrets
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8765
HERE = os.path.dirname(os.path.abspath(__file__))
WEB_DIR = os.path.join(os.path.dirname(HERE), "docs")  # the web app (also what GitHub Pages publishes)
WALKS_DIR = os.path.join(HERE, "walks")                 # walks/<account id>/<phone|garmin>-<id>.json
ACCOUNTS = os.path.join(WALKS_DIR, "accounts.json")     # git-ignored with the walks
MAX_BODY = 1024 * 1024
MAX_POINTS = 20000
SESSION_DAYS = 60
PBKDF2_ITER = 100000
EMAIL_RE = re.compile(r"^[^\s@]+@[^\s@]+\.[^\s@]+$")
os.makedirs(WALKS_DIR, exist_ok=True)

pending = {}  # walk id -> {seq: [lat, lon, lat, lon, ...]}

# The walk being recorded right now (in memory only; the saved walk replaces it at STOP).
live_lock = threading.Lock()
live = {"session": None, "watch": None, "start_at": 0.0}  # watch = last "I'm here"; start_at = web pressed ▶
SPEED_WINDOW = 15  # seconds of history used for "current speed"
MAX_TRAIL = 3000
WATCH_STATES = ["idle", "walking", "paused", "sending", "saved", "failed"]


# ---- accounts ------------------------------------------------------------------------------------
acc_lock = threading.Lock()


def load_accounts() -> dict:
    try:
        with open(ACCOUNTS, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"users": {}, "sessions": {}, "owner": None}


def save_accounts(a: dict) -> None:
    tmp = ACCOUNTS + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(a, f)
    os.replace(tmp, ACCOUNTS)


def hash_password(password: str, salt: str) -> str:
    return hashlib.pbkdf2_hmac("sha256", password.encode(), salt.encode(), PBKDF2_ITER).hex()


def new_session(a: dict, user: dict) -> dict:
    token = secrets.token_hex(32)
    a["sessions"][hashlib.sha256(token.encode()).hexdigest()] = {
        "uid": user["id"], "email": user["email"], "exp": time.time() + SESSION_DAYS * 86400}
    save_accounts(a)
    return {"token": token, "email": user["email"]}


def signup(body: dict):
    email = str(body.get("email") or "").strip().lower()
    password = str(body.get("password") or "")
    if not EMAIL_RE.match(email) or len(email) > 200:
        return 400, {"error": "bad email"}
    if not 8 <= len(password) <= 200:
        return 400, {"error": "weak password"}
    with acc_lock:
        a = load_accounts()
        if email in a["users"]:
            return 409, {"error": "email taken"}
        salt = secrets.token_hex(16)
        user = {"id": secrets.token_hex(8), "email": email, "salt": salt,
                "hash": hash_password(password, salt), "created": int(time.time() * 1000)}
        a["users"][email] = user
        return 200, new_session(a, user)


def login(body: dict):
    email = str(body.get("email") or "").strip().lower()
    password = str(body.get("password") or "")
    with acc_lock:
        a = load_accounts()
        user = a["users"].get(email)
        h = hash_password(password, user["salt"] if user else "no-such-user")
        if not user or not hmac.compare_digest(h, user["hash"]):
            return 401, {"error": "wrong email or password"}
        return 200, new_session(a, user)


def session_of(token: str):
    if not token:
        return None
    k = hashlib.sha256(token.encode()).hexdigest()
    with acc_lock:
        a = load_accounts()
        s = a["sessions"].get(k)
        if s and s["exp"] < time.time():
            del a["sessions"][k]
            save_accounts(a)
            return None
        return s


def logout(token: str) -> None:
    with acc_lock:
        a = load_accounts()
        if a["sessions"].pop(hashlib.sha256(token.encode()).hexdigest(), None):
            save_accounts(a)


def owner() -> str:
    return load_accounts().get("owner")


def link_watch(uid: str) -> None:
    with acc_lock:
        a = load_accounts()
        first = not a.get("owner")
        a["owner"] = uid
        save_accounts(a)
    if first:  # walks saved before accounts existed (walks/<id>.json) move into the first linked account
        os.makedirs(user_dir(uid), exist_ok=True)
        for name in os.listdir(WALKS_DIR):
            if re.fullmatch(r"\d+\.json", name):
                os.replace(os.path.join(WALKS_DIR, name), os.path.join(user_dir(uid), "garmin-" + name))


def user_dir(uid: str) -> str:
    return os.path.join(WALKS_DIR, re.sub(r"[^0-9a-f]", "", uid))


# ---- watch ---------------------------------------------------------------------------------------
def watch_seen(body: dict, state: str) -> None:
    live["watch"] = {"seen": time.time(), "gps": int(body.get("gps") or 0),
                     "bat": body.get("bat"), "hr": body.get("hr"), "steps": body.get("steps"), "state": state}


def hello(body: dict):
    """The watch app is open (not walking). Returns "start" if the website pressed ▶ in Garmin mode."""
    s = int(body.get("state") or 0)
    with live_lock:
        watch_seen(body, WATCH_STATES[s] if 0 <= s < len(WATCH_STATES) else "idle")
        start = live["start_at"] and time.time() - live["start_at"] < 30
        live["start_at"] = 0.0
        return "start" if start else None


def update_live(body: dict):
    """Stores a live update; returns a pending website command (pause/resume/stop) for the watch."""
    wid, t, dist = int(body["id"]), int(body.get("t", 0)), int(body.get("dist", 0))
    paused = bool(body.get("paused"))
    with live_lock:
        watch_seen(body, "paused" if paused else "walking")
        live["start_at"] = 0.0
        s = live["session"]
        if s is None or s["id"] != wid:
            s = live["session"] = {"id": wid, "start": wid, "trail": [], "hist": [], "active": True}
        if body.get("lat") is not None and body.get("lon") is not None:
            p = [int(body["lat"]) / 1e5, int(body["lon"]) / 1e5]
            if not s["trail"] or s["trail"][-1] != p:
                s["trail"].append(p)
                if len(s["trail"]) > MAX_TRAIL:
                    s["trail"] = s["trail"][::2]
        hist = s["hist"]
        hist.append((t, dist))
        while len(hist) > 2 and (t - hist[1][0] >= SPEED_WINDOW or len(hist) > 50):
            hist.pop(0)  # (the length cap matters while paused, when t stops advancing)
        t0, d0 = hist[0]
        s.update(
            t=t,
            dist=dist,
            speed=0.0 if paused else ((dist - d0) / (t - t0) if t > t0 else 0.0),  # m/s over ~15 s
            avg=dist / t if t else 0.0,
            gpsSpeed=body.get("spd"),
            hdg=body.get("hdg"),  # watch heading, degrees from north
            hr=body.get("hr"),
            paused=paused,
            updated=time.time(),
            active=True,
        )
        hr = body.get("hr")
        if hr:  # heart-rate samples [elapsed s, bpm] for the summary graph
            hrs = s.setdefault("hrs", [])
            if not hrs or hrs[-1][0] != t:
                hrs.append([t, int(hr)])
            if len(hrs) > 2000:
                s["hrs"] = hrs[::2]
        cmd = s.pop("cmd", None)
        # Drop a command the watch has already carried out (e.g. "pause" when it is paused).
        if (cmd == "pause" and paused) or (cmd == "resume" and not paused):
            cmd = None
        return cmd


def queue_command(cmd: str) -> bool:
    with live_lock:
        s = live["session"]
        if cmd == "start":  # only when no walk is running; delivered with the watch's next hello
            if s is not None and s.get("active") and time.time() - s["updated"] < 60:
                return False
            live["start_at"] = time.time()
            return True
        if s is None or not s.get("active") or cmd not in ("pause", "resume", "stop"):
            return False
        s["cmd"] = cmd
        return True


def get_live() -> dict:
    with live_lock:
        w = live["watch"]
        presence = {
            "linked": True,
            "watch": None if w is None else {"age": round(time.time() - w["seen"], 1), "gps": w["gps"],
                                             "bat": w["bat"], "hr": w.get("hr"), "steps": w.get("steps"), "state": w["state"]},
            "pendingStart": bool(live["start_at"]) and time.time() - live["start_at"] < 30,
        }
        s = live["session"]
        if s is None:
            return presence
        out = {k: v for k, v in s.items() if k not in ("hist", "cmd", "hrs")}
        out["pendingCmd"] = s.get("cmd")
        out["age"] = round(time.time() - s["updated"], 1)  # seconds since the watch last reported
        out.update(presence)
        return out


def end_live(walk_id: int) -> None:
    with live_lock:
        s = live["session"]
        if s is not None and s["id"] == walk_id:
            s["active"] = False


# ---- walks ---------------------------------------------------------------------------------------
def walk_path(uid: str, src: str, walk_id: int) -> str:
    return os.path.join(user_dir(uid), f"{src}-{walk_id}.json")


def write_walk(path: str, walk: dict) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(walk, f)


def save_garmin_walk(body: dict, chunks: dict) -> dict:
    total = int(body["total"])
    flat = [v for s in range(total) for v in chunks.get(s, [])]
    points = [[flat[i] / 1e5, flat[i + 1] / 1e5] for i in range(0, len(flat) - 1, 2)]
    walk = {
        "id": int(body["id"]),
        "source": "garmin",
        "start": int(body.get("start", 0)),
        "duration": int(body.get("dur", 0)),
        "distance": int(body.get("dist", 0)),
        "points": points,
        "received": int(time.time()),
    }
    with live_lock:
        s = live["session"]
        if s is not None and s["id"] == walk["id"] and s.get("hrs"):
            walk["hr"] = s["hrs"]
    uid = owner()  # no linked account yet: kept as walks/<id>.json and moved at link
    write_walk(walk_path(uid, "garmin", walk["id"]) if uid else os.path.join(WALKS_DIR, f"{walk['id']}.json"), walk)
    end_live(walk["id"])
    return walk


def save_phone_walk(uid: str, b: dict):
    try:
        wid = int(b.get("id"))
        points = [[float(p[0]), float(p[1])] for p in (b.get("points") or [])[:MAX_POINTS] if len(p) == 2]
        walk = {"id": wid, "source": "phone", "start": int(b.get("start") or wid), "duration": int(b.get("duration") or 0),
                "distance": int(b.get("distance") or 0), "points": points, "received": int(time.time())}
    except (ValueError, TypeError):
        return 400, {"error": "bad walk"}
    write_walk(walk_path(uid, "phone", wid), walk)
    return 200, {"ok": True}


def list_walks(uid: str) -> list:
    d = user_dir(uid)
    walks = []
    if os.path.isdir(d):
        for name in os.listdir(d):
            if name.endswith(".json"):
                with open(os.path.join(d, name), encoding="utf-8") as f:
                    w = json.load(f)
                w["count"] = len(w.pop("points", []))
                walks.append(w)
    walks.sort(key=lambda w: w["start"], reverse=True)
    return walks


# ---- leaderboard (same rules as the cloud relay: see cloud/src/index.js) -------------------------------
TZ_OFFSET = 7 * 3600  # the leaderboard month is a Thailand month: it resets on the 1st at 00:00 (UTC+7)


def month_start(t: float, plus: int = 0) -> int:
    d = datetime.datetime.fromtimestamp(t + TZ_OFFSET, datetime.timezone.utc)
    m = d.month - 1 + plus
    return int(datetime.datetime(d.year + m // 12, m % 12 + 1, 1, tzinfo=datetime.timezone.utc).timestamp() - TZ_OFFSET)


def clean_text(v, n: int) -> str:
    return " ".join(str(v or "").split())[:n]


def get_profile(uid: str) -> dict:
    return load_accounts().get("profiles", {}).get(uid) or {"name": "", "country": "", "district": "", "club": ""}


def save_profile(uid: str, b: dict):
    country = str(b.get("country") or "")
    prof = {"name": clean_text(b.get("name"), 24),
            "country": country.upper() if re.fullmatch(r"[A-Za-z]{2}", country) else "",
            "district": clean_text(b.get("district"), 40), "club": clean_text(b.get("club"), 40)}
    if not prof["name"]:
        return 400, {"error": "name required"}
    with acc_lock:
        a = load_accounts()
        a.setdefault("profiles", {})[uid] = prof
        save_accounts(a)
    return 200, prof


def leaderboard(uid: str, scope: str, email: str):
    scope = scope if scope in ("world", "country", "district", "club") else "world"
    a = load_accounts()
    profs = a.get("profiles", {})
    me = profs.get(uid) or {}
    listed = bool(me.get("name"))
    if scope != "world" and not listed:
        return {"scope": scope, "needs": "profile", "rows": []}
    if scope != "world" and not me.get(scope):
        return {"scope": scope, "needs": scope, "rows": []}
    now = int(time.time())
    since = month_start(now)

    def norm(t):
        return " ".join(str(t or "").lower().split())

    def same(p):
        if not p.get("name"):
            return False
        if scope == "country":
            return p.get("country") == me.get("country")
        if scope == "district":
            return p.get("country") == me.get("country") and norm(p.get("district")) == norm(me.get("district"))
        if scope == "club":
            return norm(p.get("club")) == norm(me.get("club"))
        return True

    def today_metres(u: str) -> int:
        return sum(int(w.get("distance") or 0) for w in list_walks(u) if int(w.get("start") or 0) >= since)

    rows = [{"u": u, "name": p["name"], "m": today_metres(u)} for u, p in profs.items() if same(p)]
    if not any(r["u"] == uid for r in rows):  # you always see yourself, even before you set a name
        rows.append({"u": uid, "name": email.split("@")[0] or "ฉัน", "m": today_metres(uid)})
    rows.sort(key=lambda r: (-r["m"], r["u"]))
    ranked = [{"rank": i + 1, "name": r["name"], "km": r["m"] // 100 / 10, "me": r["u"] == uid, "avatar": None}
              for i, r in enumerate(rows)]
    return {"scope": scope, "label": "" if scope == "world" else me.get(scope), "count": len(ranked), "rows": ranked[:50],
            "me": next((r for r in ranked if r["me"]), None), "listed": listed, "resets": month_start(now, 1)}


# ---- HTTP ----------------------------------------------------------------------------------------
class DualStackServer(ThreadingHTTPServer):
    """Listens on IPv4 and IPv6 at once. Windows resolves "localhost" to IPv6 (::1) first;
    an IPv4-only server makes every such request wait ~2 s for that attempt to fail."""
    address_family = socket.AF_INET6
    daemon_threads = True

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


LOOPBACK = ("127.0.0.1", "::1", "::ffff:127.0.0.1")
ALLOW_LAN = False  # set by --lan


class Handler(BaseHTTPRequestHandler):
    def handle_one_request(self):
        if not ALLOW_LAN and self.client_address[0] not in LOOPBACK:
            self.close_connection = True  # PC-only mode: ignore other devices
            return
        super().handle_one_request()

    def _send(self, code: int, payload, ctype="application/json"):
        data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self._cors()
        self.end_headers()
        self.wfile.write(data)

    def _cors(self):
        # Lets the web app hosted elsewhere (e.g. GitHub Pages) talk to this server through a tunnel.
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Key, Authorization")

    def _token(self) -> str:
        return re.sub(r"^Bearer\s+", "", self.headers.get("Authorization", ""), flags=re.I)

    def _session(self):
        s = session_of(self._token())
        if not s:
            self._send(401, {"error": "login required"})
        return s

    def _split(self):
        path, _, query = self.path.partition("?")
        return path, dict(p.split("=", 1) for p in query.split("&") if "=" in p)

    def do_OPTIONS(self):  # CORS preflight
        self.send_response(204)
        self._cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        path, query = self._split()
        pages = {"/": "index.html", "/index.html": "index.html", "/preview": "preview.html", "/preview.html": "preview.html"}
        if path in pages:
            with open(os.path.join(WEB_DIR, pages[path]), "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        img = re.fullmatch(r"/(img|video)/([a-z0-9/-]+)\.(webp|png|svg|mp4)", path)   # no dots, so no ".." either
        if img:  # mascot images (docs/img)
            p = os.path.join(WEB_DIR, img.group(1), f"{img.group(2)}.{img.group(3)}")
            if os.path.exists(p):
                with open(p, "rb") as f:
                    return self._send(200, f.read(), {"webp": "image/webp", "png": "image/png", "svg": "image/svg+xml", "mp4": "video/mp4"}[img.group(3)])
        if path == "/api/ping":
            return self._send(200, {"app": "walk-tracker", "auth": True})
        if not path.startswith("/api/"):
            return self._send(404, {"error": "not found"})
        s = self._session()
        if not s:
            return
        is_owner = owner() == s["uid"]
        if path == "/api/auth/me":
            return self._send(200, {"email": s["email"], "watch": is_owner})
        if path == "/api/live":
            return self._send(200, get_live() if is_owner else {"watch": None, "linked": False})
        if path == "/api/walks":
            return self._send(200, list_walks(s["uid"]))
        if path == "/api/profile":
            return self._send(200, get_profile(s["uid"]))
        if path == "/api/leaderboard":
            return self._send(200, leaderboard(s["uid"], query.get("scope", ""), s["email"]))
        m = re.fullmatch(r"/api/walks/(\d+)", path)
        if m:
            p = walk_path(s["uid"], "phone" if query.get("src") == "phone" else "garmin", int(m.group(1)))
            if os.path.exists(p):
                with open(p, "rb") as f:
                    return self._send(200, f.read())
        self._send(404, {"error": "not found"})

    def do_POST(self):
        path, _ = self._split()
        length = int(self.headers.get("Content-Length", 0))
        if length < 0 or length > MAX_BODY:
            return self._send(413, {"error": "bad size"})
        try:
            body = json.loads(self.rfile.read(length)) if length else {}
            if not isinstance(body, dict):
                raise ValueError
        except ValueError:
            return self._send(400, {"error": "bad json"})

        # watch (no key on the PC server)
        if path == "/api/hello":
            cmd = hello(body)
            if cmd:
                print("sent 'start' to the watch")
            return self._send(200, {"ok": True, "cmd": cmd} if cmd else {"ok": True})
        if path == "/api/live":
            try:
                cmd = update_live(body)
            except (ValueError, KeyError, TypeError):
                return self._send(400, {"error": "bad json"})
            if cmd:
                print(f"sent '{cmd}' to the watch")
            return self._send(200, {"ok": True, "cmd": cmd} if cmd else {"ok": True})
        if path == "/api/walk":
            try:
                walk_id, seq, total = int(body["id"]), int(body["seq"]), int(body["total"])
                pts = [int(v) for v in body.get("pts", [])]
            except (ValueError, KeyError, TypeError):
                return self._send(400, {"error": "bad json"})
            chunks = pending.setdefault(walk_id, {})
            chunks[seq] = pts  # re-sent chunks (watch RETRY) simply overwrite
            print(f"walk {walk_id}: chunk {seq + 1}/{total} ({len(pts) // 2} points)")
            if all(s in chunks for s in range(total)):
                walk = save_garmin_walk(body, pending.pop(walk_id))
                print(f"walk {walk_id} saved: {walk['distance']} m, {walk['duration']} s, {len(walk['points'])} points")
            return self._send(200, {"ok": True})

        # accounts
        if path == "/api/auth/signup":
            return self._send(*signup(body))
        if path == "/api/auth/login":
            return self._send(*login(body))

        s = self._session()
        if not s:
            return
        if path == "/api/auth/logout":
            logout(self._token())
            return self._send(200, {"ok": True})
        if path == "/api/watch/link":
            link_watch(s["uid"])
            return self._send(200, {"ok": True})
        if path == "/api/walks":
            return self._send(*save_phone_walk(s["uid"], body))
        if path == "/api/profile":
            return self._send(*save_profile(s["uid"], body))
        if path == "/api/control":  # website start / pause / resume / stop buttons
            if owner() != s["uid"]:
                return self._send(403, {"error": "not your watch"})
            ok = queue_command(str(body.get("cmd")))
            return self._send(200 if ok else 409, {"ok": ok})
        self._send(404, {"error": "not found"})

    def do_DELETE(self):
        path, query = self._split()
        m = re.fullmatch(r"/api/walks/(\d+)", path)
        if not m:
            return self._send(404, {"error": "not found"})
        s = self._session()
        if not s:
            return
        p = walk_path(s["uid"], "phone" if query.get("src") == "phone" else "garmin", int(m.group(1)))
        if os.path.exists(p):
            os.remove(p)
            return self._send(200, {"ok": True})
        self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):  # keep the console quiet except for our own prints
        pass


def lan_ip() -> str:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("10.255.255.255", 1))  # no packet is sent; just picks the LAN interface
        return s.getsockname()[0]
    except OSError:
        return "your-pc-ip"
    finally:
        s.close()


if __name__ == "__main__":
    import sys
    ALLOW_LAN = "--lan" in sys.argv  # also reachable from your phone on the same Wi-Fi
    print(f"Walk Tracker server: http://localhost:{PORT}   (Ctrl+C to stop)")
    if ALLOW_LAN:
        print(f"On your phone (same Wi-Fi): http://{lan_ip()}:{PORT}")
    else:
        print("PC only. Start with --lan to open it on your phone.")
    DualStackServer(("::", PORT), Handler).serve_forever()
