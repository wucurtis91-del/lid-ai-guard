#!/bin/bash
# 卸载「合盖 AI 守护」：停掉并移除开机自动运行，删掉程序文件；本脚本装的免密规则也一并删掉（要输一次开机密码）。
# 日志 ~/Library/Logs/LidAIGuard.log 留着，不用了可以自己删。
set -euo pipefail

LABEL="local.lid-ai-guard"
INSTALL_DIR="$HOME/Library/Application Support/LidAIGuard"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUDOERS_FILE="/etc/sudoers.d/lid-ai-guard"

# 停掉时守护程序自己会把「禁止睡眠」关回去
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && echo "==> 已停止" || echo "==> 没有在运行"
rm -f "$PLIST"
rm -rf "$INSTALL_DIR"
echo "==> 已删除 $PLIST 和 $INSTALL_DIR"

if [ -f "$SUDOERS_FILE" ]; then
  echo "==> 删除免密规则 $SUDOERS_FILE（要输一次开机密码）"
  sudo rm -f "$SUDOERS_FILE"
fi

# 万一「禁止睡眠」还开着，提醒一下（不替你改：可能是别的软件开的）
if pmset -g | grep -q "SleepDisabled[[:space:]]*1"; then
  echo "注意：系统的「禁止睡眠」现在还开着。确定不是别的软件需要的话，运行：sudo pmset -a disablesleep 0"
fi
echo "==> 卸载完成。用过 Antigravity 钩子的话，记得把 ~/.gemini/config/hooks.json 里的 lid-ai-guard 一项删掉。"
