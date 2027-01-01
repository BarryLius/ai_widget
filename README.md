# AIWidget

**English** · [简体中文](README.zh-CN.md)

AIWidget is a macOS menu bar app that shows AI quotas, token usage, and network traffic in interactive desktop widgets. It follows your Mac’s light or dark appearance. You can customize each widget with JavaScript.

<table>
  <tr>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/Screenshots/AI-dark.png">
        <img src="Docs/Screenshots/AI.png" width="303" alt="AI Usage with quotas and a daily token heatmap">
      </picture>
    </td>
    <td width="50%" align="center" valign="top">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="Docs/Screenshots/Traffic-dark.png">
        <img src="Docs/Screenshots/Traffic.png" width="303" alt="Traffic Usage with remaining data and a 30-day bar chart">
      </picture>
    </td>
  </tr>
</table>

## Using the widgets

- **AI Usage** tracks Claude Code, Codex, and optionally Gemini. Check session and weekly limits, reset countdowns, daily token counts, and costs when available.
- **Traffic Usage** shows used and remaining data, plan totals, and reset dates for JustMySocket, BandwagonHost, and EqualDCDN. Switch between the last 30 days, the current billing cycle, and a 365-day heatmap.
- **Charts** expand when you click the daily trend or usage row. Drag horizontally to browse earlier dates and hover over a day for details, including a breakdown by model.
- **Layout** is saved automatically. Drag a title or an empty area of a card to move the widget. Use the menu bar to let clicks pass through, temporarily keep widgets on top, or move them to the current display.
- **Refresh** runs every 15 minutes. Relative times update every 30 seconds. Click the red button to refresh a widget manually. You can cancel a refresh in progress. Hiding a widget pauses its collectors. A dash indicates missing data, and stale readings carry a warning or timestamp.

## Build and run

AIWidget requires macOS 14 or later. Building requires a Swift toolchain with the macOS SDK. The build script signs the app locally with an ad hoc signature. The app has not been notarized for distribution.

Run these commands from the repository root to try the widgets with sample data. Sample mode uses a separate `Preview` directory and skips all collectors.

```sh
./Scripts/build.sh
open -n .build/AIWidget.app --args --sample
```

To use your own data, configure the sources below and launch the app normally. Quit any instance in the same mode before launching a new build.

```sh
open .build/AIWidget.app
```

## Data sources

The collectors use Python 3. Configuration files live under `~/Library/Application Support/AIWidget/`. Keep credentials and usage history out of the repository.

- **Claude Code** — AIWidget reads your account snapshot from `~/Downloads/claude_useage/claude_code_account.json` by default. Allow access to Downloads when macOS prompts you. Refresh AI Usage after granting access. To use another snapshot, set `claude.account_file` in `Data/ai/config.local.json`.
- **Codex** — AIWidget reads quota information from local sessions and briefly runs `ccusage` 20.1.8 with Node.js to calculate token usage and costs. AIWidget does not download missing packages automatically.
- **Gemini** uses local Antigravity or Gemini CLI data. To hide the card, set `{"gemini":{"enabled":false}}` in `Data/ai/config.local.json`.
- **Traffic Usage** reads `Data/traffic/config.local.json`. Set `justmysocket.url` to the usage URL, `bandwagonhost.veid` and `bandwagonhost.api_key` to your API credentials, and `equaldcdn.cookie` to a valid session cookie.

## Customize your widgets

Swift runs widget scripts through JavaScriptCore. AppKit and Core Graphics draw the windows, controls, and charts.

On first launch, AIWidget copies the built-in [widget templates](Widgets/) to `~/Library/Application Support/AIWidget/Widgets/`. Choose **添加示例组件** (Add Sample Widget) to try the [focus counter](Examples/focus/index.js). Then choose **打开组件目录…** (Open Widgets Folder) and edit `focus/index.js` to change the goal, colors, or button actions. Changes reload when you save. Rebuilding preserves your edits.

See the [JavaScript widget API](Docs/WidgetAPI.md) for examples and the full control reference in Chinese.

## Tests

Run the Swift, Python, and Node.js test suites in parallel from the repository root.

```sh
./Scripts/test.sh
./Scripts/test.sh -c release
```
