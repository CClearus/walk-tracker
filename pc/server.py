"""Walk Tracker PC server.

Receives walks and live updates from the watch, relays pause/stop from the website,
and serves the web app in ../docs.

Run:  python pc/server.py     then open http://localhost:8765
      python pc/server.py --lan   (also reachable from other devices on your Wi-Fi)
For a phone or the real watch use HTTPS: run tunnel.bat (cloudflared) and use the URL it prints.
No packages to install, only the Python standard library.
"""
import json
import os
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8765
HERE = os.path.dirname(os.path.abspath(__file__))
WEB_DIR = os.path.join(os.path.dirname(HERE), "docs")  # the web app (also what GitHub Pages publishes)
WALKS_DIR = os.path.join(HERE, "walks")
MAX_BODY = 512 * 1024
os.makedirs(WALKS_DIR, exist_ok=True)

pending = {}  # walk id -> {seq: [lat, lon, lat, lon, ...]}

# The walk being recorded right now (in memory only; the saved walk replaces it at STOP).
live_lock = threading.Lock()
live = {"session": None, "watch": None, "start_at": 0.0}  # watch = last "I'm here"; start_at = web pressed ▶
SPEED_WINDOW = 15  # seconds of history used for "current speed"
MAX_TRAIL = 3000
WATCH_STATES = ["idle", "walking", "paused", "sending", "saved", "failed"]


def watch_seen(body: dict, state: str) -> None:
    live["watch"] = {"seen": time.time(), "gps": int(body.get("gps") or 0),
                     "bat": body.get("bat"), "state": state}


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
            "watch": None if w is None else {"age": round(time.time() - w["seen"], 1), "gps": w["gps"],
                                             "bat": w["bat"], "state": w["state"]},
            "pendingStart": bool(live["start_at"]) and time.time() - live["start_at"] < 30,
        }
        s = live["session"]
        if s is None:
            return presence
        out = {k: v for k, v in s.items() if k not in ("hist", "cmd")}
        out["pendingCmd"] = s.get("cmd")
        out["age"] = round(time.time() - s["updated"], 1)  # seconds since the watch last reported
        out.update(presence)
        return out


def end_live(walk_id: int) -> None:
    with live_lock:
        s = live["session"]
        if s is not None and s["id"] == walk_id:
            s["active"] = False


def walk_path(walk_id: int) -> str:
    return os.path.join(WALKS_DIR, f"{walk_id}.json")


def save_walk(body: dict, chunks: dict) -> dict:
    total = int(body["total"])
    flat = [v for s in range(total) for v in chunks.get(s, [])]
    points = [[flat[i] / 1e5, flat[i + 1] / 1e5] for i in range(0, len(flat) - 1, 2)]
    walk = {
        "id": int(body["id"]),
        "start": int(body.get("start", 0)),
        "duration": int(body.get("dur", 0)),
        "distance": int(body.get("dist", 0)),
        "points": points,
        "received": int(time.time()),
    }
    with open(walk_path(walk["id"]), "w", encoding="utf-8") as f:
        json.dump(walk, f)
    end_live(walk["id"])
    return walk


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
        self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Key")

    def do_OPTIONS(self):  # CORS preflight
        self.send_response(204)
        self._cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        self.path = self.path.split("?", 1)[0]  # ignore ?demo=1 etc.
        pages = {"/": "index.html", "/index.html": "index.html", "/preview": "preview.html", "/preview.html": "preview.html"}
        if self.path in pages:
            with open(os.path.join(WEB_DIR, pages[self.path]), "rb") as f:
                return self._send(200, f.read(), "text/html; charset=utf-8")
        if self.path == "/api/live":
            return self._send(200, get_live())
        if self.path == "/api/walks":
            walks = []
            for name in os.listdir(WALKS_DIR):
                if name.endswith(".json"):
                    with open(os.path.join(WALKS_DIR, name), encoding="utf-8") as f:
                        w = json.load(f)
                    w["count"] = len(w.pop("points", []))
                    walks.append(w)
            walks.sort(key=lambda w: w["start"], reverse=True)
            return self._send(200, walks)
        if self.path.startswith("/api/walks/"):
            walk_id = self.path.rsplit("/", 1)[-1]
            if walk_id.isdigit() and os.path.exists(walk_path(int(walk_id))):
                with open(walk_path(int(walk_id)), "rb") as f:
                    return self._send(200, f.read())
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if self.path not in ("/api/walk", "/api/live", "/api/control", "/api/hello"):
            return self._send(404, {"error": "not found"})
        length = int(self.headers.get("Content-Length", 0))
        if length <= 0 or length > MAX_BODY:
            return self._send(413, {"error": "bad size"})
        if self.path == "/api/hello":
            try:
                cmd = hello(json.loads(self.rfile.read(length)))
            except (ValueError, TypeError, AttributeError):
                return self._send(400, {"error": "bad json"})
            if cmd:
                print("sent 'start' to the watch")
            return self._send(200, {"ok": True, "cmd": cmd} if cmd else {"ok": True})
        if self.path == "/api/live":
            try:
                cmd = update_live(json.loads(self.rfile.read(length)))
            except (ValueError, KeyError, TypeError):
                return self._send(400, {"error": "bad json"})
            if cmd:
                print(f"sent '{cmd}' to the watch")
            return self._send(200, {"ok": True, "cmd": cmd} if cmd else {"ok": True})
        if self.path == "/api/control":  # website pause / resume / stop buttons
            try:
                cmd = str(json.loads(self.rfile.read(length)).get("cmd"))
            except (ValueError, AttributeError):
                return self._send(400, {"error": "bad json"})
            ok = queue_command(cmd)
            return self._send(200 if ok else 409, {"ok": ok})
        try:
            body = json.loads(self.rfile.read(length))
            walk_id, seq, total = int(body["id"]), int(body["seq"]), int(body["total"])
            pts = [int(v) for v in body.get("pts", [])]
        except (ValueError, KeyError, TypeError):
            return self._send(400, {"error": "bad json"})

        chunks = pending.setdefault(walk_id, {})
        chunks[seq] = pts  # re-sent chunks (watch RETRY) simply overwrite
        print(f"walk {walk_id}: chunk {seq + 1}/{total} ({len(pts) // 2} points)")
        if all(s in chunks for s in range(total)):
            walk = save_walk(body, pending.pop(walk_id))
            print(f"walk {walk_id} saved: {walk['distance']} m, {walk['duration']} s, {len(walk['points'])} points")
        self._send(200, {"ok": True})

    def do_DELETE(self):
        walk_id = self.path.rsplit("/", 1)[-1]
        if self.path.startswith("/api/walks/") and walk_id.isdigit() and os.path.exists(walk_path(int(walk_id))):
            os.remove(walk_path(int(walk_id)))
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
