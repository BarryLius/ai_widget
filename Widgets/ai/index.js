// Ported from ai-usage.widget (Apache-2.0). The account key for Codex remains chatgpt.
const providers = {
  claude: {name: "Claude Code", color: "#D97757", logo: "claude.svg", url: "https://claude.ai/settings/profile"},
  chatgpt: {name: "Codex", color: "#10A37F", logo: "codex.svg", url: "https://chatgpt.com/#settings/Account"},
  gemini: {name: "Gemini", color: "#4285F4", logo: "gemini.png", url: "https://myaccount.google.com/"}
};

function tokens(n) {
  if (!validNumber(n)) return "—";
  if (n >= 1e9) return (n / 1e9).toFixed(1) + "B";
  if (n >= 1e7) return Math.round(n / 1e6) + "M";
  if (n >= 1e6) return (n / 1e6).toFixed(1) + "M";
  if (n >= 1e3) return Math.round(n / 1e3) + "k";
  return String(n);
}

function countdown(reset, now) {
  if (!Number.isFinite(reset)) return "—";
  const diff = reset - now;
  if (diff <= 0) return "等待额度更新";
  const d = Math.floor(diff / 86400000);
  const h = Math.floor(diff / 3600000) % 24;
  const m = Math.floor(diff / 60000) % 60;
  const left = d > 0 ? d + "d " + h + "h" : h > 0 ? h + "h " + m + "m" : m + "m";
  const absolute = new Date(reset);
  const days = Math.round((new Date(reset).setHours(0, 0, 0, 0) -
    new Date(now).setHours(0, 0, 0, 0)) / 86400000);
  const day = days <= 0 ? "" : days === 1 ? "明天 " :
    (absolute.getMonth() + 1) + "/" + absolute.getDate() + " ";
  return left + " 后重置 · " + day + clock(absolute);
}

// The old manually configured Claude budget is only applicable to non-file sources.
function budgetWeek(ui, data) {
  const metric = data.unit === "Mtok" ? "tokens" : "cost";
  const limit = data.stats?.week?.["limit_" + metric];
  if (data.source === "file" || !(limit > 0) || !data.series?.length) return null;
  const monday = new Date(ui.now);
  monday.setHours(0, 0, 0, 0);
  monday.setDate(monday.getDate() - (monday.getDay() + 6) % 7);
  const week = data.series.filter(d => new Date(d.date + "T00:00:00") >= monday);
  if (!week.length || week.some(d => !validNumber(d[metric]))) return null;
  const used = week.reduce((sum, d) => sum + d[metric], 0);
  const reset = new Date(monday);
  reset.setDate(reset.getDate() + 7);
  return {pct: clamp(used / limit) * 100, resetISO: reset.toISOString()};
}

function quota(ui, title, window, hours, showPace, error) {
  const available = validNumber(window?.pct);
  const remaining = "余量 ";
  const pct = available ? Math.round(window.pct) : 0;
  const ratio = clamp(pct / 100);
  const reset = Date.parse(window?.resetISO);
  const duration = (window?.windowHours || hours) * 3600000;
  const bar = {
    type: "progress", value: ratio, height: 8, gradient, stops, ticks: true,
    track: ui.theme === "dark" ? "#FFFFFF29" : "#0000001A"
  };
  if (showPace && Number.isFinite(reset)) {
    bar.pace = Math.round(clamp(1 - (reset - ui.now) / duration) * 100) / 100;
  }
  return column([
    row([
      text(title, 22, ui.ink, {height: 22, weight: 800, tracking: .5, flex: 1}),
      text(available ? pct + "%" : "—", 22, available ? accent(ratio) : ui.muted, {height: 22, weight: 800})
    ], {align: "end", gap: 6}),
    available && space(9), available && bar, available && space(6),
    available ? row([
      text(remaining + Math.max(0, 100 - pct) + "%", 11, ui.muted, {
        tracking: .3, emphasis: {start: remaining.length, color: ui.ink, weight: 400}
      }),
      text(countdown(reset, ui.now), 11, ui.ink, {tracking: .3, textAlign: "right", flex: 1})
    ], {gap: 4}) : warning(error || "暂未取得额度", 11)
  ]);
}

