// Shared presentation for the two migrated Übersicht widgets. No timers or I/O.
const colors = {
  green: "#3A9D5D", yellow: "#F4C430", orange: "#F08A1F", red: "#E63946", blue: "#1D4E89"
};
const gradient = [colors.green, colors.yellow, colors.orange, colors.red];
const stops = [0, 0.4, 0.65, 0.85];
const accent = r => gradient[r >= .85 ? 3 : r >= .65 ? 2 : r >= .4 ? 1 : 0];
const clamp = r => Math.max(0, Math.min(1, r));
const validNumber = n => Number.isFinite(n) && n >= 0;
const pad = n => String(n).padStart(2, "0");
const clock = t => pad(t.getHours()) + ":" + pad(t.getMinutes());
const dateLabel = iso => {
  const [, month, day] = iso.split("-");
  return Number(month) + "月" + Number(day) + "日";
};

function ago(ts, now) {
  if (!ts) return "暂无记录";
  const minutes = Math.floor((now / 1000 - ts) / 60);
  if (minutes < 1) return "刚刚";
  return minutes < 60 ? minutes + "分钟前" : Math.floor(minutes / 60) + "小时前";
}

function presentation(data, context) {
  const dark = context.theme === "dark";
  return {
    ...context,
    now: context.sample && data.ts ? data.ts * 1000 : context.now,
    paper: dark ? "#1C1C1E" : "#F2EDE2",
    card: dark ? "#2C2C2E" : "#FFFFFF",
    ink: dark ? "#F5F5F7" : "#111111",
    muted: dark ? "#8E8E93" : "#9A9A9A",
    track: dark ? "#3A3A3C" : "#F2EDE2",
    line: dark ? "#FFFFFF1F" : "#0000001A"
  };
}

// WebKit line boxes in CSS pixels before the original 0.85 scale. The compact
// title and numeric rows override these with their explicit CSS line-height.
const lineHeight = {7: 9, 9: 11.09375, 10: 13, 11: 14, 15: 20, 17: 23, 24: 32};
const text = (value, size, color, props) =>
  ({type: "text", text: value, size, height: lineHeight[size], color, weight: 400, ...props});
const button = (id, value, size, color, props) =>
  ({...text(value, size, color, props), type: "button", id});
const row = (children, props) => ({type: "row", align: "center", children: children.filter(Boolean), ...props});
const column = (children, props) => ({type: "column", children: children.filter(Boolean), ...props});
const divider = ui => ({type: "shape", shape: "divider", height: 1, color: ui.line});
const space = height => ({type: "spacer", height});
// Each optional row owns its top margin, so hiding it leaves no empty gap.
const card = (ui, id, header, rows) => column([
  header, ...rows.flatMap(([margin, item]) => item ? [space(margin), item] : [])
], {id, background: ui.card, radius: 18, padding: [13, 15]});
const warning = (message, size = 9) =>
  text("⚠ " + message, size, colors.red, {tooltip: message, weight: 700, tracking: .3});

function board(ui, data, title, titleWeight, subtitle, cards) {
  const outdated = !ui.sample && data.ts && ui.now / 1000 - data.ts > 1800;
  const status = ui.loading ? "读取中…" : ui.error === "已取消" ? "已取消" : ui.error || data.fatal ? "刷新失败" :
    ui.sample ? "示例数据" : outdated ? "数据已过期" : subtitle;
  const time = [data.date, data.asOf].filter(Boolean).join(" · ");
  const stamp = time && !ui.sample ? time + " (" + ago(data.ts, ui.now) + ")" : time;
  const header = row([
    column([
      text(title, 17, ui.ink, {tracking: 1, weight: titleWeight}),
      text([stamp, status].filter(Boolean).join(" · "), 9, ui.muted, {tracking: .5})
    ], {flex: 1, gap: 2}),
    ui.loading && button("cancel", "取消", 10, ui.ink, {height: 22, width: 32}),
    {type: "shape", shape: "triangle", width: 18, height: 18, color: colors.blue},
    {type: "shape", shape: "rect", width: 16, height: 16, radius: 4, color: colors.yellow},
    button("refresh", "↻", 11, "#FFFFFF", {
      background: ui.error ? "#B22230" : colors.red, spin: ui.loading, weight: 800, font: "system",
      width: 16, height: 16, radius: 8, tooltip: ui.loading ? "正在刷新" : ui.error ? "重试" : "刷新"
    })
  ], {gap: 6});
  const error = !ui.loading && (ui.error || data.fatal);
  return column([
    space(2), header, space(14),
    error && warning(error + " · 点 ↻ 重试"), error && space(14),
    column(cards, {gap: 11})
  ], {background: ui.paper, radius: 22, padding: [16, 18]});
}

