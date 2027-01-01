# JS 组件接口 v1

在菜单中选择“添加示例组件”，再点“打开组件目录…”。修改 `focus/index.js` 中的按钮文案、颜色、目标次数或 `onEvent`，保存后即可看到变化。示例源码见 [manifest.json](../Examples/focus/manifest.json) 和 [index.js](../Examples/focus/index.js)。

<img src="Screenshots/Focus.png" width="303" alt="只由脚本定义的专注计数器">

## 组件目录

每个组件占用一个一级目录。目录名与 `id` 一致，以英文字母或数字开头，其余仅允许英文字母、数字、下划线与短横线，最多 64 个字符。新建名为 `counter` 的目录，写入以下两个文件即可使用。

**manifest.json**

```json
{
  "id": "counter",
  "name": "计数器",
  "version": "1.0.0",
  "apiVersion": 1,
  "entry": "index.js",
  "width": 300,
  "scale": 1,
  "refreshSeconds": 900,
  "sources": [],
  "actions": [],
  "allowedURLs": []
}
```

**index.js**

```js
function render(data, state, context) {
  const n = state.count || 0;
  const dark = context.theme === "dark";
  return {
    type: "column", padding: 16, gap: 12, radius: 20,
    background: dark ? "#222422" : "#F3F3ED",
    children: [
      {type: "text", text: n + " / 10", size: 22, bold: true},
      {type: "progress", value: n / 10, height: 10, color: "#40884D"},
      {type: "button", id: "count", text: n < 10 ? "增加" : "重新开始",
       background: "#18472C", color: "#FFFFFF", radius: 9, height: 32}
    ]
  };
}
function onEvent(event, state) {
  const count = event.id === "count" ? ((state.count || 0) + 1) % 11 : 0;
  return {state: {count}};
}
```

`width` 是含内边距的逻辑宽度，范围为 120 至 1200。整体缩放 `scale` 在 0.5 至 2 之间。高度随内容自动计算，超出工作区后可以纵向滚动。内置组件采用 320 点内容宽度和两侧各 18 点边距，缩放 0.85 后约 303 点宽。每个脚本单独运行，只有内置的 `ai` 和 `traffic` 会预加载同级 `common.js`。

## 数据、状态和动作

- `render(data, state, context)` 返回一个根节点。空数据为 `{}`。一个来源时 `data` 为该来源的 JSON 对象，多来源时按来源 ID 索引。
- `context.now` 是 Unix 毫秒，采集器字段 `ts` 是 Unix 秒。`context.theme` 为 `light` 或 `dark`。`width`、`loading`、`error`、`sample` 分别表示逻辑宽度、是否采集中、错误文本和示例模式。
- `onEvent({type:"click", id}, state)` 可返回 `{state, action}`。未指定动作时只更新视图。每次渲染使用新的 JS 进程，不依赖全局变量持久化。交互状态保存在 `State/<组件 ID>/main.json`，内置对象的卡片状态使用 `state.cards[卡片 ID]`。当前每个目录创建一个默认实例。
- 可选动作必须列在 `actions` 中。刷新和取消分别为 `{type:"refresh", source:"local"}`、`{type:"cancel", source:"local"}`。打开网页为 `{type:"openURL", url:"https://example.org/"}`，需在 `allowedURLs` 中逐字列出该 HTTPS 地址。只有用户点击才能触发动作。
- `refreshSeconds` 范围为 30 至 86400 秒，调度粒度为 30 秒。休眠唤醒会检查已到期来源。普通刷新合并重复请求，取消或改换来源后旧结果不能覆盖新结果。

### 添加本地采集器

将下列字段并入 manifest，另在组件目录放置 `read.py`。脚本可以只写 `import json, time` 和 `print(json.dumps({"now": int(time.time())}))` 两行。需要把 `program` 改成实际存在的绝对路径。

```json
{
  "sources": [
    {"id": "local", "program": "/opt/homebrew/bin/python3", "arguments": ["-B", "read.py"]}
  ],
  "actions": ["refresh", "cancel"]
}
```

程序以组件目录为工作目录直接执行，标准输出必须是单个 JSON 对象。采集命令以当前用户的权限运行，能够访问文件和网络。应用会显示实际程序、参数和目录，默认拒绝，重载组件或退出后授权失效。不要在参数、JS 或 manifest 中保存凭据。私有命令的输出整体交给本组件，务必自行删去敏感字段。内置采集器由宿主限定并筛选展示数据，普通组件不能借用其数据源。

## 控件

