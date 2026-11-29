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
 *   GET    /api/profile       this account's leaderboard profile {name, country, district, club}
 *   POST   /api/profile       save it (a name = the runner joins the leaderboards)
 *   GET    /api/leaderboard   ?scope=world|country|district|club -> ranked runners by total km, nearest to my own profile
 *   POST   /api/plan          Quest calendar: refines the app's weekly training plan with an LLM through OpenRouter (key stays here)
 *   POST   /api/quests        Daily quest + 2 weekly challenges: the app sends rule-made ones, the LLM tunes the targets and titles
 *   GET    /api/clubs         the preset clubs with members, km this month and rank; which one is mine
 *   POST   /api/clubs/join    {id} join a club (one at a time; needs a profile name)
 *   POST   /api/clubs/leave   leave my club
 *   GET    /api/clubs/:id/chat?since=<seq>   the club's group chat (members only)
 *   POST   /api/clubs/:id/chat {text}        write in it
 *   GET    /api/clubs/:id/members            the club's runners ranked by km this month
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
const PLAN_TYPES = ["rest", "chill", "cardio", "tempo", "hardcore", "long"];   // the app's run types (see Q_TYPES in docs/index.html)
const PLAN_GOALS = ["start", "health", "strong", "distance", "race"];
const PLAN_OBST = ["body", "burn", "alone", "other", ""];
const PLAN_AGES = ["u18", "18-39", "40-59", "60+", ""];
// The preset clubs: parks in Bangkok and Chonburi. A runner is in one club at a time.
const CLUBS = [
  { id: "lumphini", name: "สวนลุมพินี", en: "Lumphini Park", area: "Bangkok", abbr: "LP", color: "#2f8f4e" },
  { id: "thungnachaei", name: "ทุ่งนาเชย", en: "Thung Na Chaei", area: "Chanthaburi", abbr: "TN", color: "#b36a08" },
  { id: "benjakitti", name: "สวนเบญจกิติ", en: "Benjakitti Park", area: "Bangkok", abbr: "BK", color: "#1f8fa6" },
  { id: "rotfai", name: "สวนรถไฟ", en: "Suan Rot Fai", area: "Bangkok", abbr: "RF", color: "#d4553a" },
  { id: "bangsaen", name: "หาดบางแสน", en: "Bangsaen Beach", area: "Chonburi", abbr: "BS", color: "#5468d4" },
];
const CHAT_KEEP = 200;
const lvlAt = xp => Math.floor((1 + Math.sqrt(1 + xp / 12.5)) / 2);                 // same level curve as the app: level n starts at 50 * n * (n - 1) XP
const walkXp = m => Math.round(m / 100) + (m >= 500 ? 20 : 0);                          // 10 XP per km and 20 XP for a run of 500 m or more
const QUEST_DAILY = ["distance", "minutes"], QUEST_WEEKLY = ["weekKm", "weekDays", "longRun"];       // what the app can measure from a runner's saved walks
const TZ_OFFSET = 7 * 3600;           // the leaderboard month is a Thailand month: it resets on the 1st at 00:00 (UTC+7)
const monthStart = (t, plus = 0) => { const d = new Date((t + TZ_OFFSET) * 1000); return Date.UTC(d.getUTCFullYear(), d.getUTCMonth() + plus, 1) / 1000 - TZ_OFFSET; };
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