function staleWarning(ui, source) {
  if (source.stale) {
    return warning("已过期 · " + ago(source.ts, ui.now) + " · " + (source.staleError || "刷新失败"));
  }
  if (!source.ok && source.lastSuccessTs) {
    return warning("上次成功 " + ago(source.lastSuccessTs, ui.now) + " · " + (source.error || "无数据"));
  }
  return null;
}

// Equal readings get the same mid-rank opacity, preserving contrast when a single day spikes.
function shadeHeatmap(points) {
  const values = points.map(p => p.value).filter(v => v > 0).sort((a, b) => a - b);
  const opacity = new Map();
  for (let i = 0; i < values.length;) {
    let end = i + 1;
    while (values[end] === values[i]) end++;
    opacity.set(values[i], values.length === 1 ? 0.85 : 0.14 + 0.86 * (i + end) / (2 * values.length));
    i = end;
  }
  for (const point of points) point.opacity = opacity.get(point.value) || 0;
}

function chart(ui, pid, state, {title, series, heat, point, color, limit, total, note, cycle,
                                barHeight, detailWeight, heatPaddingTop}) {
  if (!series.length) return null;
  const {open, mode} = state.cards?.[pid] || {};
  const heatmap = mode === "heat";
  const days = heatmap && heat?.length ? heat : series;
  const section = {id: "trend." + pid};
  const toggle = button("toggle." + pid, title + days.length + "天", 10, ui.muted, {
    textAlign: "left", hoverColor: ui.ink, disclosure: !!open,
    trailingText: open ? "▾" : "▸", height: 15
  });
  const heading = [divider(ui), space(8), toggle];
  if (!open) return column(heading, section);

  const segmented = (key, title, selected) => button(key + "." + pid, title, 9,
    selected ? ui.card : ui.muted, {
      selected, textAlign: "center", hoverColor: selected ? ui.card : ui.ink,
      background: selected ? ui.ink : ui.track, width: 36.90625, height: lineHeight[9] + 6,
      radius: 6, weight: 700, tracking: .5
    });
  const points = days.map(day => point(day, heatmap));
  if (heatmap) shadeHeatmap(points);
  const chartType = heatmap ? "heatmap" : "barChart";
  const plot = {type: chartType, id: chartType + "." + pid, points, color, detailWeight};
  if (heatmap) {
    plot.heatPaddingTop = heatPaddingTop;
  } else {
    plot.height = barHeight;
    plot.startLabel = dateLabel(points[0].date);
    plot.endLabel = dateLabel(points[points.length - 1].date);
    if (limit > 0) Object.assign(plot, {limit, gradient, stops});
  }

  const summary = total.label + total.value;
  return column([
    ...heading,
    space(6), row([
      segmented("bar", "柱状", !heatmap && !cycle),
      cycle !== undefined && segmented("cycle", "账期", !heatmap && cycle),
      segmented("heat", "热力", heatmap)
    ], {gap: 4}),
    space(7), plot,
    space(9), divider(ui),
    space(8), text(summary, 11, ui.muted, {
      emphasis: {start: total.label.length, color: ui.ink, weight: 800, bold: true},
      tooltip: note || summary
    })
  ], section);
}

function usageEvent(event, state, source, providers) {
  if (event.type !== "click") return {state};
  if (event.id === "refresh" || event.id === "cancel") {
    return {state, action: {type: event.id, source}};
  }
  const [kind, id] = event.id.split(".");
  if (!providers.includes(id)) return {state};
  const card = {...state.cards?.[id]};
  if (kind === "toggle") card.open = !card.open;
  else if (kind === "heat" || kind === "bar" || (kind === "cycle" && source === "traffic")) {
    card.mode = kind;
  } else return {state};
  return {state: {...state, cards: {...state.cards, [id]: card}}};
}
