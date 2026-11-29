# RUNO Quests: weekly plan, daily quest, weekly challenges

Everything on the Quests tab, and what the AI does in it. Code: `docs/index.html` (functions `questBaseline`, `questDraw`, `qxBaseline`, `qxRender`) and `cloud/src/index.js` (`refinePlan`, `refineQuests`, `checkPlan`, `checkQuests`).

**The rule that holds it all together:** the app always builds the plan and the quests itself from fixed rules, so everything works with no server and no AI. The AI (OpenRouter) is a second step that can only *tune* what the rules made. The server checks every AI answer and throws it away if it breaks a rule.

Weeks start on Monday and days change at 00:00, both in Thailand time (UTC+7).

---

## 1. The six run types

| Key | Shown as | Effort (1–5) | What it is |
|---|---|---|---|
| `rest` | Rest | 0 | No run. A planned break. |
| `chill` | Chill run | 2 | Easy pace, you could hold a conversation. |
| `cardio` | Cardio | 3 | Steady aerobic pace. |
| `tempo` | Tempo | 4 | Comfortably hard in the middle of the run. |
| `hardcore` | Hardcore run | 5 | Intervals: fast and easy sections. The hardest session of the week. |
| `long` | Long run | 3 | The longest run of the week, at an easy pace. |

Calendar colours: Chill lime, Cardio mint, Tempo yellow, Hardcore peach, Long blue, Rest cream.

---

## 2. How the weekly plan is made (rules, no AI)

### Inputs
From the first-run quiz (`onb:<email>` in the browser) and from the saved runs.

| Input | Source | Values |
|---|---|---|
| Level | Quiz "how far can you run" | 0 never ran · 1 about 1–2 km · 2 about 5 km · 3 10 km or more |
| Free days | Quiz "which days" | any of Mon…Sun (default Mon, Wed, Sat if no quiz) |
| Goal | Quiz | `start`, `health`, `strong`, `distance`, `race` |
| Obstacle | Quiz "what made you stop" | `body` (time or body), `burn` (burnout), `alone`, `other` |
| Age band | Quiz age | under 18, 18–39, 40–59, 60+ |
| Time for one run | The **Adjust plan** form | 20, 30, 45 or 60+ minutes, or any number from 10 to 180 you type (default by level: 30 / 35 / 45 / 60) |
| Longest run you can do now | The **Adjust plan** form | 0, 1.5, 5 or 10 km, or any number from 0 to 60 you type. A typed distance also sets the level: 0 → 0, under 3.5 → 1, under 7.5 → 2, otherwise 3, and the starting run length becomes 75% of it |
| Event or target date | The **Adjust plan** form (optional) | a date; the app only works with the number of days left |
| History | The 4 weeks before this one, runs of 500 m or more | weekly km, runs per week, longest run, average run length, pace |

### Steps
1. **How many run days.** At most `[3, 4, 5, 5]` for level 0 to 3, and never more than the free days. If there is history, no more than `max(2 or 3, runs per week + 1)` (3 if level ≥ 1). At least 1.
2. **Which days.** The run days are spread evenly over the free days.
3. **Base distance per run.** Level start distance `[1, 2, 4, 7]` km. With history it becomes your average run × 1.05, kept between 0.7× and 3× the start distance. Obstacle `body` takes 10% off. Never below 1 km.
4. **Which type on each run day.**
   - Level 0: every run is Chill.
   - Everyone else starts with Cardio on all run days, then:
   - **Long run** on the last run day, if level ≥ 1 and at least 3 run days, or level ≥ 2 and at least 2 run days.
   - **Hardcore run** on the middle run day, if (level ≥ 2, or level 1 with goal strong, distance or race), at least 3 run days, and the obstacle is not `burn`.
   - **Tempo** on one more day, only for level 3 + goal `race` + at least 4 run days, and never next to the Hardcore day.
   - The day right after a Hardcore, Tempo or Long run, if it is a run day, becomes Chill.
   - Obstacle `burn`: every other Cardio day becomes Chill.
5. **Distances by type.** Base × Chill 0.8 · Cardio 1 · Tempo 0.9 · Hardcore 0.9 · Long 1.5. Rounded to 0.5 km, at least 1.
6. **Time cap.** A run has to fit the time the runner has: km ≤ time for one run ÷ pace (your real pace from history, or 8 / 7 / 6.5 / 6 min per km for level 0–3). A Long run may take 1.5× as long.
7. **Event taper.** If the target date is 7 days away or less: no Tempo or Hardcore, and every run is cut to 60%.
8. **Growth cap.** If there is history, the week's total may not go above 115% of your biggest recent week. Every run is scaled down together if it does.
9. Every other day is Rest.

