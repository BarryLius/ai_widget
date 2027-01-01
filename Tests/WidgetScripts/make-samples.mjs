// Deterministic, synthetic collector output. No user files, network, or credentials.
import {writeFileSync} from "node:fs";

const now = Date.parse("2027-01-01T12:00:00+08:00");
const header = {date: "1月1日", asOf: "12:00", ts: now / 1000};
const date = offset => new Date(now + offset * 86400000).toISOString().slice(0, 10);
const quota = (pct, hoursLeft, windowHours) => ({
  pct, windowHours, resetISO: new Date(now + hoursLeft * 3600000).toISOString()
});
const money = n => Math.round(n * 100) / 100;
const sample = (i, seed) => i % 13 === seed ? 0 :
  (Math.cos(i * 17 + seed) ** 2 + Math.sin(i * .3 + seed) ** 2 + .04) / 2.04;

function traffic(seed, label, sub, totalGB, age) {
  const heat = Array.from({length: 365}, (_, i) => ({
    date: date(i - 364), b: Math.round(1.7e9 * totalGB / 30 * sample(i, seed))
  }));
  const usedB = heat.slice(-age).reduce((sum, d) => sum + d.b, 0);
  const series = heat.slice(-age);
  for (let i = 1; i <= 31 - age; i++) series.push({date: date(i), b: 0});
  return {
    label, ok: true, ts: header.ts, sub, resetISO: date(32 - age), cycleStartISO: date(1 - age),
    totalGB, usedGB: Math.round(usedB / 1e8) / 10, remainGB: Math.round(totalGB * 10 - usedB / 1e8) / 10,
    ratio: Math.round(usedB / (1e9 * totalGB) * 10000) / 10000,
    heat, series, recent: heat.slice(-30)
  };
}

function ai(seed, label, plan, accountUrl, model, limit, usage, source) {
  const heat = Array.from({length: 365}, (_, i) => {
    const tokens = Math.round(sample(i, seed) * (limit || 2e6) * 1.25);
    const cost = limit ? money(tokens * 1.35e-7) : null;
    return {date: date(i - 364), tokens, cost, models: tokens ? [{name: model, tokens, cost}] : []};
  });
  if (usage) usage.updatedAt = new Date(now).toISOString();
  return {
    label, plan, source, ok: true, account: "demo@example.org", accountUrl, ts: header.ts,
    unit: "Mtok", usage, stats: {today: {limit_tokens: limit}}, series: heat.slice(-30), heat
  };
}

const samples = {
  traffic: {
    ...header,
    justmysocket: traffic(1, "JustMySocket", "", 500, 10),
    bandwagonhost: traffic(2, "BandwagonHost", "Los Angeles · VPS", 1181, 21),
    equaldcdn: traffic(3, "EqualDCDN", "Standard", 100, 30)
  },
  ai: {
    ...header,
    claude: {
      ...ai(1, "Claude Code", "Max", "https://claude.ai/settings/profile", "Claude Sonnet", 600e6,
        {session: quota(28.2, 2.25, 5), week: quota(73.4, 44, 168),
          scoped: [{name: "Fable", ...quota(47, 44, 168)}]}, "file"),
      costEstimated: true
    },
    chatgpt: ai(2, "Codex", "Plus $20", "https://chatgpt.com/#settings/Account", "GPT", 60e6,
      {session: quota(0, 5, 5), week: quota(89, 18, 168)}, "local"),
    gemini: ai(3, "Gemini", "", "https://myaccount.google.com/", "Gemini", 0, null, "local")
  }
};
for (const [id, data] of Object.entries(samples)) {
  writeFileSync(new URL("../../Widgets/" + id + "/sample.json", import.meta.url), JSON.stringify(data) + "\n");
}
