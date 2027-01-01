// Ported from traffic-usage.widget. The collector supplies bytes and provider totals.
const providers = {
  justmysocket: {name: "JustMySocket", logo: "just.png", width: 67, height: 12},
  bandwagonhost: {name: "BandwagonHost", logo: "shadow.png", width: 81, height: 10},
  equaldcdn: {name: "EqualDCDN"}
};

const gb = value => Number.isInteger(value) ? String(value) : value.toFixed(1);

function bytes(value) {
  if (value < 1e3) return value.toFixed(0) + " B";
  if (value < 1e6) return (value / 1e3).toFixed(1) + " KB";
  if (value < 1e9) return (value / 1e6).toFixed(1) + " MB";
  return (value / 1e9).toFixed(2) + " GB";
}

function resetText(iso, now) {
  if (!iso) return "—";
  // A date-only billing boundary belongs to the local calendar, not UTC.
  const dateOnly = /^\d{4}-\d{2}-\d{2}$/.test(iso);
  const reset = new Date(dateOnly ? iso + "T00:00:00" : iso);
  if (!Number.isFinite(reset.getTime())) return "—";
  const days = Math.ceil((reset - now) / 86400000);
  const md = (reset.getMonth() + 1) + "月" + reset.getDate() + "日";
  return (days > 0 ? days + "天后重置" : days === 0 ? "今日重置" : "等待重置更新") + " · " + md;
}

function trafficChart(ui, id, data, state) {
  const billing = data.series || [];
  const heat = data.heat || [];
  const recent = data.recent?.length ? data.recent : heat.length ? heat.slice(-30) : billing;
  if (!data.ok && !data.lastSuccessTs && !heat.some(day => day.b > 0)) return null;
  const hasCycle = !!(data.resetISO && billing.length);
  const cycle = hasCycle && state.cards?.[id]?.mode === "cycle";
  const series = cycle ? billing : recent;
  const total = series.reduce((sum, day) => sum + day.b, 0);
  const period = cycle ? "本账期" : "近 " + series.length + " 天";
  const dailyBudget = data.totalGB * 1e9 / 30;
  return chart(ui, id, state, {
    title: "每日用量 · " + (cycle ? "账期 " : ""),
    series, heat, cycle: hasCycle ? cycle : undefined,
    barHeight: 72, detailWeight: 700, heatPaddingTop: 3,
    color: colors.green, total: {label: "估算总计 (" + period + ")：", value: bytes(total)},
    point(day, heatmap) {
      const point = {date: day.date, value: day.b, detail: dateLabel(day.date) + "：" + bytes(day.b)};
      if (!heatmap) point.color = dailyBudget > 0 && day.b > dailyBudget ? colors.red : colors.green;
      return point;
    }
  });
}

function trafficCard(ui, id, data, state) {
  const provider = providers[id];
  const ok = data.ok && [data.ratio, data.usedGB, data.remainGB, data.totalGB].every(validNumber);
  const ratio = ok ? clamp(data.ratio) : 0;
  const updated = data.ts ? new Date(data.ts * 1000) : null;
  const time = ok && updated ? clock(updated) + ":" + pad(updated.getSeconds()) : "—";
  const sub = data.sub ? data.sub.toUpperCase() + " · UPDATE " + time : "UPDATED " + time;
  const foot = (label, value, textAlign) => column([
    text(label, 7, ui.muted, {textAlign, tracking: .5}),
    text(value, 11, ui.ink, {textAlign})
  ], {flex: 1, gap: 2});
  const stale = staleWarning(ui, data);
  const header = row([
    column([
      text(data.label || provider.name, 14, ui.ink, {weight: 700, height: 15.4}),
      text(sub, 7, ui.muted, {tracking: .4, tooltip: sub})
    ], {flex: 1, gap: 3}),
    provider.logo ?
      {type: "image", src: provider.logo, width: provider.width, height: provider.height} :
      text("EQUAL DCDN", 9, ui.muted, {weight: 700, tracking: .6, height: 12})
  ], {align: "start", gap: 12});
  return card(ui, id, header, [
    [11, row([
      text(ok ? gb(data.usedGB) : "—", 36, ui.ink, {tracking: -1, weight: 700, height: 36}),
      text("GB", 15, ui.muted, {flex: 1}),
      text(ok ? Math.round(ratio * 100) + "%" : "—", 24, ok ? accent(ratio) : ui.muted, {weight: 700})
    ], {align: "end", gap: 7})],
    [8, ok && {type: "progress", value: ratio, gradient, stops, height: 20, frameWidth: 3,
      frameColor: ui.theme === "dark" ? "#FFFFFF1F" : ui.ink, track: ui.track, ticks: true}],
    [9, ok && row([
      foot("REMAINING", gb(data.remainGB) + " / " + gb(data.totalGB) + " GB", "left"),
      foot("NEXT RESET", resetText(data.resetISO, ui.now), "right")
    ], {gap: 4})],
    [9, stale || (!ok && !ui.loading && warning(data.error || "暂无用量数据"))],
    [9, trafficChart(ui, id, data, state)]
  ]);
}

function render(data, state, context) {
  const ui = presentation(data, context);
  return board(ui, data, "TRAFFIC", 700, "剩余流量",
    Object.keys(providers).map(id => trafficCard(ui, id, data[id] || {}, state)));
}

function onEvent(event, state) {
  return usageEvent(event, state, "traffic", Object.keys(providers));
}