// What the model sent back is only used if it stays inside the rules; anything else falls back to the app's own plan.
function checkPlan(raw, input) {
  const list = raw && Array.isArray(raw.days) ? raw.days : null;
  if (!list || list.length !== 7) return null;
  const base = input.baselinePlan, level = input.runner.level;
  const baseTotal = base.reduce((a, d) => a + d.km, 0);
  const out = base.map((d, i) => {
    const l = list[i] || {};
    const note = i === input.today && typeof l.note === "string" ? l.note.replace(/[\u0000-\u001f<>]/g, "").trim().slice(0, 110) : "";   // a reason, for today only
    if (d.t === "rest" || i < input.today) return { t: d.t, km: d.km, note };       // rest days and past days stay as they were
    let t = PLAN_TYPES.includes(l.t) && l.t !== "rest" ? l.t : d.t;
    if (level === 0) t = "chill";
    if (input.runner.obstacle === "burn" && t === "hardcore") t = "cardio";
    let km = Math.min(d.km * 1.3, Math.max(d.km * 0.7, Number(l.km) || d.km));
    const pace = input.history.paceMinPerKm > 0 ? input.history.paceMinPerKm : [8, 7, 6.5, 6][level];
    if (input.runner.timePerRunMin > 0) km = Math.min(km, Math.max(1, input.runner.timePerRunMin / pace * (t === "long" ? 1.5 : 1)));   // stay inside the time the runner has
    km = Math.round(km * 2) / 2;
    return { t, km, note };
  });
  // no tempo or hardcore day right after another one, or the day before a long run
  const hard = x => x.t === "hardcore" || x.t === "tempo";
  for (let i = Math.max(0, input.today); i < 7; i++) {
    if (i > 0 && hard(out[i]) && hard(out[i - 1])) out[i].t = "cardio";
    if (i < 6 && hard(out[i]) && out[i + 1].t === "long") out[i].t = "cardio";
  }
  if (input.runner.daysToTarget !== null && input.runner.daysToTarget <= 7)                  // event this week: nothing hard
    out.forEach((d, i) => { if (i >= input.today && (d.t === "hardcore" || d.t === "tempo")) d.t = "cardio"; });
  let longs = 0;                                                               // one long run a week at most
  out.forEach((d, i) => { if (d.t === "long" && i >= input.today && ++longs > 1) d.t = "cardio"; });
  const total = out.reduce((a, d) => a + d.km, 0);
  if (baseTotal > 0 && total > baseTotal * 1.15) {                              // cap the weekly total (days already past stay as they were)
    const k = (baseTotal * 1.15) / total;
    out.forEach((d, i) => { if (i >= input.today && d.km > 0) d.km = Math.max(0.5, Math.floor(d.km * k * 2) / 2); });
  }
  return out;
}