### What this can produce
- Run days per week: 1 to 5.
- Any combination of Chill, Cardio, Tempo, Hardcore, Long and Rest from the rules above, for example:
  - Level 0 beginner: 3 × Chill, 4 × Rest.
  - Level 2, goal strong, 5 free days: Cardio, Hardcore, Rest, Cardio, Rest, Cardio (day after a hard day turns Chill), Long.
  - Level 3, goal race, 5+ free days: also one Tempo day.
  - Obstacle `burn`: no Hardcore, more Chill.

---

## 3. What the AI does to the plan

Endpoint: `POST /api/plan` on the cloud server. It runs automatically once when a new week starts, and every time the runner presses **Adjust plan**.

### The Adjust plan form
**Adjust plan** opens a short form, pre-filled from the quiz: goal, how far you can run now, the days you can run, time for one run, an optional event date, and what usually stops you. Saving it updates the saved answers, rebuilds the week from the rules, asks the AI to refine it, and regenerates today's quest and the weekly challenges so they match the new plan. Without the cloud server the rules plan is rebuilt and the app says so.

### What the AI is given
Only this, all checked on the server against fixed lists or number ranges first. **No name, email, GPS points or dates are sent.**

```json
{
  "runner": { "level": 2, "freeDays": [0,1,3,5,6], "goal": "strong", "obstacle": "other", "ageBand": "18-39", "timePerRunMin": 45, "daysToTarget": 12 },
  "history": { "weeklyKmLast4": [18.2,19.6,17.1,20.4], "runsPerWeek": 3, "longestRunKm": 8, "paceMinPerKm": 6.1 },
  "today": 1,
  "doneKmSoFar": [5.2,0,0,0,0,0,0],
  "baselinePlan": [{"t":"cardio","km":5},{"t":"hardcore","km":5},{"t":"rest","km":0}, "... 7 days"]
}
```

### What it is asked to do (its instructions)
- Improve the plan for **today and the days after it**.
- On each run day it may change the **type** and the **km (within 30% of the baseline)**.
- It writes **one short English sentence saying why today's session fits this runner**, using the numbers it was given. Other days get an empty note.
- It must keep each run inside `timePerRunMin` (km × pace; a long run may take 1.5× as long). With `daysToTarget` of 7 or less it reduces volume and uses no hard sessions; with 14 or less it does not lengthen the long run.
- It must keep rest days as rest, not add or remove run days, keep the weekly total within +15%, never put Tempo or Hardcore on two days in a row or the day before a Long run, give level 0 only Chill, no Hardcore for obstacle `burn`, and stay conservative for age 60+. Days before today stay as they were.

### How it "analyses" the runner
It compares the baseline with the history: weekly km over the last four weeks (is the plan a sensible step up?), runs per week (does the number of run days fit what you really do?), longest run (is the Long run a reasonable jump?), pace, what you have already done this week, and today's position in the week (recovery spacing after hard days). Level, goal, obstacle and age band decide how hard it is allowed to be.

### What the server accepts (`checkPlan`)
- Exactly 7 days, valid types only, numeric km.
- Rest days and past days are copied from the baseline.
- Run-day km clamped to 70%–130% of the baseline, and never above the runner's time for one run, rounded to 0.5.
- Event within 7 days: Tempo and Hardcore become Cardio.
- Level 0 is forced to Chill. Hardcore becomes Cardio for `burn`.
- Hard or Tempo next to each other, or before a Long run, becomes Cardio.
- Only one Long run from today on.
- Weekly total capped at 115% of the baseline (past days untouched).
- The note is kept for **today only**, cleaned of control characters and `<>`, at most 110 characters.
- Anything that fails: the app keeps the rules plan and the label stays **Basic plan**. A good answer gives the label **AI plan**.

### The "why today" line on the day card
Only today's card has an explanation. If the AI answered, it uses the AI's sentence. Otherwise the app writes one from the week:

| Today is | Line (example) |
|---|---|
| Rest, not one of your free days | "Not one of your free days, so no run is planned." |
| Rest after a run | "Recovery after your hardcore run. Rest is when the training sticks." |
| Rest between rest days | "A planned break keeps your weekly distance growing safely." |
| Chill after a hard day | "Easy effort the day after your long run: you keep moving while your legs recover." |
| Chill otherwise | "Easy effort builds your base. 12.0 km left in this week's plan." |
| Cardio | "A steady pace builds your aerobic base. 12.0 km left in this week's plan." |
| Tempo | "Comfortably hard effort to raise your pace, with easy days around it." |
| Hardcore | "This week's hard session. The days around it are easy or rest so you can handle it." |
| Long | "Longest run of the week: 8 km, up from 6.7 km recently." |

---

## 4. Daily quest (one per day)

