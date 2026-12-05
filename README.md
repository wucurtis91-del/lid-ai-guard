# 合盖 AI 守护 LidAIGuard

> MacBook: keep the Mac awake with the lid closed **only while an AI agent is working**, turn the built-in screen off right away, and let the Mac sleep again after the work is done. English summary at the bottom.

晚上让 AI（Claude、Codex、Antigravity 等）跑长任务，又想合上盖子防烧屏、省得屏幕一直亮？macOS 默认合盖就睡，AI 跟着停；Amphetamine 一类工具又是"一直不睡"，跑完了还醒着。

这个小程序只在 **AI 真的在干活** 时挡住合盖睡眠：

| 情况 | 结果 |
|---|---|
| 合盖、没有 AI 在跑 | 跟平常一样立刻睡（不插手） |
| 合盖、AI 在跑 | 内屏马上熄灭，电脑不睡，AI 接着跑 |
| AI 跑完 | 再等 2 分钟宽限，盖子还合着就让电脑睡 |
| 用电池、电量 ≤ 15% | 不再撑着，照常睡 |
| 合盖接着外接显示器 | 不插手，交给 macOS 自带的合盖模式 |

在 Apple Silicon MacBook（macOS 27）上实测过：插电合盖、用电池合盖、合盖时有别的软件改电源设置，三种情况电脑都保持醒着，AI 跑完后自己睡下。

## 怎么算"AI 在跑"

守护程序每 2 秒看一次系统里的防睡眠断言（power assertion），下面任一条成立就算：

1. **Claude 桌面版**正在工作：它工作时会持有一个名为 `Electron` 的防睡眠断言；
2. **`claude` / `codex` 命令行**或 **Codex 桌面版**持有防睡眠断言；
3. 有 **`caffeinate`** 在跑。这也是手动开关：想合盖跑别的东西（下载、渲染），先运行 `caffeinate -i -t 3600`（撑 1 小时）；
4. **Antigravity** 有对话在跑：需要装下面的钩子。

想加别的程序，改 `Sources/main.swift` 顶部的 `busyRules`，重新运行 `./install.sh`。

## 安装

需要 Xcode 命令行工具（没有的话先 `xcode-select --install`）。

```bash
git clone https://github.com/wucurtis91-del/lid-ai-guard.git
cd lid-ai-guard
./install.sh
```

安装脚本会：

1. 把程序编译到 `~/Library/Application Support/LidAIGuard/`；
2. 系统里没有现成的免密规则时，装一条 `/etc/sudoers.d/lid-ai-guard`，**只放行** `pmset -a disablesleep 1` 和 `pmset -a disablesleep 0` 两条命令（这一步要输一次开机密码，原因见下面"原理"）；
3. 注册开机自动运行 `~/Library/LaunchAgents/local.lid-ai-guard.plist`。

看当前判断：

```bash
"$HOME/Library/Application Support/LidAIGuard/LidAIGuard" status
```

日志在 `~/Library/Logs/LidAIGuard.log`。

### Antigravity 钩子（可选）

在 `~/.gemini/config/hooks.json` 里加一项（把路径里的用户名换成你的），然后重启 Antigravity：

```json
"lid-ai-guard": {
  "PreInvocation": [
    { "type": "command", "command": "'/Users/你的用户名/Library/Application Support/LidAIGuard/agy-hook.sh' pre", "timeout": 5 }
  ],
  "PostToolUse": [
    { "matcher": "*", "hooks": [
      { "type": "command", "command": "'/Users/你的用户名/Library/Application Support/LidAIGuard/agy-hook.sh' tool", "timeout": 5 }
    ] }
  ],
  "Stop": [
    { "type": "command", "command": "'/Users/你的用户名/Library/Application Support/LidAIGuard/agy-hook.sh' stop", "timeout": 5 }
  ]
}
```

对话开始时钩子写一个标记，每次调用工具时刷新，这一轮结束时删掉；超过 90 分钟没刷新的标记会被当成失效。

## 原理

- **为什么要免密规则**：macOS 有一个不用权限就能调的"合盖不睡"开关（IOPMrootDomain 的 `kPMSetClamshellSleepState`），但系统的电源服务 powerd 一遇到插拔电源、换显示器、某些断言变化，就会把它改回去。合盖那一刻要是刚好被改回去，电脑当场就睡了（实测踩过）。系统级的 `pmset disablesleep` 不会被 powerd 改，但要 root，所以装一条只放行这两条命令的免密规则。Amphetamine Enhancer 的 Power Protect 用的也是同样的办法；如果你装过它，系统里已经有等效规则，安装脚本会直接用，不再另装。
- **没有免密规则时**：退回用上面那个开关，每 2 秒重设一次。大多数时候能用，但插拔电源、换显示器之后马上合盖，仍可能睡着。
- **熄屏**：MacBook 合盖后内屏不一定会自己关（实测能一直亮着），所以 AI 在跑时一合盖就执行 `pmset displaysleepnow`，之后屏幕被唤醒还会再关。
- **防止永远不睡**：守护程序退出时（包括被 launchd 停掉）会把 `disablesleep` 关回去；意外崩溃后重启时，也会先检查并关掉残留的 `disablesleep`（Amphetamine 正在运行时除外）。
- **跟别的脚本配合**：挡着睡眠时会留一个标记文件 `~/Library/Application Support/LidAIGuard/blocking`，你自己的电源脚本可以看它在不在来让路。

## 已知问题

- **有的软件会把 `disablesleep` 关掉**：实测网易 UU 远程的系统助手每 5–10 分钟用 `pmset` 重写一次电源设置，会顺带把它关掉。守护程序每 0.25 秒检查一次，发现了马上打开回来（实测 0.26 秒恢复），合盖时模拟三次都没睡着。
- **AI 在跑时手动睡眠可能不生效**：挡着睡眠期间（以及 AI 停下后 2 分钟内），从苹果菜单选"睡眠"可能没用。
- **合盖放包里**：用电池时会一直撑到电量 15%，AI 跑久了机身会热。不想这样就把 `batteryFloorPercent` 调高，或者在 `tick()` 里改成用电池时不撑。
- 宽限时间、电量下限等都在 `Sources/main.swift` 顶部，改完重新 `./install.sh`。

## 卸载

```bash
./uninstall.sh
```

会停掉并删掉守护程序和开机自动运行，以及安装脚本装的免密规则（不会动别的软件装的规则）。用过 Antigravity 钩子的话，把 `hooks.json` 里的 `lid-ai-guard` 一项删掉。

---

## English summary

LidAIGuard is a tiny launchd agent for MacBooks. When the lid is closed **and an AI agent is busy** (Claude desktop app, `claude`/`codex` CLIs, Codex, `caffeinate`, or Antigravity via hooks), it keeps the Mac awake and turns the built-in display off immediately. Two minutes after the work stops it lets the Mac sleep. With the lid closed and nothing running, macOS behaves as usual. On battery it gives up at 15 %.

It uses `sudo -n pmset -a disablesleep 1/0` through a narrowly scoped sudoers rule that `install.sh` installs: only those two exact commands are allowed. The unprivileged clamshell-sleep switch (`kPMSetClamshellSleepState`) is not used by default, because powerd silently resets it on power-source and display changes. It is kept only as a fallback.

Install with `./install.sh`, check the current state with `LidAIGuard status`, read the log at `~/Library/Logs/LidAIGuard.log`, and remove everything with `./uninstall.sh`.

## License

MIT
