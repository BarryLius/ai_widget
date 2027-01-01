// 只改这个文件并保存即可调整布局、目标和按钮行为。
const goal = 8;
function render(data, state, context) {
  const done = state.done || 0;
  const dark = context.theme === "dark";
  const paper = dark ? "#202722" : "#F7F9EB";
  const ink = dark ? "#F7F9EB" : "#1C4835";
  const accent = dark ? "#BDDE80" : "#337958";
  return {type: "column", background: paper, radius: 22, padding: 20, gap: 14, children: [
    {type: "row", align: "center", children: [
      {type: "text", text: "今日专注", color: ink, size: 18, bold: true, flex: 1},
      {type: "text", text: done + " / " + goal, color: ink, size: 22, bold: true}
    ]},
    {type: "progress", value: done / goal, color: accent, track: dark ? "#435048" : "#DFEACF", height: 10},
    {type: "row", gap: 12, children: [
      {type: "button", id: "advance", text: done === goal ? "已达成" : "完成一次",
       flex: 1, height: 34, radius: 12, background: ink, color: paper, size: 14, bold: true},
      {type: "button", id: "reset", text: "重置", width: 56, height: 34, color: ink, size: 13}
    ]}
  ]};
}
function onEvent(event, state) {
  const done = event.id === "reset" ? 0 : Math.min(goal, (state.done || 0) + 1);
  return {state: {done}};
}