| type | 主要属性和行为 |
| --- | --- |
| `row`、`column`、`stack` | 水平、垂直、叠放。用 `children` 存放子节点，`gap` 控制间隔，`align` 可设为 `start`、`center`、`end`。子节点可用 `alignSelf` 单独指定对齐方式。 |
| `spacer` | 默认分配剩余空间，也可指定宽或高。 |
| `scroll` | 指定 `height`，内部按列排布并纵向滚动。 |
| `text`、`button` | `text`、`font`、`size`、`weight`、`bold`、`tracking`、`color`、`textAlign`。按钮还支持 `trailingText`、`hoverColor`、`hoverUnderline`、`selected` 与等待状态 `spin`。选中项悬停时保留原文字色。 |
| `image` | `src` 只能是组件目录的本地文件名。支持 PNG、JPEG 和不含外链、脚本等内容的简单 SVG。单文件不超过 4 MiB。 |
| `shape` | `shape` 可取 `triangle`、`rect` 或 `divider`。 |
| `progress` | `value` 和可选的时间标记 `pace` 均为 0 至 1。`ticks` 开启四分位刻度。`track`、`frameColor`、`frameWidth` 控制轨道和边框。 |
| `barChart`、`heatmap` | `points` 按日期升序，单项如 `{date:"2027-01-01", value:12, detail:"1 月 1 日 · 12 GB", lines:[{name:"流量", value:"12 GB"}]}`。支持逐点颜色和热力透明度 `opacity`。柱图可设 `limit`、`startLabel`、`endLabel`。横拖和详情由原生视图处理。 |

通用属性包括 `id`、`width`、`height`、`padding`、`radius`、`background`、`flex`、`hidden`、`tooltip`。内边距可用单值或 `[垂直, 水平]`。颜色使用 `#RRGGBB` 或 `#RRGGBBAA`。进度条和柱图允许 `gradient` 颜色数组及对应的 `stops` 位置数组。按钮和图表必须提供稳定 ID。同一棵树内所有 ID 都应唯一。

### 字体和间距

`weight` 支持 100 至 900 的整数字重，优先于 `bold`。系统按可用字型匹配。内置组件使用 Futura，中文采用系统字体对应的字重。用 `height` 指定单行的行框高度，`tracking` 指定字间距。独立间距可以在行或列中插入固定宽或高的 `spacer`。

趋势标题采用字号 10、字重 400。图表的 `detailWeight` 控制日期明细标题字重。模型名和下方用量的字号分别为 12 和 11，行框高 15 和 14 点，两者间隔 1 点，相邻模型间隔 7 点。热力图的 `heatPaddingTop` 为格子留出悬停描边空间，内置 AI 用 2 点，Traffic 用 3 点。

### 汇总文字与模型明细

`text` 支持为后半段文字单独指定颜色和粗细。下例将时间范围设为辅助灰，数值设为加粗正文色。`emphasis.start` 与 JS 的 `String.length` 同样以 UTF-16 计数，需要落在完整字符的起点。

```js
const label = "估算总计 (近 30 天)：";
const summary = {
  type: "text", size: 11, text: label + "412.06 GB", color: "#9A9A9A",
  emphasis: {start: label.length, color: "#111111", bold: true}
};
```

`barChart` 和 `heatmap` 按当前选中日期的 `lines` 自动调整明细高度。完整行显示名称和数值，只有名称时使用紧凑提示，没有明细时不占行。超出屏幕的部分随整个组件滚动。热力图悬停使用独立的 1.5 点描边，不改变格内用量的颜色。

### 展开与模式切换

给纵向的 `column` 和标题按钮分别设置稳定的 `id`，标题按钮的 `disclosure` 传入展开状态布尔值。展开时把图表、切换按钮等放在标题后面，收起时只返回标题及其之前的内容。点击时，原生视图对标题下方的内容做高度裁剪，标题不会缩放。系统开启“减少动态效果”时直接切换。

模式按钮使用 `textAlign: "center"` 在按钮内按字形居中，模式组沿用左对齐。当前模式标记 `selected: true`。示例见 [共用图表脚本](../Widgets/common.js)。

切换图表时，原生控件仅对绘图区做 280 毫秒的淡入，保留当前日期及模型明细。鼠标进入新日期时，标题和首行模型从下方 5 点开始，260 毫秒内淡入，其余每行延迟 35 毫秒。整体高度仍按 300 毫秒调整。建议在图表后留至少 5 点空白，让最后一行能完整绘制上移过程。普通刷新或同一格内移动不会反复重播，系统开启“减少动态效果”时直接显示。

## 运行边界

脚本在一次性 JavaScriptCore 子进程中执行。宿主没有注入文件、命令、网络或 DOM API。每次执行最长 2 秒，输入上限 8 MiB，输出上限 2 MiB，状态上限 64 KiB。另有工作进程内存采样保护。节点总数不超过 640，最大深度为 18，单图最多 732 个数据点。脚本异常会显示文件及行列，并保留最后成功的界面。

这是面向本机可信脚本的接口。进程限时和无宿主桥接无法替代系统级安全沙箱。不要导入不可信命令。修改脚本后自动重新校验，如有需要也可从菜单手动重新载入。
