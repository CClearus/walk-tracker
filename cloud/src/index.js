/**
 * Walk Tracker cloud relay (Cloudflare Worker + one Durable Object).
 * Same API as pc/server.py, so the watch and the web app work with either:
 *
 *   POST   /api/hello     watch: "I'm here" every 4 s while the app is open -> reply may carry {"cmd": "start"}
 *   POST   /api/live      watch: live update every 3 s  -> reply may carry {"cmd": "pause"|"resume"|"stop"}
 *   POST   /api/walk      watch: finished walk, in chunks of up to 100 points
 *   POST   /api/control   web:   {"cmd": "start"|"pause"|"resume"|"stop"} for the watch
 *   GET    /api/live      web:   current live walk (if any) + "watch": {age, gps, bat, state} presence
 *   GET    /api/walks     web:   list of saved walks
 *   GET    /api/walks/:id web:   one walk with its points
 *   DELETE /api/walks/:id web:   delete a walk
 *
 * Every /api request needs the secret key (header X-Key, or ?key=) set with:
 *   npx wrangler secret put API_KEY
 * because walks are your location history.
 */
import { DurableObject } from "cloudflare:workers";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, X-Key",
  "Access-Control-Max-Age": "86400",
};
const json = (data, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store", ...CORS } });

const SPEED_WINDOW = 15; // s of history for "current speed"
const MAX_TRAIL = 3000;
const int = v => Math.trunc(Number(v) || 0);

export default {
  async fetch(req, env) {
    if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
    const url = new URL(req.url);
    if (!url.pathname.startsWith("/api/")) return json({ app: "walk-tracker relay", ok: true });
    const key = req.headers.get("X-Key") || url.searchParams.get("key") || "";
    if (!env.API_KEY || key !== env.API_KEY) return json({ error: "bad key" }, 401);
    // All data lives in one Durable Object, so live updates and commands always meet in one place.
    return env.RELAY.get(env.RELAY.idFromName("main")).fetch(req);
  },
};

export class Relay extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.live = null;
    this.pending = new Map(); // walk id -> Map(seq -> points)
    this.watch = null;        // last "I'm here" from the watch app (memory only, no storage writes)
    this.startAt = 0;         // website pressed ▶ in Garmin mode: deliver "start" with the next hello
    ctx.blockConcurrencyWhile(async () => {
      this.live = (await ctx.storage.get("live")) || null;
    });
  }

  async fetch(req) {
    const { pathname: p } = new URL(req.url);
    const m = req.method;

    if (m === "GET" && p === "/api/live") return json(this.liveView());

    if (m === "GET" && p === "/api/walks") {
      const all = await this.ctx.storage.list({ prefix: "walk:" });
      const out = [];
      for (const w of all.values()) {
        out.push({ id: w.id, start: w.start, duration: w.duration, distance: w.distance, received: w.received, count: w.points.length });
      }
      out.sort((a, b) => b.start - a.start);
      return json(out);
    }

    const one = p.match(/^\/api\/walks\/(\d+)$/);
    if (one && m === "GET") {
      const w = await this.ctx.storage.get("walk:" + one[1]);
      return w ? json(w) : json({ error: "not found" }, 404);
    }
    if (one && m === "DELETE") {
      return (await this.ctx.storage.delete("walk:" + one[1])) ? json({ ok: true }) : json({ error: "not found" }, 404);
    }

    if (m === "POST") {
      let body;
      try { body = await req.json(); } catch { return json({ error: "bad json" }, 400); }
      if (!body || typeof body !== "object") return json({ error: "bad json" }, 400);
      if (p === "/api/hello") {
        this.seen(body, ["idle", "walking", "paused", "sending", "saved", "failed"][int(body.state)] || "idle");
        const start = this.startAt && Date.now() - this.startAt < 30000;
        this.startAt = 0;
        return json(start ? { ok: true, cmd: "start" } : { ok: true });
      }
      if (p === "/api/live") {
        this.seen(body, int(body.paused) ? "paused" : "walking");
        this.startAt = 0;
        const cmd = await this.updateLive(body);
        return json(cmd ? { ok: true, cmd } : { ok: true });
      }
      if (p === "/api/control") {
        const ok = await this.queue(String(body.cmd));
        return json({ ok }, ok ? 200 : 409);
      }
      if (p === "/api/walk") return this.walkChunk(body);
    }
    return json({ error: "not found" }, 404);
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
    let cmd = s.cmd || null;
    delete s.cmd;
    if ((cmd === "pause" && paused) || (cmd === "resume" && !paused)) cmd = null;
    await this.ctx.storage.put("live", s);
    return cmd;
  }

  seen(b, state) {
    this.watch = { seen: Date.now(), gps: int(b.gps), bat: b.bat == null ? null : int(b.bat), state };
  }

  liveView() {
    const w = this.watch;
    const presence = {
      watch: w ? { age: Math.round((Date.now() - w.seen) / 100) / 10, gps: w.gps, bat: w.bat, state: w.state } : null,
      pendingStart: !!this.startAt && Date.now() - this.startAt < 30000,
    };
    const s = this.live;
    if (!s) return presence;
    const { hist, cmd, ...out } = s;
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

  // ---- finished walk, in chunks ----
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
      const walk = { id, start: int(b.start), duration: int(b.dur), distance: int(b.dist), points, received: Math.floor(Date.now() / 1000) };
      await this.ctx.storage.put("walk:" + id, walk);
      this.pending.delete(id);
      if (this.live && this.live.id === id) {
        this.live.active = false;
        await this.ctx.storage.put("live", this.live);
      }
    }
    return json({ ok: true });
  }
}
