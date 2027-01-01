import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import test from "node:test";
import vm from "node:vm";

process.env.TZ = "Asia/Shanghai";
const read = file => readFileSync(new URL("../../Widgets/" + file, import.meta.url), "utf8");
const nodes = tree => [tree, ...(tree.children || []).flatMap(nodes)];
const byId = (tree, id) => nodes(tree).find(n => n.id === id);
const labels = tree => nodes(tree).map(n => n.text).filter(Boolean);
const bars = tree => nodes(tree).filter(n => n.type === "progress");

function widget(id) {
  const script = vm.createContext({});
  const manifest = JSON.parse(read(id + "/manifest.json"));
  const data = JSON.parse(read(id + "/sample.json"));
  for (const file of ["common.js", id + "/" + manifest.entry]) {
    vm.runInContext(read(file), script, {filename: file});
  }
  const context = {theme: "light", width: manifest.width, loading: false, now: data.ts * 1000};
  const click = (name, state = {}) => script.onEvent({type: "click", id: name}, state);
  const select = (...names) => names.reduce((s, id) => click(id, s).state, {});
  const render = (state = {}) => JSON.parse(JSON.stringify(script.render(data, state, context)));
  return {manifest, data, context, click, select, render};
}

for (const id of ["traffic", "ai"]) {
  test(id + " · manifest, native assets, dark mode, refresh and retry", () => {
    const {manifest, data, context, click, render} = widget(id);
    assert.equal(manifest.refreshSeconds, 900);
    assert.equal(manifest.width, 320 + 2 * 18);
    assert.equal(manifest.scale, .85);
    const tree = render();
    assert.equal(tree.background, "#F2EDE2");
    for (const image of nodes(tree).filter(n => n.type === "image")) {
      assert.ok(read(id + "/" + image.src).length > 0);
    }
    assert.equal(byId(tree, "cancel"), undefined);
    for (const type of ["refresh", "cancel"]) {
      assert.equal(click(type).action.source, id);
      assert.equal(click(type).action.type, type);
    }
    context.theme = "dark";
    context.loading = true;
    assert.equal(render().background, "#1C1C1E");
    assert.equal(byId(render(), "refresh").spin, true);
    assert.equal(byId(render(), "cancel").text, "取消");
    context.loading = false;
    context.error = "网络中断";
    assert.equal(byId(render(), "refresh").tooltip, "重试");
    assert.match(labels(render()).join(" "), /网络中断/);
    context.error = "已取消";
    assert.doesNotMatch(labels(render()).join(" "), /刷新失败/);
    context.error = "";
    context.now += 31 * 60 * 1000;
    assert.match(labels(render()).join(" "), /31分钟前.*已过期/);
    context.sample = true;
    assert.match(labels(render()).join(" "), /示例数据/);
    assert.ok(data.ts < context.now / 1000);
  });

  test(id + " · stable disclosure, aligned mode labels and hover contrast in both themes", () => {
    const {context, render, select} = widget(id);
    const pid = id === "ai" ? "claude" : "justmysocket";
    const modes = id === "ai" ? ["bar", "heat"] : ["bar", "cycle", "heat"];
    const section = state => byId(render(state), "trend." + pid);
    for (const [theme, ink, surface] of [["light", "#111111", "#FFFFFF"], ["dark", "#F5F5F7", "#2C2C2E"]]) {
      context.theme = theme;
      const collapsed = section();
      const heading = collapsed.children[2];
      assert.equal(collapsed.children.length, 3);
      assert.equal(heading.id, "toggle." + pid);
      assert.equal(heading.textAlign, "left");
      assert.equal(heading.hoverColor, ink);
      assert.equal(heading.disclosure, false);
      assert.equal(heading.trailingText, "▸");
      if (id === "ai") {
        const account = byId(render(), "account." + pid);
        assert.equal(account.hoverColor, ink);
        assert.equal(account.hoverUnderline, true);
        assert.equal(account.textAlign, "left");
      }
      for (const mode of modes) {
        const expanded = section(select(heading.id, mode + "." + pid));
        const [, , toggle, , row] = expanded.children;
        assert.equal(toggle.id, heading.id);
        assert.equal(toggle.disclosure, true);
        assert.equal(toggle.trailingText, "▾");
        assert.equal(toggle.hoverColor, ink);
        assert.equal(row.align, "center");
        assert.deepEqual(row.children.map(n => n.id), modes.map(key => key + "." + pid));
        for (const item of row.children) {
          const selected = item.id === mode + "." + pid;
          assert.equal(item.selected, selected);
          assert.equal(item.textAlign, "center");
          assert.equal(item.hoverColor, selected ? surface : ink);
          assert.notEqual(item.hoverColor, item.background);
          if (selected) assert.equal(item.color, item.hoverColor);
        }
      }
    }
  });

  test(id + " · measured WebKit typography and asymmetric chart margins", () => {
    const {render, select} = widget(id);
    const ai = id === "ai";
    const pid = ai ? "claude" : "justmysocket";
    const tree = render(select("toggle." + pid));
    const [title, subtitle] = tree.children.find(n => n.type === "row").children[0].children;
    assert.deepEqual([title.size, title.height, title.weight, title.tracking], [17, 23, ai ? 800 : 700, 1]);
    assert.deepEqual([subtitle.size, subtitle.height, subtitle.tracking], [9, 11.09375, .5]);
    assert.deepEqual(tree.padding, [16, 18]);
    assert.equal(tree.children[0].height, 2);
    const card = byId(tree, pid);
    assert.equal(card.children.at(-2).height, ai ? 8 : 9);
    const trend = byId(tree, "trend." + pid);
    const [rule, before, toggle, after, modes, above, plot, below, footer, inset, summary] = trend.children;
    assert.equal(rule.shape, "divider");
    assert.equal(footer.shape, "divider");
    assert.deepEqual([before.height, after.height, modes.gap, above.height, below.height, inset.height],
      [8, 6, 4, 7, 9, 8]);
    assert.deepEqual([toggle.size, toggle.weight, toggle.height], [10, 400, 15]);
    for (const mode of modes.children) {
      assert.deepEqual([mode.size, mode.weight, mode.tracking, mode.width, mode.height],
        [9, 700, .5, 36.90625, 17.09375]);
    }
    assert.deepEqual([plot.height, plot.detailWeight], ai ? [84, 800] : [72, 700]);
    assert.deepEqual([summary.size, summary.height, summary.weight, summary.emphasis.weight], [11, 14, 400, 800]);
    const hot = render(select("toggle." + pid, "heat." + pid));
    assert.equal(byId(hot, "heatmap." + pid).heatPaddingTop, ai ? 2 : 3);
    const label = value => nodes(card).find(n => n.text === value);
    if (ai) {
      const account = byId(card, "account.claude");
      assert.deepEqual([account.size, account.height, account.tracking], [10, 13, .2]);
      assert.deepEqual([label("会话").height, label("会话").weight], [22, 800]);
      assert.equal(label("Max").alignSelf, "start");
      assert.equal(label("Max").height, 20);
      const remaining = label("余量 72%");
      assert.equal(remaining.tracking, .3);
      assert.deepEqual(remaining.emphasis, {start: 3, color: "#111111", weight: 400});
    } else {
      assert.deepEqual([label("147.6").height, label("GB").height, label("30%").height], [36, 20, 32]);
    }
  });

  test(id + " · muted period label, bold primary total and theme-specific captions", () => {
    const {context, render, select} = widget(id);
    const keys = id === "ai" ? ["claude", "chatgpt", "gemini"] : ["justmysocket", "bandwagonhost", "equaldcdn"];
    const modes = id === "ai" ? ["bar", "heat"] : ["bar", "heat", "cycle"];
    for (const [theme, ink, muted] of [["light", "#111111", "#9A9A9A"], ["dark", "#F5F5F7", "#8E8E93"]]) {
      context.theme = theme;
      for (const mode of modes) {
        const tree = render(select(...keys.flatMap(key => ["toggle." + key, mode + "." + key])));
        const [title, stamp] = tree.children.find(n => n.type === "row").children[0].children;
        assert.equal(title.color, ink);
        assert.equal(stamp.color, muted);
        for (const key of keys) {
          const trend = byId(tree, "trend." + key);
          assert.equal(byId(trend, "toggle." + key).color, muted);
          const summary = trend.children.at(-1);
          const period = mode === "cycle" ? "本账期" : "近 30 天";
          const label = (key === "gemini" ? "总计" : "估算总计") + " (" + period + ")：";
          assert.equal(summary.color, muted);
          assert.ok(!summary.bold);
          assert.deepEqual(summary.emphasis, {start: label.length, color: ink, weight: 800, bold: true});
          assert.equal(summary.text.slice(0, summary.emphasis.start), label);
          assert.match(summary.text.slice(summary.emphasis.start), /^\d/);
          if (id === "traffic") {
            assert.equal(summary.tooltip, summary.text);
            assert.equal(nodes(byId(tree, key)).find(n => n.text === "GB").color, muted);
          }
        }
      }
    }
  });

  test(id + " · independently persisted chart selection, 30-day and 365-day bounds", () => {
    const {render, select, click} = widget(id);
    const keys = id === "ai" ? ["claude", "chatgpt", "gemini"] : ["justmysocket", "bandwagonhost", "equaldcdn"];
    assert.deepEqual(nodes(render()).filter(n => keys.includes(n.id)).map(n => n.id), keys);
    const state = select(...keys.map(key => "toggle." + key));
    const plotted = render(state);
    const allHeat = select(...keys.flatMap(key => ["toggle." + key, "heat." + key]));
    const heatTree = render(JSON.parse(JSON.stringify(allHeat)));
    const ids = nodes(heatTree).map(n => n.id).filter(Boolean);
    assert.equal(new Set(ids).size, ids.length);
    assert.ok(Buffer.byteLength(JSON.stringify(heatTree)) < 2 * 1024 * 1024);
    for (const key of keys) {
      const plot = byId(plotted, "barChart." + key);
      assert.equal(plot.points.length, 30);
      assert.deepEqual([plot.startLabel, plot.endLabel], ["12月3日", "1月1日"]);
      assert.ok(byId(heatTree, "toggle." + key).text.endsWith("365天"));
      const heatmap = byId(heatTree, "heatmap." + key);
      assert.equal(heatmap.points.length, 365);
      assert.equal(heatmap.points[0].date, "2026-01-02");
      assert.equal(heatmap.points.at(-1).date, "2027-01-01");
      assert.ok(heatmap.points.every(p => p.detail && (p.value > 0 ? p.opacity > 0 : p.opacity === 0)));
      assert.ok(plot.points.every((p, i) => p.value === heatmap.points[i + 335].value));
    }
    const changed = click("toggle." + keys[0], allHeat).state;
    assert.ok(!byId(render(changed), "heatmap." + keys[0]));
    assert.ok(byId(render(changed), "heatmap." + keys[1]));
    assert.ok(allHeat.cards[keys[0]].open);
  });
}