function aiChart(ui, id, data, state) {
  const series = data.series || [];
  if (!series.length) return null;
  // The monthly command can fail without setting unit while daily token data still succeeds.
  const useTokens = id === "gemini" || data.unit !== "USD" ||
    (series.some(d => !validNumber(d.cost)) && series.every(d => validNumber(d.tokens)));
  const metric = useTokens ? "tokens" : "cost";
  const amount = row => {
    const cost = validNumber(row.cost) ? " · $" + row.cost.toFixed(2) :
      id === "gemini" ? "" : " · 费用未提供";
    return tokens(row.tokens) + " tokens" + cost;
  };
  const total = {
    tokens: series.every(d => validNumber(d.tokens)) ? series.reduce((n, d) => n + d.tokens, 0) : null,
    cost: series.every(d => validNumber(d.cost)) ? series.reduce((n, d) => n + d.cost, 0) : null
  };
  const estimated = data.costEstimated || (data.source !== "file" && id !== "gemini");
  const title = useTokens ? "Mtok" : "USD";
  return chart(ui, id, state, {
    title: "每日趋势 · " + title + " · ",
    series, heat: data.heat, color: providers[id].color,
    barHeight: 84, detailWeight: 800, heatPaddingTop: 2,
    limit: data.stats?.today?.["limit_" + metric],
    total: {label: (estimated ? "估算总计" : "总计") + " (近 " + series.length + " 天)：", value: amount(total)},
    note: data.costEstimated ? "API 等价估算费用，非订阅实际扣费。" + (data.costNote || "") : "",
    point(day, heatmap) {
      const lines = day.models?.length ?
        day.models.map(m => ({name: m.name, value: amount(m)})) : [{name: "无模型明细", value: ""}];
      return {
        date: day.date, value: day[metric] || 0, detail: dateLabel(day.date) + "：" + amount(day), lines,
        color: heatmap ? providers[id].color : colors.green
      };
    }
  });
}

function aiCard(ui, id, data, state) {
  const provider = providers[id];
  const claude = id === "claude";
  const usage = data.usage;
  const session = usage?.session || (claude && !usage && data.ok && data.resetISO && validNumber(data.ratio)
    ? {pct: clamp(data.ratio) * 100, resetISO: data.resetISO} : null);
  const week = usage?.week || (claude && budgetWeek(ui, data));
  const scoped = usage?.scoped || (usage?.opus ? [{name: "Opus", ...usage.opus}] : []);
  const showSession = !!session || (claude && !ui.loading);
  const snapshot = Date.parse(usage?.updatedAt);
  const old = usage?.cached || (Number.isFinite(snapshot) && ui.now - snapshot > 1800000);
  const status = data.error || data.quotaWarning ||
    (!week && !session && id !== "gemini" ? "暂未取得订阅额度" : "");
  const account = data.accountUrl === provider.url ?
    button("account." + id, data.account, 10, ui.muted, {
      textAlign: "left", hoverColor: ui.ink, hoverUnderline: true,
      tooltip: "打开账户页 · " + data.account, tracking: .2
    }) : text(data.account, 10, ui.muted, {tooltip: data.account, tracking: .2});
  const brand = row([
    {type: "image", src: provider.logo, width: 28, height: 28},
    column([
      text(data.label || provider.name, 18, ui.ink, {weight: 800, height: 19.8}),
      data.account && account
    ], {flex: 1, gap: 2}),
    text(data.plan || data.unit || "用量", 11, "#FFFFFF", {
      background: provider.color, weight: 700, tracking: .5, padding: [3, 9], height: lineHeight[11] + 6,
      radius: 7, alignSelf: "start",
      width: data.plan?.length > 15 ? 124 : undefined, tooltip: data.plan || data.unit || "用量"
    })
  ], {gap: 10});
  return card(ui, id, brand, [
    [6, staleWarning(ui, data)],
    [6, !ui.loading && status && !(showSession && !session) && warning(status)],
    [6, old && text((usage.cached ? "缓存额度" : "额度快照") + " · " + ago(snapshot / 1000, ui.now),
      9, ui.muted, {tracking: .3})],
    [11, showSession && quota(ui, session?.windowHours > 24 ? "本周期" : "会话", session, 5, claude, status)],
    [11, week && quota(ui, usage?.week ? "每周" : "每周参考", week, 168, claude)],
    ...scoped.filter(s => Math.round(s.pct) > 0).map(s => [11, quota(ui, "每周 " + s.name, s, 168, claude)]),
    [8, aiChart(ui, id, data, state)]
  ]);
}

function render(data, state, context) {
  const ui = presentation(data, context);
  const ids = Object.keys(providers).filter(id => id !== "gemini" || data.gemini);
  return board(ui, data, "AI USAGE", 800, "额度 / 本机统计",
    ids.map(id => aiCard(ui, id, data[id] || {}, state)));
}

function onEvent(event, state) {
  const id = Object.keys(providers).find(id => event.id === "account." + id);
  if (event.type === "click" && id) return {state, action: {type: "openURL", url: providers[id].url}};
  return usageEvent(event, state, "ai", Object.keys(providers));
}
