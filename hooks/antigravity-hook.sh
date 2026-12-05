#!/bin/bash
# Antigravity 钩子：告诉「合盖 AI 守护」Antigravity 的哪段对话在跑。
#   pre  （PreInvocation，开始处理一条消息）-> 写标记 busy/agy-<对话编号>
#   tool （PostToolUse，每次调用工具后）    -> 刷新标记时间
#   stop （Stop，这一轮结束）               -> 删标记
# 标记超过 90 分钟没刷新，守护程序会当它失效（防止漏掉 stop）。
DIR="$HOME/Library/Application Support/LidAIGuard/busy"
mkdir -p "$DIR"
payload=$(cat)
id=$(printf '%s' "$payload" | grep -o '"conversationId" *: *"[^"]*"' | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
id=$(printf '%s' "${id:-default}" | tr -cd 'A-Za-z0-9_-')
case "$1" in
  pre|tool) touch "$DIR/agy-${id:-default}" ;;
  stop) rm -f "$DIR/agy-${id:-default}" ;;
esac
if [ "$1" = "stop" ]; then
  echo '{"decision":"allow"}'
else
  echo '{}'
fi
exit 0