test("Traffic · display values, reset, budget and original billing period", () => {
  const {data, render, select} = widget("traffic");
  const state = select("toggle.justmysocket");
  const just = byId(render(state), "justmysocket");
  for (const value of ["147.6", "30%", "352.4 / 500 GB", "22天后重置 · 1月23日",
    "估算总计 (近 30 天)：412.06 GB"]) assert.ok(labels(just).includes(value));
  assert.equal(bars(just)[0].value, data.justmysocket.ratio);
  assert.ok(labels(byId(render(), "bandwagonhost")).includes("511.1 / 1181 GB"));
  assert.ok(labels(byId(render(), "equaldcdn")).includes("19 / 100 GB"));
  const billing = render(select("toggle.justmysocket", "cycle.justmysocket"));
  const points = byId(billing, "barChart.justmysocket").points;
  assert.equal(points.length, 31);
  assert.equal(points[0].date, "2026-12-23");
  assert.equal(points.at(-1).date, "2027-01-22");
  assert.ok(points.every(p => p.color === (p.value > 500e9 / 30 ? "#E63946" : "#3A9D5D")));
  data.justmysocket.resetISO = "2027-01-01";
  assert.ok(labels(render()).includes("今日重置 · 1月1日"));
});

test("Traffic · decimal byte boundaries and heatmap tied ranks", () => {
  const {data, render, select} = widget("traffic");
  const example = data.justmysocket;
  example.recent = example.heat = [0, 999, 1000, 1000, 1e6, 1e9].map((b, index) => ({
    date: "2026-12-0" + (index + 1), b
  }));
  const points = byId(render(select("toggle.justmysocket", "heat.justmysocket")), "heatmap.justmysocket").points;
  assert.deepEqual(points.map(p => p.detail.split("：")[1]), ["0 B", "999 B", "1.0 KB", "1.0 KB", "1.0 MB", "1.00 GB"]);
  assert.equal(points[2].opacity, points[3].opacity);
  assert.ok(Math.abs(points[2].opacity - (.14 + .86 * 2 / 5)) < 1e-9);
});

