#!/bin/bash
# 安装「合盖 AI 守护」（LidAIGuard）：编译、装好钩子脚本、（需要时）装免密规则、注册开机自动运行。
# 用法：./install.sh            正常安装（缺免密规则时会用 sudo 装，要输一次开机密码）
#       ./install.sh --no-sudoers   不装免密规则（只能用不太可靠的后备办法，见 README）
set -euo pipefail

LABEL="local.lid-ai-guard"
INSTALL_DIR="$HOME/Library/Application Support/LidAIGuard"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SUDOERS_FILE="/etc/sudoers.d/lid-ai-guard"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
WITH_SUDOERS=1
[ "${1:-}" = "--no-sudoers" ] && WITH_SUDOERS=0

say() { printf '==> %s\n' "$*"; }

[ "$(uname)" = "Darwin" ] || { echo "只支持 macOS"; exit 1; }
command -v swiftc >/dev/null || { echo "找不到 swiftc，请先运行：xcode-select --install"; exit 1; }

# 已经有别的 LidAIGuard 在跑（不是这个安装脚本注册的）就停下，免得两个一起抢
other=$(pgrep -f "LidAIGuard run" || true)
if [ -n "$other" ] && ! launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
  echo "已经有一个不是本脚本注册的 LidAIGuard 在运行（pid $other），请先把它停掉再安装。"
  exit 1
fi

say "编译"
mkdir -p "$INSTALL_DIR/busy" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
swiftc -O "$REPO_DIR/Sources/main.swift" -o "$INSTALL_DIR/LidAIGuard.new"
mv -f "$INSTALL_DIR/LidAIGuard.new" "$INSTALL_DIR/LidAIGuard"
install -m 0755 "$REPO_DIR/hooks/antigravity-hook.sh" "$INSTALL_DIR/agy-hook.sh"

rule_ok() {
  sudo -n -l /usr/bin/pmset -a disablesleep 1 >/dev/null 2>&1 &&
  sudo -n -l /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1
}
if rule_ok; then
  say "免密规则已经有了（pmset -a disablesleep 1/0），不用再装"
elif [ "$WITH_SUDOERS" = 1 ]; then
  say "安装免密规则 $SUDOERS_FILE（只放行 pmset -a disablesleep 1 和 0 两条命令），需要输一次开机密码"
  tmp=$(mktemp)
  printf '%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n' "$(id -un)" > "$tmp"
  /usr/sbin/visudo -cf "$tmp" >/dev/null
  sudo install -m 0440 -o root -g wheel "$tmp" "$SUDOERS_FILE"
  rm -f "$tmp"
  rule_ok && say "免密规则装好了" || { echo "免密规则装了但不生效，请检查 $SUDOERS_FILE"; exit 1; }
else
  say "跳过免密规则：会用后备办法，插拔电源或换显示器后合盖仍可能睡着"
fi

say "注册开机自动运行 $PLIST"
cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$INSTALL_DIR/LidAIGuard</string>
		<string>run</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/LidAIGuard.err.log</string>
</dict>
</plist>
PLISTEOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
sleep 3

say "当前状态"
"$INSTALL_DIR/LidAIGuard" status
echo
say "装好了。日志：~/Library/Logs/LidAIGuard.log"
echo "用 Antigravity 的话，按 README 里的说明把钩子加进 ~/.gemini/config/hooks.json，再重启 Antigravity。"
