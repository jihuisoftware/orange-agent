#!/bin/bash
# Finder entry for the separately launched, offline development runner.
set -eu
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:/usr/bin:/bin"
if [[ ! -x "$here/orange-project" ]]; then echo "未找到同目录的 orange-project。"; exit 1; fi
if [[ -z "${ORANGE_CARGO:-}" ]] && command -v rustup >/dev/null; then
  ORANGE_CARGO=$(rustup which --toolchain 1.98.1 cargo 2>/dev/null || true)
  export ORANGE_CARGO
fi
if [[ -z "${ORANGE_DART:-}" ]]; then
  export ORANGE_DART="$here/../../worktrees/desktop-budget-closure/.local/toolchains/flutter-3.47.9/flutter/bin/cache/dart-sdk/bin/dart"
fi
# Developer preview reuses the installed model and CPU engine. The Rust host
# independently checks both hashes before launch. No download or remote fallback.
runtime="$here/../../../../orange-agent-server/.local/model-runtime"
export ORANGE_LLAMA_SERVER="${ORANGE_LLAMA_SERVER:-$runtime/build/bin/llama-server}"
export ORANGE_CODER_GGUF="${ORANGE_CODER_GGUF:-$runtime/v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf}"
if [[ "$#" -gt 0 ]]; then exec "$here/orange-project" "$@"; fi
echo "只使用你信任的本机项目。测试会在临时副本运行。"
echo "1  Rust 示例     2  Dart 示例     3  选择其他文件夹"
echo "4  Rust 标签处理     5  Dart 标签处理"
read -r -p "项目编号  " n
case "$n" in
  1) root="$here/examples/rust";;
  2) root="$here/examples/dart";;
  4) root="$here/coding/rust";;
  5) root="$here/coding/dart";;
  3) root=$(/usr/bin/osascript -e 'POSIX path of (choose folder with prompt "选择单个 Rust 或 Dart 包")');;
  *) exit 1;;
esac
echo "1  仅测试     2  生成修复预览     3  查看上次差异及摘要"
echo "4  批准写入   5  回滚上次修改     6  清除本机回滚记录"
echo "7  本机模型编程 · 从需求和失败测试生成修改预览"
read -r -p "操作编号  " action
case "$action" in
  1) op=check;;
  2) op=plan;;
  3) exec "$here/orange-project" status "$root";;
  4) op=apply;;
  5) op=rollback;;
  6) op=retire;;
  7) op=code;;
  *) exit 1;;
esac
if [[ "$op" != retire ]]; then
  read -r -p "是否在项目中写入或更新 orange-project.json（可能包含需求、源码及诊断，请勿上传）？输入 y 同意  " answer
  if [[ "$answer" = y ]]; then export ORANGE_EXPORT_REPORT=1; else unset ORANGE_EXPORT_REPORT; fi
fi
case "$op" in
  code)
    echo "本机 Qwen Coder 0.5B 将读取需求、函数和测试片段，在隔离副本运行生成的代码。源文件写入需另行批准。"
    if [[ "$n" = 4 || "$n" = 5 ]]; then
      echo "示例需求可使用下面的英文，或自行输入需求。"
      echo "Normalize labels by trimming whitespace and converting to lowercase. A label needs review if and only if it is empty after trimming."
    fi
    read -r -p "单行需求，回车取消  " goal
    [[ -n "$goal" ]] || exit 1
    printf '%s\n' "$goal" | "$here/orange-project" code "$root";;
  apply|rollback|retire)
    "$here/orange-project" status "$root"
    echo "apply 写入文件，rollback 还原原件，retire 永久移除备份并保留当前源码。"
    read -r -p "确认执行 $op 请粘贴上方完整摘要，回车取消  " digest
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || exit 1
    exec "$here/orange-project" "$op" "$root" "$digest";;
  *) exec "$here/orange-project" "$op" "$root";;
esac