test("Traffic · missing, stale and real zero do not mask a working provider", () => {
  const {data, render} = widget("traffic");
  Object.assign(data.justmysocket, {ok: false, usedGB: 0, ratio: 0, error: "断网", lastSuccessTs: data.ts - 240});
  Object.assign(data.bandwagonhost, {stale: true, staleError: "暂时无法访问", ts: data.ts - 1200});
  Object.assign(data.equaldcdn, {usedGB: 0, ratio: 0, remainGB: 100});
  const tree = render();
  assert.equal(bars(byId(tree, "justmysocket")).length, 0);
  assert.match(labels(byId(tree, "justmysocket")).join(" "), /上次成功 4分钟前 · 断网/);
  assert.match(labels(byId(tree, "bandwagonhost")).join(" "), /57%.*已过期.*20分钟前/);
  assert.ok(labels(byId(tree, "equaldcdn")).includes("0%"));
  assert.equal(bars(byId(tree, "equaldcdn"))[0].value, 0);
});

test("AI · official windows, scoped limits, account allow-list, cache and countdown", () => {
  const {data, context, manifest, render, click} = widget("ai");
  data.claude.usage.scoped.push({name: "Hidden", pct: .49});
  data.chatgpt.usage.cached = true;
  const tree = render();
  const claude = byId(tree, "claude");
  assert.deepEqual(bars(claude).map(b => [b.value, b.pace]), [[.28, .55], [.73, .74], [.47, .74]]);
  for (const title of ["每周 Fable", "2h 15m 后重置 · 14:15", "1d 20h 后重置 · 1/3 08:00"]) {
    assert.ok(labels(claude).includes(title));
  }
  const codex = byId(tree, "chatgpt");
  assert.ok(labels(codex).includes("Codex"));
  assert.ok(labels(codex).includes("0%"));
  assert.match(labels(codex).join(" "), /缓存额度/);
  assert.deepEqual(bars(codex).map(b => b.value), [0, .89]);
  assert.ok(bars(codex).every(b => !("pace" in b)));
  for (const key of ["claude", "chatgpt", "gemini"]) {
    const {action} = click("account." + key);
    assert.equal(action.type, "openURL");
    assert.ok(manifest.allowedURLs.includes(action.url));
    assert.equal(action.url, data[key].accountUrl);
  }
  data.claude.accountUrl = "https://example.org";
  assert.ok(!byId(render(), "account.claude"));
  context.now += 30 * 1000;
  assert.ok(labels(render()).includes("2h 14m 后重置 · 14:15"));
  context.now += 135 * 60000;
  assert.ok(labels(render()).includes("等待额度更新"));
});

