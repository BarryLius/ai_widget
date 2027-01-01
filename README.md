# AIWidget

用 Swift、AppKit 和 JavaScriptCore 实现的 macOS 菜单栏应用。AI Usage、Traffic Usage 和示例组件均由外部 JS 描述，窗口、按钮、进度条和图表由 AppKit 与 Core Graphics 绘制。不需要 Übersicht 或常驻 Node 服务。

<p>
  <img src="Docs/Screenshots/AI.png" width="303" alt="AI Usage 热力图，示例数据">
  <img src="Docs/Screenshots/Traffic.png" width="303" alt="Traffic Usage 柱状图，示例数据">
</p>

## 本机运行

从源码运行时，先按下方[开发与验证](#开发与验证)构建，再打开 `.build/AIWidget.app`。应用仅显示菜单栏图标。初次启动将内置 JS 复制到 `~/Library/Application Support/AIWidget/Widgets/`，已有文件保留。菜单中的“打开组件目录…”可直接定位到可编辑副本。

- 拖动标题或卡片空白处移动窗口。状态按组件、实例和卡片保存。横拖图表查看更早的日期，悬停显示当天的读数和模型明细。
- 点击每日趋势行展开或折叠。流量卡可切换近 30 天、账期和 365 天热力图。配额 0% 有明确数字，空缺显示破折号。过期卡片标有时间或警告。
- 右上角红色圆钮刷新当前组件，采集中可取消。默认每 15 分钟采集一次，30 秒更新相对时间。隐藏组件会停掉该组件的采集。
- 菜单可切换点击穿透、临时置顶、移到当前屏幕和恢复旧版布局。旧应用仍运行时，首次启动尽量避开旧组件，保留原有展开偏好。
- Claude 默认读取 `~/Downloads/claude_useage/claude_code_account.json`。独立运行时需由用户在 macOS 授权框允许访问“下载”文件夹。等待超过 15 秒时，其余数据照常显示，允许后点 AI Usage 刷新。也可以在私有配置里指定另一份有权限读取的快照。
- Codex 统计使用本机缓存的 ccusage 20.1.8，采集时会短暂启动 Node。没有匹配版本时不静默下载。Gemini 可在本地配置中关闭。

## 开发与验证

在项目根目录执行。需要带 macOS SDK 的 Swift 工具链、Python 3 和 Node。SwiftPM 不需要下载第三方包。部署目标设为 macOS 14，实际验证环境为 Apple Silicon 上的 macOS 27.3.1。应用使用本地临时签名，未进行分发公证。

```sh
./Scripts/build.sh
open .build/AIWidget.app

# 使用脱敏数据和独立的 Preview 目录，不运行采集器
open -n .build/AIWidget.app --args --sample

# 并行运行 Swift、Python、Node 测试
./Scripts/test.sh
./Scripts/test.sh -c release
```

应用包和本机采样日志不随源码发布。打开新构建前先退出同模式的旧进程。内置组件的源码模板在 `Widgets/`。开发时编辑菜单打开的目录即可热更新，重新编译不会覆盖用户修改的 JS。

从 Übersicht 迁移时，先按下列说明导入快照。正式同步与回退默认只预演。全新安装可以直接配置本机采集器，也可以使用示例模式。

- [采集、切换及回退](Docs/Collectors.md)
- [JavaScript 组件接口](Docs/WidgetAPI.md)
- [迁移与实测记录](Docs/Validation.md)
- [本机性能采样方法](Docs/Validation.md#复核入口)
