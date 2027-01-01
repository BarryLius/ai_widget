# AIWidget

**简体中文** · [English](README.en.md)

AIWidget 是一款 macOS 菜单栏应用，在桌面上显示 AI 订阅额度和网络流量。两组组件可以独立摆放，随系统切换浅色和深色外观。

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/Screenshots/AI-dark.png">
        <img src="Docs/Screenshots/AI.png" width="303" alt="AI Usage 的额度进度条和每日 token 热力图">
      </picture>
    </td>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/Screenshots/Traffic-dark.png">
        <img src="Docs/Screenshots/Traffic.png" width="303" alt="Traffic Usage 的流量余量和近 30 天柱状图">
      </picture>
    </td>
  </tr>
</table>

## 功能

- **AI Usage** 显示 Claude Code、Codex 和可选的 Gemini 用量。查看会话和每周额度、重置倒计时，以及各模型每天的 token 用量。数据源提供费用时，还可查看费用估算。
- **Traffic Usage** 显示 JustMySocket、BandwagonHost 和 EqualDCDN 的已用流量、剩余额度与重置日期。可切换近 30 天、当前账期和 365 天热力图。
- **交互图表** 点击“每日趋势”或“每日用量”展开图表。横向拖动查看历史，悬停查看当天明细。应用会记住每张卡片的展开状态和图表模式。
- **桌面布局** 拖动标题或卡片空白处移动组件。通过菜单栏开启点击穿透、临时置顶，或将组件移到当前屏幕。
- **自动刷新** 每 15 分钟采集一次，每 30 秒更新倒计时。点右上角红色按钮可单独刷新，采集中可取消。缺失数据用破折号表示，过期数据会标出时间或警告。

## 快速开始

需要 macOS 14 或更高版本及包含 macOS SDK 的 Swift 工具链。采集器使用 Python 3，Codex 统计和 JavaScript 测试需要 Node.js。

在项目根目录构建应用并用示例数据预览。示例模式使用独立的 `Preview` 目录，不启动采集器。

```sh
./Scripts/build.sh
open -n .build/AIWidget.app --args --sample
```

配置好数据源后，执行 `open .build/AIWidget.app` 启动正常模式。应用使用本地临时签名，未进行分发公证。启动后可从菜单栏管理组件。

## 数据源

配置和历史记录保存在 `~/Library/Application Support/AIWidget/`，以下相对路径均以该目录为起点。请勿把凭据或使用记录提交到仓库。

- **Claude Code** 默认读取 `~/Downloads/claude_useage/claude_code_account.json`。允许应用访问“下载”文件夹后刷新即可。也可在 `Data/ai/config.local.json` 中设置 `claude.account_file` 指向其他快照。
- **Codex** 从本机会话读取订阅额度，使用本地安装或缓存的 `ccusage` 20.1.8 统计 token 和费用。缺少对应版本时不会自动下载。
- **Gemini** 读取本机 Antigravity 或 Gemini CLI 的用量记录。在 `Data/ai/config.local.json` 中设置 `{"gemini":{"enabled":false}}` 可隐藏该卡片。
- **网络流量** 在 `Data/traffic/config.local.json` 中填写 JustMySocket 的用量查询地址（`justmysocket.url`）、BandwagonHost 的接口凭据（`bandwagonhost.veid` 和 `bandwagonhost.api_key`）以及 EqualDCDN 的会话 Cookie（`equaldcdn.cookie`）。

## 自定义组件

应用使用 Swift、AppKit 和 Core Graphics 绘制界面，通过 JavaScriptCore 运行组件脚本。首次启动会将[内置组件](Widgets/)复制到 `~/Library/Application Support/AIWidget/Widgets/`，保留已有文件。

在菜单栏选择“添加示例组件”，再点“打开组件目录…”。编辑“今日专注”的 [focus/index.js](Examples/focus/index.js)，保存即可更新配色、布局和按钮行为。详见 [JavaScript 组件接口](Docs/WidgetAPI.md)。

## 测试

```sh
./Scripts/test.sh
./Scripts/test.sh -c release
```