test("AI · missing Codex subscription never uses a token budget, Gemini is optional", () => {
  const {data, render} = widget("ai");
  delete data.gemini;
  delete data.chatgpt.usage;
  Object.assign(data.chatgpt, {ratio: .5, resetISO: data.claude.usage.session.resetISO});
  const tree = render();
  assert.ok(!byId(tree, "gemini"));
  assert.equal(bars(byId(tree, "chatgpt")).length, 0);
  assert.ok(labels(byId(tree, "chatgpt")).includes("每日趋势 · Mtok · 30天"));
  delete data.claude.usage;
  data.claude.stats.week = {limit_tokens: 1e9};
  assert.equal(bars(byId(render(), "claude")).length, 0);
});

test("AI · missing fees, mixed model prices and Gemini local token history", () => {
  const {data, render, select} = widget("ai");
  const state = select("toggle.claude", "toggle.chatgpt", "toggle.gemini");
  const tree = render(state);
  assert.ok(labels(tree).includes("估算总计 (近 30 天)：10.9B tokens · $1472.52"));
  assert.ok(labels(tree).includes("估算总计 (近 30 天)：1.0B tokens · $141.53"));
  assert.ok(labels(tree).includes("总计 (近 30 天)：36M tokens"));
  const gemini = byId(tree, "gemini");
  assert.doesNotMatch(JSON.stringify(gemini), /费用|\$/);
  assert.equal(bars(gemini).length, 0);
  data.claude.series.at(-1).cost = null;
  data.claude.series.at(-1).models = [
    {name: "A", tokens: 1500000, cost: 0}, {name: "B", tokens: 850000, cost: null}
  ];
  const card = byId(render(state), "claude");
  const point = byId(card, "barChart.claude").points.at(-1);
  assert.deepEqual(point.lines.map(l => l.value), ["1.5M tokens · $0.00", "850k tokens · 费用未提供"]);
  assert.match(point.detail, /费用未提供/);
  assert.match(labels(card).at(-1), /费用未提供/);
  assert.equal(byId(card, "barChart.claude").limit, 600e6);
});

