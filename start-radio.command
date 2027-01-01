#!/bin/bash
# 对讲机语音助手启动脚本
#   双击运行；在终端窗口按 Ctrl+C 停止。
#   程序退出后（比如 USB 掉线），再双击一次即可重新启动。
cd "$(dirname "$0")" || exit 1
if [ ! -x radio-agent/.venv/bin/radio-agent ]; then
  echo "还没安装依赖。请先在本目录打开终端执行：bash setup.sh"
  read -r -p "按回车键退出..." _
  exit 1
fi
# AIOC 的“串口 PTT”设置只保存在芯片内存里，断电（重启电脑、拔插 USB）后会丢失，每次启动前自动补上。
radio-agent/.venv/bin/aioc config --serial-ptt >/dev/null 2>&1 \
  || echo "提示：未能设置 AIOC 串口 PTT（通常是 AIOC 没接好），程序仍会尝试启动。"
exec radio-agent/.venv/bin/radio-agent run
