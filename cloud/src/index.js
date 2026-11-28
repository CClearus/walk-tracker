/**
 * Walk Tracker / RUNO cloud relay (Cloudflare Worker + one Durable Object).
 * Same API as pc/server.py, so the watch and the web app work with either.
 *
 * Accounts (no key needed):
 *   GET    /api/ping          {app, auth: true}: lets the web app find a server
 *   POST   /api/auth/signup   {email, password} -> {token, email}
 *   POST   /api/auth/login    {email, password} -> {token, email}
 *   POST   /api/auth/logout   (session)
 *   GET    /api/auth/me       (session) -> {email, watch: bool}
 *
 * Web app (header "Authorization: Bearer <token>"):
 *   GET    /api/walks         this account's walks (phone + Garmin), no points
 *   POST   /api/walks         save a phone walk {id, start, duration, distance, points}
 *   GET    /api/walks/:id     one walk with its points        (?src=phone|garmin, default garmin)
 *   DELETE /api/walks/:id     delete a walk                   (?src=phone|garmin)
 *   POST   /api/watch/link    {key}: this account now owns the Garmin watch (needs the watch's secret key)
 *   GET    /api/live          live Garmin walk + watch presence (only for the watch's account)
 *   POST   /api/control       {"cmd": "start"|"pause"|"resume"|"stop"} for the watch (watch's account only)
 *
 * Watch (header X-Key = the secret key, set with `npx wrangler secret put API_KEY`):
 *   POST   /api/hello  /api/live  /api/walk   (see HANDOFF.md)
 */
import { DurableObject } from "cloudflare:workers";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, X-Key, Authorization",
  "Access-Control-Max-Age": "86400",
};
const json = (data, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...CORS } });

const SPEED_WINDOW = 15;               // s of history for "current speed"
const MAX_TRAIL = 3000;
const MAX_BODY = 1024 * 1024;
const MAX_POINTS = 20000;
const SESSION_DAYS = 60;
const PBKDF2_ITER = 100000;            // Workers' maximum; runs inside the Durable Object (30 s CPU limit)
const WATCH_PATHS = new Set(["/api/hello", "/api/walk"]);
const int = v => Math.trunc(Number(v) || 0);
const enc = new TextEncoder();
const hex = buf => [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, "0")).join("");
const randomHex = n => hex(crypto.getRandomValues(new Uint8Array(n)));
const sha256 = async s => hex(await crypto.subtle.digest("SHA-256", enc.encode(s)));
function sameText(a, b) {              // constant-time compare
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
async function hashPassword(password, salt) {
  const k = await crypto.subtle.importKey("raw", enc.encode(password), "PBKDF2", false, ["deriveBits"]);
  return hex(await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt: enc.encode(salt), iterations: PBKDF2_ITER }, k, 256));
}
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export default {
  async fetch(req, env) {
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
    const url = new URL(req.url);
    if (!url.pathname.startsWith("/api/")) return json({ app: "walk-tracker relay", ok: true });
    if (url.pathname === "/api/ping") return json({ app: "walk-tracker", auth: true });
    // The watch proves itself with the secret key. POST /api/live is the watch; GET /api/live is the web app.
    const watch = WATCH_PATHS.has(url.pathname) || (url.pathname === "/api/live" && req.method === "POST");
    if (watch) {
      const key = req.headers.get("X-Key") || url.searchParams.get("key") || "";
      if (!env.API_KEY || !sameText(key, env.API_KEY)) return json({ error: "bad key" }, 401);
    }
    // All data lives in one Durable Object, so live updates and commands always meet in one place.
    return env.RELAY.get(env.RELAY.idFromName("main")).fetch(req);
  },
};