Made from today's planned session. Measured from your saved walks.

| Today's plan | Quest type | Target (levels 0 / 1 / 2 / 3) | Title |
|---|---|---|---|
| Rest | `distance` | 1 / 1.5 / 2 / 3 km | "Easy 1.5 km walk or jog" |
| Tempo or Hardcore | `minutes` | 15 / 20 / 25 / 30 min | "Keep moving for 25 minutes" |
| Chill, Cardio, Long | `distance` | today's planned km (at least 1) | "Cover 8 km today" |

- **Done when:** the km (or minutes) recorded today reach the target. Only walks of 100 m or more count.
- **Reward:** 50 XP, once per day.
- **AI:** may move the target by up to 25% (km to the nearest 0.5, minutes to the nearest 5) and write a new English title (45 characters asked, 60 kept). The type never changes.

## 5. Weekly challenges (two per week)

| Slot | Type | Target | Title | Done when | XP |
|---|---|---|---|---|---|
| 1 | `weekKm` | the week's planned km (at least 3) | "23 km this week" | total km this week ≥ target | 100 |
| 2 | `longRun` | the planned Long run km (at least 2), used when the plan has a Long run | "One run of 8 km" | one single run this week ≥ target | 150 |
| 2 | `weekDays` | planned run days (at least 2), used when there is no Long run | "Run on 3 days this week" | days with a run of 500 m or more ≥ target | 150 |

Same AI tuning as the daily quest (±25%, types never change).

### AI quest endpoint (`POST /api/quests`)
Runs once per new day or week. Input is the runner summary, history (weekly km, runs per week, longest run), today's planned session, the km done so far this week, and the rule-made quests. It must keep the types, make the two weekly challenges feel different, and use no emojis or medical claims. Answers are applied only to quests not yet completed.

---

## 6. XP, level and streak

- **Run XP:** 10 XP per km, plus 20 XP for each run of 500 m or more. Worked out from every saved run.
- **Quest XP:** daily 50, weekly 100 and 150. Paid once, the first time the quest is complete, and kept even if a run is deleted later.
- **Level (lifetime):** level *n* starts at `50 × n × (n − 1)` XP: LV 2 at 100, LV 3 at 300, LV 4 at 600, LV 5 at 1000, LV 10 at 4500.
- **Rank (monthly, distance only):** a separate system. Bronze 0, Silver 10, Gold 40, Platinum 100, Diamond 200, Legend 400 km this month.
- **Streak:** the number of days in a row on which the daily quest was completed. If today's quest is still open, yesterday keeps the streak alive. A day without a completed daily quest resets it.
- **Streak milestones (paid once each):** 3 days +50 XP · 7 days +100 · 14 days +200 · 30 days +500 · 60 days +800 · 100 days +1500 · 200 days +2500 · 365 days +5000.
- **The flame changes with the streak:** 1 day Ember (orange) · 3 Spark (gold) · 7 Blaze (red-orange) · 14 Inferno (deep red) · 30 Magenta (pink) · 60 Violet (purple) · 100 Blue · 200 White-hot (cyan) · 365 Legend (gold that cycles through every colour and throws sparks). The flame, the number and the glow behind it take the tier's colours, and the flame grows a little with each tier. 0 days is a grey flame.
- **Where it shows:** the big streak card on Home (flame, number, today's quest, 7-day flames, progress to the next milestone) and the daily quest card on the Quests tab. The card has three states: **lit** (done today), **at risk** (streak above 0 and not done today: the flame flickers faster, amber text, hours left, turning bold under 4 hours) and **cold** (no streak yet: a grey flame and a prompt to start one).

---

## 7. Limits, privacy, configuration

- **Models:** main `openai/gpt-4.1-nano`, backup `openai/gpt-4o-mini` (`OPENROUTER_MODEL`, `OPENROUTER_FALLBACK` in `cloud/wrangler.toml`). Each gets 9 seconds, then the next one is tried, then the rules plan stays.
- **Cost:** about $0.0001 per plan or quest call.
- **Caching:** the same input gets the same answer for 6 hours, so reopening the page costs nothing.
- **Rate limits per runner per day:** 8 plan calls, 6 quest calls. Past that the app rebuilds from rules.
- **Key:** `OPENROUTER_API_KEY` is a Cloudflare secret (`npx wrangler secret put OPENROUTER_API_KEY`). It is never in the web page or the repository.
- **What is stored where:** the plan, quests, XP and streak live in the browser (`plan:`, `qx:` keys). The cloud server only keeps a short answer cache. Quest XP and the streak are therefore per browser.
- **No AI available** (no key, no cloud server, error, rate limit): everything above still works from the rules. **Adjust plan** then rebuilds the plan from your latest runs and says so.
