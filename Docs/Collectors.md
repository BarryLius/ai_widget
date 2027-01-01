# 本机采集、切换和回退

两份采集器均从 Übersicht 的实际工作区迁移，包含未提交的代码和测试。采集器只写入自己的数据目录。旧组件保持原样，试用阶段保留独立历史。

## 首次导入

在项目根目录执行。已有快照时只需运行 `verify`。它检查私有权限与每份文件的 SHA-256。重复执行 `snapshot` 会拒绝覆盖原记录。

```sh
python3 -B Scripts/migrate.py snapshot
python3 -B Scripts/migrate.py verify
python3 -B Scripts/import_state.py
```

默认来源为 `~/Library/Application Support/Übersicht/widgets/`，目标为 `~/Library/Application Support/AIWidget/`。原组件的工作区版本如下。

| 源目录 | Git HEAD | 快照文件数（含私有文件） |
| --- | --- | --- |
| `ai-usage.widget` | `953ec9c9e9a3fd8f3ab96c348e03e80a1bd6f412` | 13 |
| `traffic-usage.widget` | `eb50c869e4c981505e231a11787b6d70c52771de` | 7 |

- `Baseline/inventory.json` 记录原仓库版本、工作区状态、文件清单和摘要。`Baseline/` 含源文件、品牌图标、原有 AI 预览图和测试。跳过 Git 目录、临时文件、符号链接和 Python 缓存。
- `PrivateBaseline/` 单独保存导入时的本机历史、配置和额度缓存。运行副本在 `Data/ai/` 和 `Data/traffic/`。目录权限为 0700，数据文件为 0600。不要将整个支持目录复制进仓库或上传。
- `import_state.py` 只读原布局、展开状态和图表模式，成功后写入 `LegacyLayout.json`。有原生实例状态时优先使用已保存的原生状态。未找到可读布局时可手动拖动并调整各卡片。

## 采集接口

宿主通过 Python 3 的 `-B` 参数运行 `Collectors/{ai,traffic}/fetch-usage.py`，共用 `Collectors/storage.py`。`AIWIDGET_DATA_DIR` 和工作目录均指向对应数据目录。每次只向标准输出返回一个 JSON 对象，顶层 `ts` 与卡片 `ts` 为 Unix 秒，`asOf` 和 `date` 使用本地时间。配置不可读或文件锁冲突返回 `fatal`。单个来源失败时返回 `ok: false` 和脱敏的 `error`，零用量保留 `ok: true`。

每个数据目录使用非阻塞文件锁。历史和缓存先写同目录的 0600 临时文件，经同步后原子替换。失败时保留原文件。Python 只依赖标准库。宿主只把展示字段传入 JS，账户文件、登录凭证和查询参数不进入 JS。

### Traffic Usage

`Data/traffic/config.local.json` 可从旧组件导入。手工配置只需填写下列占位字段中的实际值。EqualDCDN 仅在会话有效时可用，过期后需在该服务重新登录并更新本机 cookie。

```json
{
  "justmysocket": {"url": "https://example.invalid/getbwcounter.php?service=SERVICE_ID&id=YOUR_ID"},
  "bandwagonhost": {"veid": "YOUR_VEID", "api_key": "YOUR_API_KEY"},
  "equaldcdn": {"cookie": "PHPSESSID=YOUR_PHPSESSID"}
}
```

三项请求并行，仅使用 HTTPS，执行证书校验，拒绝重定向。每次请求超时为 30 秒，网络异常最多尝试两次。只记录成功读数。`history.json` 沿用按服务分组的 `[{"t": 秒, "u": 累计字节}]`。保留 366 天，近 33 天保留全部读数，更早的按日取最后一次。读数下降沿用原逻辑，按重置后的累计量记入当天。缺少连续读数时，按天分配的流量仅为估算。

| 字段 | 口径 |
| --- | --- |
| `usedGB`、`remainGB`、`totalGB` | 按方案统一使用十进制 GB。旧版 EqualDCDN 使用 1024³，若需恢复旧换算，可在其配置内设 `"base": 1073741824`。 |
| `series` | 旧版账期，从上次重置日至下一重置日的前一天。EqualDCDN 使用套餐购买日至到期日前一天。 |
| `recent`、`heat` | 截至今天近 30 天、近 365 天。数组元素为 `date` 与每日字节数 `b`。 |
| `lastSuccessTs` | 上一条有效读数的 Unix 秒。没有记录时为空，失败不新增读数。 |