export class Relay extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.env = env;
    this.live = null;
    this.owner = null;        // account id that owns the Garmin watch
    this.pending = new Map(); // walk id -> Map(seq -> points)
    this.watch = null;        // last "I'm here" from the watch app (memory only, no storage writes)
    this.startAt = 0;         // website pressed ▶ in Garmin mode: deliver "start" with the next hello
    this.tries = new Map();   // rate limit: "ip:…" / "mail:…" -> {n, since}
    ctx.blockConcurrencyWhile(async () => {
      this.live = (await ctx.storage.get("live")) || null;
      this.owner = (await ctx.storage.get("owner")) || null;
    });
  }

  async fetch(req) {
    const { pathname: p, searchParams } = new URL(req.url);
    const m = req.method;
    let body = null;
    if (m === "POST") {
      const text = await req.text();
      if (text.length > MAX_BODY) return json({ error: "too big" }, 413);
      try { body = text ? JSON.parse(text) : {}; } catch { return json({ error: "bad json" }, 400); }
      if (!body || typeof body !== "object") return json({ error: "bad json" }, 400);
    }

    // ---- watch (key already checked by the Worker) ----
    if (m === "POST" && p === "/api/hello") {
      this.seen(body, ["idle", "walking", "paused", "sending", "saved", "failed"][int(body.state)] || "idle");
      const start = this.startAt && Date.now() - this.startAt < 30000;
      this.startAt = 0;
      return json(start ? { ok: true, cmd: "start" } : { ok: true });
    }
    if (m === "POST" && p === "/api/live") {
      this.seen(body, int(body.paused) ? "paused" : "walking");
      this.startAt = 0;
      const cmd = await this.updateLive(body);
      return json(cmd ? { ok: true, cmd } : { ok: true });
    }
    if (m === "POST" && p === "/api/walk") return this.walkChunk(body);

    // ---- accounts ----
    const ip = req.headers.get("CF-Connecting-IP") || "?";
    if (m === "POST" && p === "/api/auth/signup") return this.signup(body, ip);
    if (m === "POST" && p === "/api/auth/login") return this.login(body, ip);

    // ---- everything below needs a session ----
    const auth = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const sess = auth ? await this.session(auth) : null;
    if (!sess) return json({ error: "login required" }, 401);
    const uid = sess.uid;
    const isOwner = this.owner === uid;

    if (m === "POST" && p === "/api/auth/logout") {
      await this.ctx.storage.delete("sess:" + await sha256(auth));
      return json({ ok: true });
    }
    if (m === "GET" && p === "/api/auth/me") return json({ email: sess.email, watch: isOwner });

    if (m === "POST" && p === "/api/watch/link") {
      if (!this.env.API_KEY || !sameText(String(body.key || ""), this.env.API_KEY)) return json({ error: "bad key" }, 403);
      await this.linkWatch(uid);
      return json({ ok: true });
    }

    if (m === "GET" && p === "/api/live") return json(isOwner ? this.liveView() : { watch: null, linked: false });
    if (m === "POST" && p === "/api/control") {
      if (!isOwner) return json({ error: "not your watch" }, 403);
      const ok = await this.queue(String(body.cmd));
      return json({ ok }, ok ? 200 : 409);
    }

    if (m === "GET" && p === "/api/walks") {
      const all = await this.ctx.storage.list({ prefix: `u:${uid}:` });
      const out = [];
      for (const w of all.values()) {
        out.push({ id: w.id, source: w.source, start: w.start, duration: w.duration, distance: w.distance, received: w.received, count: w.points.length });
      }
      out.sort((a, b) => b.start - a.start);
      return json(out);
    }
    if (m === "POST" && p === "/api/walks") return this.savePhoneWalk(uid, body);

    const one = p.match(/^\/api\/walks\/(\d+)$/);
    if (one) {
      const src = searchParams.get("src") === "phone" ? "phone" : "garmin";
      const k = `u:${uid}:${src}:${one[1]}`;
      if (m === "GET") {
        const w = await this.ctx.storage.get(k);
        return w ? json(w) : json({ error: "not found" }, 404);
      }
      if (m === "DELETE") return (await this.ctx.storage.delete(k)) ? json({ ok: true }) : json({ error: "not found" }, 404);
    }
    return json({ error: "not found" }, 404);
  }

  // ---- accounts ----
  limited(keys, max, windowMs) {
    const now = Date.now();
    for (const k of keys) {
      const t = this.tries.get(k);
      if (t && now - t.since < windowMs && t.n >= max) return true;
    }
    return false;
  }
  bump(keys, windowMs) {
    const now = Date.now();
    for (const k of keys) {
      const t = this.tries.get(k);
      if (!t || now - t.since >= windowMs) this.tries.set(k, { n: 1, since: now });
      else t.n++;
    }
    if (this.tries.size > 5000) this.tries.clear();
  }

  async signup(b, ip) {
    const email = String(b.email || "").trim().toLowerCase();
    const password = String(b.password || "");
    if (!EMAIL_RE.test(email) || email.length > 200) return json({ error: "bad email" }, 400);
    if (password.length < 8 || password.length > 200) return json({ error: "weak password" }, 400);
    if (this.limited(["signup:" + ip], 10, 3600000)) return json({ error: "too many" }, 429);
    this.bump(["signup:" + ip], 3600000);
    if (await this.ctx.storage.get("user:" + email)) return json({ error: "email taken" }, 409);
    const salt = randomHex(16);
    const user = { id: randomHex(8), email, salt, hash: await hashPassword(password, salt), created: Date.now() };
    await this.ctx.storage.put("user:" + email, user);
    return json(await this.newSession(user));
  }

  async login(b, ip) {
    const email = String(b.email || "").trim().toLowerCase();
    const password = String(b.password || "");
    const keys = ["ip:" + ip, "mail:" + email];
    if (this.limited(keys, 10, 900000)) return json({ error: "too many" }, 429);
    const user = await this.ctx.storage.get("user:" + email);
    // Hash even for an unknown email so both cases take the same time.
    const hash = await hashPassword(password, user ? user.salt : "no-such-user");
    if (!user || !sameText(hash, user.hash)) {
      this.bump(keys, 900000);
      return json({ error: "wrong email or password" }, 401);
    }
    this.tries.delete("mail:" + email);
    return json(await this.newSession(user));
  }

  async newSession(user) {
    const token = randomHex(32);
    // Only the token's hash is stored, so a storage leak can't be replayed as a login.
    await this.ctx.storage.put("sess:" + await sha256(token), { uid: user.id, email: user.email, exp: Date.now() + SESSION_DAYS * 864e5 });
    return { token, email: user.email };
  }

  async session(token) {
    const k = "sess:" + await sha256(token);
    const s = await this.ctx.storage.get(k);
    if (!s) return null;
    if (s.exp < Date.now()) { await this.ctx.storage.delete(k); return null; }
    return s;
  }

  async linkWatch(uid) {
    const first = !this.owner;
    this.owner = uid;
    await this.ctx.storage.put("owner", uid);
    if (!first) return;
    // Garmin walks saved before accounts existed move into the first linked account.
    const old = await this.ctx.storage.list({ prefix: "walk:" });
    for (const [k, w] of old) {
      await this.ctx.storage.put(`u:${uid}:garmin:${w.id}`, { ...w, source: "garmin" });
      await this.ctx.storage.delete(k);
    }
  }

  async savePhoneWalk(uid, b) {
    const id = int(b.id);
    const points = (Array.isArray(b.points) ? b.points : []).slice(0, MAX_POINTS)
      .filter(p => Array.isArray(p) && p.length === 2).map(([a, o]) => [Number(a) || 0, Number(o) || 0]);
    if (!id) return json({ error: "bad walk" }, 400);
    const walk = { id, source: "phone", start: int(b.start) || id, duration: int(b.duration), distance: int(b.distance), points, received: Math.floor(Date.now() / 1000) };
    await this.ctx.storage.put(`u:${uid}:phone:${id}`, walk);
    return json({ ok: true });
  }

  // ---- live walk ----
  async updateLive(b) {
    const id = int(b.id), t = int(b.t), dist = int(b.dist), paused = !!int(b.paused);
    let s = this.live;
    if (!s || s.id !== id) s = this.live = { id, start: id, trail: [], hist: [], active: true };
    if (b.lat != null && b.lon != null) {
      const pt = [int(b.lat) / 1e5, int(b.lon) / 1e5];
      const last = s.trail[s.trail.length - 1];
      if (!last || last[0] !== pt[0] || last[1] !== pt[1]) {
        s.trail.push(pt);
        if (s.trail.length > MAX_TRAIL) s.trail = s.trail.filter((_, i) => i % 2 === 0);
      }
    }
    s.hist.push([t, dist]);
    while (s.hist.length > 2 && (t - s.hist[1][0] >= SPEED_WINDOW || s.hist.length > 50)) s.hist.shift();
    const [t0, d0] = s.hist[0];
    Object.assign(s, {
      t, dist, paused, active: true, updated: Date.now(),
      speed: paused ? 0 : t > t0 ? (dist - d0) / (t - t0) : 0,
      avg: t ? dist / t : 0,
      gpsSpeed: b.spd ?? null,
      hdg: b.hdg ?? null,
      hr: b.hr ?? null,
    });
    // heart-rate samples [elapsed s, bpm] for the summary graph (halved when long, like the trail)
    if (b.hr != null && int(b.hr) > 0) {
      s.hrs = s.hrs || [];
      const lastH = s.hrs[s.hrs.length - 1];
      if (!lastH || lastH[0] !== t) s.hrs.push([t, int(b.hr)]);
      if (s.hrs.length > 2000) s.hrs = s.hrs.filter((_, i) => i % 2 === 0);
    }
    let cmd = s.cmd || null;
    delete s.cmd;
    if ((cmd === "pause" && paused) || (cmd === "resume" && !paused)) cmd = null;
    await this.ctx.storage.put("live", s);
    return cmd;
  }

  seen(b, state) {
    this.watch = { seen: Date.now(), gps: int(b.gps), bat: b.bat == null ? null : int(b.bat), hr: b.hr == null ? null : int(b.hr), state };
  }

  liveView() {
    const w = this.watch;
    const presence = {
      linked: true,
      watch: w ? { age: Math.round((Date.now() - w.seen) / 100) / 10, gps: w.gps, bat: w.bat, hr: w.hr, state: w.state } : null,
      pendingStart: !!this.startAt && Date.now() - this.startAt < 30000,
    };
    const s = this.live;
    if (!s) return presence;
    const { hist, cmd, hrs, ...out } = s;                    // heart-rate history goes with the saved walk, not every poll
    out.pendingCmd = cmd || null;
    out.age = Math.round((Date.now() - s.updated) / 100) / 10; // s since the watch last reported
    return { ...out, ...presence };
  }

  async queue(cmd) {
    const s = this.live;
    if (cmd === "start") {                                     // only when no walk is running
      if (s && s.active && Date.now() - s.updated < 60000) return false;
      this.startAt = Date.now();
      return true;
    }
    if (!s || !s.active || !["pause", "resume", "stop"].includes(cmd)) return false;
    s.cmd = cmd;
    await this.ctx.storage.put("live", s);
    return true;
  }

  // ---- finished Garmin walk, in chunks ----
  async walkChunk(b) {
    const id = int(b.id), seq = int(b.seq), total = Math.max(1, int(b.total));
    const pts = Array.isArray(b.pts) ? b.pts.map(int) : [];
    if (!this.pending.has(id)) this.pending.set(id, new Map());
    const chunks = this.pending.get(id);
    chunks.set(seq, pts); // a re-sent chunk (watch RETRY) simply overwrites
    let done = true;
    for (let i = 0; i < total; i++) if (!chunks.has(i)) done = false;
    if (done) {
      const flat = [];
      for (let i = 0; i < total; i++) flat.push(...chunks.get(i));
      const points = [];
      for (let i = 0; i + 1 < flat.length; i += 2) points.push([flat[i] / 1e5, flat[i + 1] / 1e5]);
      const walk = { id, source: "garmin", start: int(b.start), duration: int(b.dur), distance: int(b.dist), points, received: Math.floor(Date.now() / 1000) };
      if (this.live && this.live.id === id && this.live.hrs && this.live.hrs.length) walk.hr = this.live.hrs;
      // Into the watch owner's account; before any account links the watch, kept aside (moved at link).
      await this.ctx.storage.put(this.owner ? `u:${this.owner}:garmin:${id}` : "walk:" + id, walk);
      this.pending.delete(id);
      if (this.live && this.live.id === id) {
        this.live.active = false;
        await this.ctx.storage.put("live", this.live);
      }
    }
    return json({ ok: true });
  }
}