// Quests: the types come from the app's rules and never change; the model only tunes each target (+-25%) and writes the title.
function checkQuests(raw, input) {
  const base = [input.baseline.daily, ...input.baseline.weekly];
  const got = raw && raw.daily && Array.isArray(raw.weekly) && raw.weekly.length === 2 ? [raw.daily, ...raw.weekly] : null;
  if (!got) return null;
  const tune = (b, g) => {
    let t = Math.min(b.target * 1.25, Math.max(b.target * 0.75, Number(g && g.target) || b.target));
    t = b.type === "minutes" ? Math.max(5, Math.round(t / 5) * 5) : b.type === "weekDays" ? Math.min(7, Math.max(1, Math.round(t))) : Math.max(0.5, Math.round(t * 2) / 2);
    const title = typeof (g && g.title) === "string" ? g.title.replace(/[\u0000-\u001f<>]/g, "").trim().slice(0, 60) : "";
    return { type: b.type, target: t, title };
  };
  const out = base.map((b, i) => tune(b, got[i]));
  return { daily: out[0], weekly: [out[1], out[2]] };
}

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

    if (p === "/api/profile" && m === "GET") return json(await this.profile(uid));
    if (p === "/api/profile" && m === "POST") return this.saveProfile(uid, body);
    if (m === "GET" && p === "/api/leaderboard") return this.leaderboard(uid, searchParams.get("scope"), sess.email);

    if (m === "GET" && p === "/api/clubs") return this.clubList(uid);
    if (m === "POST" && p === "/api/clubs/join") return this.clubJoin(uid, body);
    if (m === "POST" && p === "/api/clubs/leave") return this.clubLeave(uid);
    const cm = p.match(/^\/api\/clubs\/([a-z]+)\/(chat|members)$/);
    if (cm && CLUBS.some(c => c.id === cm[1])) {
      if (m === "GET" && cm[2] === "chat") return this.clubChat(uid, cm[1], searchParams.get("since"));
      if (m === "POST" && cm[2] === "chat") return this.clubSend(uid, cm[1], body);
      if (m === "GET" && cm[2] === "members") return this.clubMembers(uid, cm[1]);
    }
    if (m === "POST" && p === "/api/plan") return this.refinePlan(uid, body);
    if (m === "POST" && p === "/api/quests") return this.refineQuests(uid, body);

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
      if (m === "DELETE") {
        await this.ctx.storage.delete(`d:${uid}:${src}:${one[1]}`);
        return (await this.ctx.storage.delete(k)) ? json({ ok: true }) : json({ error: "not found" }, 404);
      }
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
      await this.ctx.storage.put(`d:${uid}:garmin:${w.id}`, { d: w.distance | 0, s: w.start | 0 });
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
    await this.ctx.storage.put(`d:${uid}:phone:${id}`, { d: walk.distance, s: walk.start });
    return json({ ok: true });
  }

  // ---- Quest calendar: the app builds a rule-based week and sends it here with a short summary of the runner. ----
  // The LLM may only adjust it (run types, distances within +-30%, Thai notes). Nothing free-text from the client reaches the model:
  // every field is checked against a fixed list or a number range first. No name, email or GPS is sent. Without a key the app keeps its own plan.
  async refinePlan(uid, b) {
    const key = this.env.OPENROUTER_API_KEY;
    if (!key) return json({ source: "rules" });
    const num = (v, lo, hi) => Math.min(hi, Math.max(lo, Number(v) || 0));
    const pr = b.profile || {}, hi = b.history || {};
    const days = [...new Set((Array.isArray(pr.days) ? pr.days : []).map(int).filter(d => d >= 0 && d <= 6))].sort();
    const baseline = Array.isArray(b.baseline) ? b.baseline.slice(0, 7) : [];
    if (baseline.length !== 7 || baseline.some(d => !d || !PLAN_TYPES.includes(d.t))) return json({ error: "bad plan" }, 400);
    const input = {
      runner: {
        level: int(num(pr.level, 0, 3)),                                    // 0 never ran, 1 about 1-2 km, 2 about 5 km, 3 10 km or more
        freeDays: days,                                                     // 0 = Monday ... 6 = Sunday
        goal: PLAN_GOALS.includes(pr.goal) ? pr.goal : "health",
        obstacle: PLAN_OBST.includes(pr.obstacle) ? pr.obstacle : "",
        ageBand: PLAN_AGES.includes(pr.ageBand) ? pr.ageBand : "",
        canRunKm: Math.round(num(pr.runKm, 0, 60) * 2) / 2,                  // the longest distance the runner says they can run now
        timePerRunMin: int(num(pr.minutes, 10, 180)),                       // how long a normal run may take
        daysToTarget: pr.daysToTarget == null || pr.daysToTarget === "" ? null : int(num(pr.daysToTarget, 0, 400)),   // days until the runner's event, if they set one
      },
      history: {
        weeklyKmLast4: (Array.isArray(hi.weeks) ? hi.weeks.slice(0, 4) : []).map(v => Math.round(num(v, 0, 1000) * 10) / 10),
        runsPerWeek: Math.round(num(hi.runsPerWeek, 0, 14) * 10) / 10,
        longestRunKm: Math.round(num(hi.longest, 0, 100) * 10) / 10,
        paceMinPerKm: Math.round(num(hi.pace, 0, 30) * 10) / 10,
      },
      today: int(num(b.today, 0, 6)),
      doneKmSoFar: (Array.isArray(b.done) ? b.done.slice(0, 7) : []).map(v => Math.round(num(v, 0, 100) * 10) / 10),
      baselinePlan: baseline.map(d => ({ t: d.t, km: Math.round(num(d.km, 0, 60) * 2) / 2 })),
    };
    // same answer for the same input, so reopening the page costs nothing
    const models = [this.env.OPENROUTER_MODEL || "openai/gpt-4.1-nano", this.env.OPENROUTER_FALLBACK || "openai/gpt-4o-mini"];
    const hash = await sha256(JSON.stringify(input) + "|" + models[0]);
    const cached = await this.ctx.storage.get("plan:" + uid);
    if (cached && cached.h === hash && Date.now() - cached.at < 6 * 3600e3) return json(cached.out);
    if (this.limited(["plan:" + uid], 8, 86400000)) return json({ source: "rules", limited: true });
    this.bump(["plan:" + uid], 86400000);
    const SYSTEM = "You are a careful running coach inside a Thai running app. You get JSON: a runner profile, recent history and a baseline weekly plan made by rules. " +
      "Improve the plan for today and the days after it. For each run day you may change the type (chill = easy run, cardio = steady aerobic, tempo, hardcore = intervals, long) " +
      "and the km (within 30% of the baseline). Also write one short English sentence (plain, concrete, at most 90 characters) saying why today's session fits this runner, using the numbers you were given; " +
      "put it in the note of today's day only, and use an empty note for every other day. " +
      "Rules: keep rest days as rest; do not add or remove run days; weekly km may not rise more than 15% over the baseline; never put tempo or hardcore on two days in a row, " +
      "and never the day before a long run; level 0 gets only chill; obstacle 'burn' means no hardcore; stay conservative for ageBand 60+. " +
      "canRunKm is the longest distance the runner says they can run now: do not plan a normal run much above it. " +
      "timePerRunMin is how long the runner wants a normal run to take: keep each run's km times paceMinPerKm within it (a long run may take up to 1.5 times as long). " +
      "If daysToTarget is a number of 7 or less, the runner's event is close: reduce volume and use no tempo or hardcore. If it is 14 or less, do not make the long run longer. " +
      "Days before today stay as in the baseline. Reply with JSON only: {\"days\":[{\"t\":\"chill\",\"km\":3,\"note\":\"...\"}, ...exactly 7 items, Monday first]}";
    // main model first, then a second one if it is slow, down or answers badly; if both fail the app keeps its own plan
    let out = null;
    for (const model of models) {
      try {
        const r = await fetch("https://openrouter.ai/api/v1/chat/completions", {
          method: "POST",
          headers: { Authorization: "Bearer " + key, "Content-Type": "application/json", "X-Title": "RUNO" },
          body: JSON.stringify({
            model, messages: [{ role: "system", content: SYSTEM }, { role: "user", content: JSON.stringify(input) }],
            temperature: 0.4, max_tokens: 900, response_format: { type: "json_object" },
          }),
          signal: AbortSignal.timeout(9000),
        });
        if (!r.ok) continue;
        const text = ((await r.json()).choices?.[0]?.message?.content || "").replace(/^```(?:json)?\s*|\s*```$/g, "");
        out = checkPlan(JSON.parse(text), input);
        if (out) break;
      } catch {}
    }
    if (!out) return json({ source: "rules", failed: true });
    out = { source: "ai", days: out };
    await this.ctx.storage.put("plan:" + uid, { h: hash, at: Date.now(), out });
    return json(out);
  }

  // ---- Daily quest and weekly challenges ----
  async refineQuests(uid, b) {
    const key = this.env.OPENROUTER_API_KEY;
    if (!key) return json({ source: "rules" });
    const num = (v, lo, hi) => Math.min(hi, Math.max(lo, Number(v) || 0));
    const pr = b.profile || {}, hi = b.history || {}, bl = b.baseline || {};
    const okq = (q, types) => q && types.includes(q.type) && Number(q.target) > 0 && Number(q.target) < 500;
    if (!okq(bl.daily, QUEST_DAILY) || !Array.isArray(bl.weekly) || bl.weekly.length !== 2 || !bl.weekly.every(q => okq(q, QUEST_WEEKLY))) return json({ error: "bad quests" }, 400);
    const input = {
      runner: { level: int(num(pr.level, 0, 3)), goal: PLAN_GOALS.includes(pr.goal) ? pr.goal : "health", obstacle: PLAN_OBST.includes(pr.obstacle) ? pr.obstacle : "", ageBand: PLAN_AGES.includes(pr.ageBand) ? pr.ageBand : "" },
      history: {
        weeklyKmLast4: (Array.isArray(hi.weeks) ? hi.weeks.slice(0, 4) : []).map(v => Math.round(num(v, 0, 1000) * 10) / 10),
        runsPerWeek: Math.round(num(hi.runsPerWeek, 0, 14) * 10) / 10, longestRunKm: Math.round(num(hi.longest, 0, 100) * 10) / 10,
      },
      todayPlan: { type: PLAN_TYPES.includes(b.todayPlan && b.todayPlan.t) ? b.todayPlan.t : "rest", km: Math.round(num(b.todayPlan && b.todayPlan.km, 0, 60) * 2) / 2 },
      weekDoneKm: Math.round(num(b.weekDoneKm, 0, 500) * 10) / 10,
      baseline: { daily: { type: bl.daily.type, target: Math.round(num(bl.daily.target, 0.5, 300) * 2) / 2 },
        weekly: bl.weekly.map(q => ({ type: q.type, target: Math.round(num(q.target, 1, 300) * 2) / 2 })) },
    };
    const models = [this.env.OPENROUTER_MODEL || "openai/gpt-4.1-nano", this.env.OPENROUTER_FALLBACK || "openai/gpt-4o-mini"];
    const hash = await sha256(JSON.stringify(input) + "|q|" + models[0]);
    const cached = await this.ctx.storage.get("quests:" + uid);
    if (cached && cached.h === hash && Date.now() - cached.at < 6 * 3600e3) return json(cached.out);
    if (this.limited(["quests:" + uid], 6, 86400000)) return json({ source: "rules", limited: true });
    this.bump(["quests:" + uid], 86400000);
    const SYSTEM = "You design quests for the game layer of a running app. You get JSON: a runner profile, recent history, today's planned session and baseline quests made by rules " +
      "(one daily quest and two weekly challenges, each with a type and a target). For each baseline quest you may change the target by at most 25% " +
      "(distance, weekKm and longRun targets are km to the nearest 0.5, minutes to the nearest 5, weekDays a whole number) and write a short motivating English title " +
      "(at most 45 characters, concrete, no emojis, no medical claims). Keep every type as given and make the two weekly challenges feel different. " +
      "Reply with JSON only: {\"daily\":{\"title\":\"...\",\"target\":2},\"weekly\":[{\"title\":\"...\",\"target\":15},{\"title\":\"...\",\"target\":3}]}";
    let out = null;
    for (const model of models) {
      try {
        const r = await fetch("https://openrouter.ai/api/v1/chat/completions", {
          method: "POST",
          headers: { Authorization: "Bearer " + key, "Content-Type": "application/json", "X-Title": "RUNO" },
          body: JSON.stringify({ model, messages: [{ role: "system", content: SYSTEM }, { role: "user", content: JSON.stringify(input) }],
            temperature: 0.6, max_tokens: 500, response_format: { type: "json_object" } }),
          signal: AbortSignal.timeout(9000),
        });
        if (!r.ok) continue;
        const text = ((await r.json()).choices?.[0]?.message?.content || "").replace(/^```(?:json)?\s*|\s*```$/g, "");
        out = checkQuests(JSON.parse(text), input);
        if (out) break;
      } catch {}
    }
    if (!out) return json({ source: "rules", failed: true });
    out = { source: "ai", ...out };
    await this.ctx.storage.put("quests:" + uid, { h: hash, at: Date.now(), out });
    return json(out);
  }

  // ---- clubs ----
  // Km this month (walks that started this month, Thailand time) and lifetime XP of every runner, from the small d: index.
  async totals(since, dayStart = Infinity) {
    const month = new Map(), xp = new Map(), today = new Map(), all = new Map();
    for (const [k, v] of await this.ctx.storage.list({ prefix: "d:" })) {
      if (!v || typeof v !== "object") continue;
      const u = k.split(":")[1], d = Number(v.d) || 0;
      xp.set(u, (xp.get(u) || 0) + walkXp(d));
      all.set(u, (all.get(u) || 0) + d);
      if (v.s >= since) month.set(u, (month.get(u) || 0) + d);
      if (v.s >= dayStart) today.set(u, (today.get(u) || 0) + d);
    }
    return { month, xp, today, all };
  }

  async clubMembersOf() {                                   // club id -> [uid]
    const by = new Map(CLUBS.map(c => [c.id, []]));
    for (const k of (await this.ctx.storage.list({ prefix: "member:" })).keys()) {
      const [, cid, u] = k.split(":");
      if (by.has(cid)) by.get(cid).push(u);
    }
    return by;
  }

  async clubSummary(uid) {
    const now = Math.floor(Date.now() / 1000), since = monthStart(now);
    const dayStart = now - ((now + TZ_OFFSET) % 86400);                                  // today 00:00, Thailand time
    const { month, today, all } = await this.totals(since, dayStart), by = await this.clubMembersOf();
    const sum = (id, m) => Math.floor(by.get(id).reduce((a, u) => a + (m.get(u) || 0), 0) / 100) / 10;
    const rows = [];
    for (const c of CLUBS) {
      const ids = by.get(c.id), top = [...ids].sort((a, b) => (month.get(b) || 0) - (month.get(a) || 0) || (a < b ? -1 : 1)).slice(0, 3);
      const faces = [];                                                                   // names of the top 3 runners, for the avatar row
      for (const u of top) faces.push(((await this.ctx.storage.get("prof:" + u)) || {}).name || "Runner");
      rows.push({ ...c, members: ids.length, km: sum(c.id, month), today: sum(c.id, today), total: sum(c.id, all), faces });
    }
    const ranked = [...rows].sort((a, b) => b.km - a.km || b.members - a.members || (a.id < b.id ? -1 : 1));
    ranked.forEach((c, i) => { c.rank = i + 1; });
    const mine = (await this.ctx.storage.get("club:" + uid)) || null;
    return { clubs: ranked.map(c => ({ ...c, joined: c.id === mine })), mine, resets: monthStart(now, 1) };
  }

  async clubList(uid) { return json(await this.clubSummary(uid)); }

  async clubJoin(uid, b) {
    const club = CLUBS.find(c => c.id === String(b.id || ""));
    if (!club) return json({ error: "no such club" }, 400);
    let prof = await this.ctx.storage.get("prof:" + uid);
    if (!prof || !prof.name) {                                                       // the chat shows a name: use the nickname sent along, else make one up. Joining never waits on a profile form.
      const nick = String(b.name || "").replace(/\s+/g, " ").trim().slice(0, 24);
      prof = { country: "", district: "", club: "", ...(prof || {}), name: nick || "Runner " + (1000 + (parseInt(String(uid).slice(0, 4), 16) % 9000)) };
      await this.ctx.storage.put("prof:" + uid, prof);
    }
    const old = await this.ctx.storage.get("club:" + uid);
    if (old && old !== club.id) await this.ctx.storage.delete(`member:${old}:${uid}`);
    await this.ctx.storage.put("club:" + uid, club.id);
    await this.ctx.storage.put(`member:${club.id}:${uid}`, { t: Date.now() });
    await this.ctx.storage.put("prof:" + uid, { ...prof, club: club.name });         // so the leaderboard's Club filter follows
    return json(await this.clubSummary(uid));
  }

  async clubLeave(uid) {
    const old = await this.ctx.storage.get("club:" + uid);
    if (old) { await this.ctx.storage.delete(`member:${old}:${uid}`); await this.ctx.storage.delete("club:" + uid); }
    const prof = await this.ctx.storage.get("prof:" + uid);
    if (prof) await this.ctx.storage.put("prof:" + uid, { ...prof, club: "" });
    return json(await this.clubSummary(uid));
  }

  async inClub(uid, id) { return (await this.ctx.storage.get("club:" + uid)) === id; }

  async clubChat(uid, id, since) {
    if (!(await this.inClub(uid, id))) return json({ error: "not a member" }, 403);
    const key = n => `chat:${id}:${String(n).padStart(9, "0")}`;
    const opts = { prefix: `chat:${id}:`, limit: 60 };
    const after = Number(since);
    let list;
    if (Number.isFinite(after) && after > 0) list = await this.ctx.storage.list({ ...opts, startAfter: key(after) });
    else list = await this.ctx.storage.list({ ...opts, limit: 50, reverse: true });
    let msgs = [...list.values()];
    if (!(Number.isFinite(after) && after > 0)) msgs.reverse();
    return json({ messages: msgs.map(m => ({ seq: m.seq, name: m.name, lv: m.lv, text: m.text, t: m.t, me: m.u === uid })), last: msgs.length ? msgs[msgs.length - 1].seq : (after || 0) });
  }

  async clubSend(uid, id, b) {
    if (!(await this.inClub(uid, id))) return json({ error: "not a member" }, 403);
    const text = String(b.text ?? "").replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/g, "").trim().slice(0, 300);
    if (!text) return json({ error: "empty" }, 400);
    if (this.limited(["chat:" + uid], 20, 60000)) return json({ error: "too many" }, 429);
    this.bump(["chat:" + uid], 60000);
    const prof = (await this.ctx.storage.get("prof:" + uid)) || {};
    let xp = 0;
    for (const v of (await this.ctx.storage.list({ prefix: `d:${uid}:` })).values()) xp += walkXp(Number(v && v.d) || 0);
    const seq = ((await this.ctx.storage.get("chatseq:" + id)) || 0) + 1;
    const msg = { seq, u: uid, name: prof.name || "Runner", lv: lvlAt(xp), text, t: Math.floor(Date.now() / 1000) };
    await this.ctx.storage.put(`chat:${id}:${String(seq).padStart(9, "0")}`, msg);
    await this.ctx.storage.put("chatseq:" + id, seq);
    if (seq > CHAT_KEEP) await this.ctx.storage.delete(`chat:${id}:${String(seq - CHAT_KEEP).padStart(9, "0")}`);
    return json({ ok: true, message: { seq, name: msg.name, lv: msg.lv, text, t: msg.t, me: true } });
  }

  async clubMembers(uid, id) {
    if (!(await this.inClub(uid, id))) return json({ error: "not a member" }, 403);
    const since = monthStart(Math.floor(Date.now() / 1000));
    const { month, xp } = await this.totals(since), by = await this.clubMembersOf();
    const rows = [];
    for (const u of by.get(id)) {
      const prof = (await this.ctx.storage.get("prof:" + u)) || {};
      rows.push({ u, name: prof.name || "Runner", m: month.get(u) || 0, lv: lvlAt(xp.get(u) || 0) });
    }
    rows.sort((a, b) => b.m - a.m || (a.u < b.u ? -1 : 1));
    return json({ members: rows.slice(0, 50).map((r, i) => ({ rank: i + 1, name: r.name, km: Math.floor(r.m / 100) / 10, lv: r.lv, me: r.u === uid })) });
  }

  // ---- leaderboard ----
  // This month's board: it counts the km of walks that started this month (Thailand time) and starts again on the 1st at 00:00, so `resets` goes with every answer.
  // A runner with a profile name is listed for everyone. Without one you only see yourself (nobody else sees you). GPS points are never read:
  // totals come from the small d:<uid>:<src>:<id> index, one {d: metres, s: start} per walk.
  async profile(uid) {
    return (await this.ctx.storage.get("prof:" + uid)) || { name: "", country: "", district: "", club: "" };
  }

  async saveProfile(uid, b) {
    const clean = (v, n) => String(v ?? "").replace(/\s+/g, " ").trim().slice(0, n);
    const prof = {
      name: clean(b.name, 24),
      country: /^[A-Za-z]{2}$/.test(String(b.country || "")) ? String(b.country).toUpperCase() : "",
      district: clean(b.district, 40),
      club: ((await this.ctx.storage.get("prof:" + uid)) || {}).club || "",         // set by joining a club, not typed
    };
    if (!prof.name) return json({ error: "name required" }, 400);
    await this.ctx.storage.put("prof:" + uid, prof);
    return json(prof);
  }

  async ensureIndex() {                                     // one-time: index walks saved before the leaderboard existed
    if (await this.ctx.storage.get("idx2")) return;
    for (const [k, w] of await this.ctx.storage.list({ prefix: "u:" })) {
      const [, uid, src, id] = k.split(":");
      await this.ctx.storage.put(`d:${uid}:${src}:${id}`, { d: w.distance | 0, s: w.start | 0 });
    }
    await this.ctx.storage.put("idx2", 1);
  }

  async leaderboard(uid, scope, email) {
    scope = ["world", "country", "district", "club"].includes(scope) ? scope : "world";
    await this.ensureIndex();
    const profs = await this.ctx.storage.list({ prefix: "prof:" });
    const me = profs.get("prof:" + uid);
    const listed = !!(me && me.name);
    if (scope !== "world" && !listed) return json({ scope, needs: "profile", rows: [] });
    if (scope !== "world" && !me[scope]) return json({ scope, needs: scope, rows: [] });
    const now = Math.floor(Date.now() / 1000), since = monthStart(now), resets = monthStart(now, 1);
    const norm = t => String(t || "").trim().toLowerCase().replace(/\s+/g, " ");
    const same = p => {
      if (!p || !p.name) return false;
      if (scope === "country") return p.country === me.country;
      if (scope === "district") return p.country === me.country && norm(p.district) === norm(me.district);
      if (scope === "club") return norm(p.club) === norm(me.club);
      return true;
    };
    const { month: tot, xp: xps } = await this.totals(since);
    const all = [];
    for (const [k, p] of profs) if (same(p)) all.push({ u: k.slice(5), name: p.name, m: tot.get(k.slice(5)) || 0 });
    if (!all.some(r => r.u === uid)) all.push({ u: uid, name: String(email || "").split("@")[0] || "ฉัน", m: tot.get(uid) || 0 });
    all.sort((a, b) => b.m - a.m || (a.u < b.u ? -1 : 1));
    // avatar stays null until players have their own mascot (the app shows its panda for "me")
    const ranked = all.map((r, i) => ({ rank: i + 1, name: r.name, km: Math.floor(r.m / 100) / 10, lv: lvlAt(xps.get(r.u) || 0), me: r.u === uid, avatar: null }));
    return json({ scope, label: scope === "world" ? "" : me[scope], count: ranked.length, rows: ranked.slice(0, 50), me: ranked.find(r => r.me) || null, listed, resets });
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
    this.watch = { seen: Date.now(), gps: int(b.gps), bat: b.bat == null ? null : int(b.bat), hr: b.hr == null ? null : int(b.hr), steps: b.steps == null ? null : int(b.steps), state };
  }

  liveView() {
    const w = this.watch;
    const presence = {
      linked: true,
      watch: w ? { age: Math.round((Date.now() - w.seen) / 100) / 10, gps: w.gps, bat: w.bat, hr: w.hr, steps: w.steps, state: w.state } : null,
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
      if (this.owner) await this.ctx.storage.put(`d:${this.owner}:garmin:${id}`, { d: walk.distance, s: walk.start });
      this.pending.delete(id);
      if (this.live && this.live.id === id) {
        this.live.active = false;
        await this.ctx.storage.put("live", this.live);
      }
    }
    return json({ ok: true });
  }
}