### AI Usage

- Claude Code 默认读取 `~/Downloads/claude_useage/claude_code_account.json`。订阅窗口、模型额度和可用费用随账户快照更新。需由原有工具继续生成该快照。快照在独立只读线程上读取。macOS 可能暂停打开文件以等待授权，宿主最多为这一步额外等待到本轮采集的第 15 秒，超时后其余来源继续展示。授权完成后可手动刷新。
- Codex 沿用 `chatgpt` 键。额度来自本机登录信息、会话日志与 `Data/ai/.usage-cache-codex.json`。匹配账户指纹与套餐后才使用缓存。退出登录时不再显示本机残留的订阅额度，采集中切换账户会丢弃该次混合结果。月度及每日统计由短时 Node 进程读取本机日志。未提供费用时返回 `null`。
- Gemini 优先读取本机 Antigravity 的额度和记录，回退到 Gemini CLI 本地会话。设备历史与账户额度分别处理，费用保持未知。若无需此卡，可在 `Data/ai/config.local.json` 配置 `{"gemini":{"enabled":false}}`。同一文件可设置 `claude.account_file`、`gemini.data_dir` 和 `gemini.antigravity_account`，只接受指定字段。

本机实测 Homebrew 的 Python 3.15.3、Node v26.15.1、npx 11.21.3 与 ccusage 20.1.8。采集器先检查 `/opt/homebrew/lib/node_modules/ccusage` 和 `~/.npm/_npx/*/node_modules/ccusage` 的版本，使用 `/opt/homebrew/bin/node` 执行匹配的 `src/cli.js`。两次命令分别调用 `codex monthly --json --offline` 与 `codex daily --json --offline`，每次最多 120 秒。找不到对应版本时仅尝试 `/opt/homebrew/bin/npx --offline --yes=false ccusage@20.1.8`。首次运行不会自动下载。新机器需要此功能时可自行执行下面的命令，确认安装提示后会从 npm 获取指定版本。

```sh
/opt/homebrew/bin/npx ccusage@20.1.8 --version
```

## 正式切换

先退出 AIWidget 并暂停 Übersicht 的两个采集器，等待当前任务结束。预览后执行同步，再只打开原生应用。旧脚本不使用新文件锁，操作期间应保持停止。

```sh
python3 -B Scripts/migrate.py sync
python3 -B Scripts/migrate.py sync --apply
```

同步先备份试用数据，移出旧版展示缓存，再把旧版流量历史、流量配置和可用的 Codex 额度缓存复制到 `Data/`。`Cutover.json` 记录切换时间。切换后重复同步会被拒绝，避免覆盖新增读数。

## 回退

退出原生应用，保持旧组件停止。预览新增读数数量后执行合并，再恢复旧组件。

```sh
python3 -B Scripts/migrate.py rollback
python3 -B Scripts/migrate.py rollback --apply
```

仅 `rollback --apply` 会写入旧版流量历史。它先在 `Backups/` 备份旧历史，仅合并切换后有效的新读数，按服务和时间戳去重，冲突保留旧值。成功后归档切换标记。不会覆盖旧版凭证、代码或 AI 账户文件。

## 离线回归

```sh
python3 -B -m unittest discover -s Collectors/ai
python3 -B -m unittest discover -s Collectors/traffic
python3 -B -m unittest discover -s Scripts
```

共 142 项 Python 测试，包含 AI 120 项、流量 14 项和迁移与布局 8 项。原 AI 的 113 项测试保留，另覆盖账户切换、未知价格、命令限制和来源隔离。流量测试覆盖跨月、闰年、重置、断网、时钟回拨、缺失与零值、保留策略、并发和中断写入。同步与回退测试全部在临时目录内完成。迁移时还使用相同脱敏样例对比了旧版 AI 三种来源，并对本地历史副本核对三项服务的账期、近 30 天、近 365 天和保留策略。