test("AI · Gemini subscription and device history remain independent", () => {
  const {data, render, select} = widget("ai");
  data.gemini.usage = {session: {...data.claude.usage.session, pct: 35}};
  data.gemini.plan = "Pro";
  data.gemini.source = "antigravity";
  const card = byId(render(select("toggle.gemini", "heat.gemini")), "gemini");
  assert.deepEqual(bars(card).map(b => b.value), [.35]);
  assert.ok(labels(card).includes("Pro"));
  assert.doesNotMatch(JSON.stringify(card), /费用|\$/);
  delete data.gemini.usage;
  data.gemini.quotaWarning = "暂时无法获取订阅额度";
  const local = byId(render(select("toggle.gemini")), "gemini");
  assert.match(labels(local).join(" "), /暂时无法获取订阅额度/);
  assert.ok(byId(local, "barChart.gemini"));
});

test("AI · Codex usage remains visible when ccusage fails", () => {
  const {data, render} = widget("ai");
  Object.assign(data.chatgpt, {ok: false, error: "本地统计超时", unit: ""});
  assert.equal(byId(render(), "toggle.chatgpt").text, "每日趋势 · Mtok · 30天");
  delete data.chatgpt.series;
  const codex = byId(render(), "chatgpt");
  assert.deepEqual(bars(codex).map(b => b.value), [0, .89]);
  assert.match(labels(codex).join(" "), /本地统计超时/);
  assert.ok(!byId(codex, "toggle.chatgpt"));
});
