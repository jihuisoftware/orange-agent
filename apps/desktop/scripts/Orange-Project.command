#!/bin/bash
# Finder entry for the separately launched, offline development runner.
set -eu
umask 077
here=$(cd "$(dirname "$0")" && pwd -P)
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:/usr/bin:/bin"
if [[ ! -x "$here/orange-project" ]]; then echo "未找到同目录的 orange-project。"; exit 1; fi
# rustup which can auto-install a missing toolchain, even for Dart projects.
# Resolve only an already installed, pinned native compiler.
select_local_cargo() {
  if [[ -z "${ORANGE_CARGO:-}" && -f "$1/Cargo.toml" ]]; then
    local bin="${RUSTUP_HOME:-$HOME/.rustup}/toolchains/1.98.1-aarch64-apple-darwin/bin"
    if [[ "$bin" = /* && -x "$bin/cargo" && -x "$bin/rustc" ]]; then
      export ORANGE_CARGO="$bin/cargo"
    fi
  fi
}
# Resolve installed interpreters from trusted paths before entering a selected project.
if [[ -z "${ORANGE_PYTHON:-}" ]]; then
  for exe in "$HOME/.local/bin/python3.12" /opt/homebrew/bin/python3.12; do
    if [[ -x "$exe" ]]; then export ORANGE_PYTHON="$exe"; break; fi
  done
fi
if [[ -z "${ORANGE_NODE:-}" ]]; then
  for exe in "$HOME/.nvm/versions/node/v22.23.2/bin/node" /opt/homebrew/opt/node@22/bin/node; do
    if [[ -x "$exe" ]]; then export ORANGE_NODE="$exe"; break; fi
  done
fi
if [[ -d "$here/archives" ]]; then
  export ORANGE_TYPESCRIPT_DIR="$here/archives"
fi
if [[ -f "$here/PROGRAMS.sha256" ]]; then
  (cd "$here" && /usr/bin/shasum -a 256 -c PROGRAMS.sha256 > /dev/null) || {
    echo "程序摘要不符。请停止使用并重新核对原始工具包。"; exit 1
  }
  export ORANGE_LLAMA_SERVER="$here/bin/llama-server"
  export ORANGE_CODER_GGUF="${ORANGE_CODER_GGUF:-$here/models/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf}"
else
  runtime="$here/../../../../orange-agent-server/.local/model-runtime"
  export ORANGE_LLAMA_SERVER="${ORANGE_LLAMA_SERVER:-$runtime/build/bin/llama-server}"
  export ORANGE_CODER_GGUF="${ORANGE_CODER_GGUF:-$runtime/v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf}"
fi
if [[ -z "${ORANGE_DART:-}" ]]; then
  dev_dart="$here/../../worktrees/desktop-budget-closure/.local/toolchains/flutter-3.47.9/flutter/bin/cache/dart-sdk/bin/dart"
  if [[ ! -e "$here/PROGRAMS.sha256" && -x "$dev_dart" ]]; then
    export ORANGE_DART="$dev_dart"
  elif command -v dart >/dev/null; then
    export ORANGE_DART="$(command -v dart)"
  fi
fi
# Flutter worksets use a pinned local engine and cache, including inside a
# Cargo-root monorepo. Never obtain a compiler or a package path from a project.
if [[ -n "${FLUTTER_ROOT:-}" && -x "$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart" && -z "${ORANGE_DART:-}" ]]; then
  export ORANGE_DART="$FLUTTER_ROOT/bin/cache/dart-sdk/bin/dart"
fi
if [[ -n "${ORANGE_DART:-}" && -x "${ORANGE_DART%/*}/cache/dart-sdk/bin/dart" ]]; then
  export ORANGE_DART="${ORANGE_DART%/*}/cache/dart-sdk/bin/dart"
fi
export PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}"
if [[ "$#" -gt 0 ]]; then
  if [[ -z "${ORANGE_CRATE_DIR:-}" && -f "$here/archives/approved.json" ]]; then
    export ORANGE_CRATE_DIR="$here/archives"
  fi
  if [[ "$#" -ge 2 && "$1" != status && "$1" != retire ]]; then select_local_cargo "$2"; fi
  exec "$here/orange-project" "$@"
fi
echo "只使用你信任的本机项目。测试会在临时副本运行。"
echo "d  选择项目，直接与桌面配对"
echo "1  Rust 示例     2  Dart 示例     3  选择其他文件夹"
echo "4  Rust 标签处理     5  Dart 标签处理     6  Rust 多包与锁定依赖"
echo "7  Rust 创建模块和修复旧函数     8  Dart 创建文件和修复旧函数"
echo "9  Dart 编译纠错与测试失败再规划"
echo "10  Rust 命令行应用 · 混合包、同名测试与离线依赖"
read -r -p "项目编号  " n
case "$n" in
  1) root="$here/examples/rust";;
  2) root="$here/examples/dart";;
  4) root="$here/coding/rust";;
  5) root="$here/coding/dart";;
  7) root="$here/create/rust";;
  8) root="$here/create/dart";;
  9) root="$here/compile/dart";;
  10) root="$here/application"; export ORANGE_CRATE_DIR="$here/archives";;
  6) root="$here/workspace"; export ORANGE_CRATE_DIR="$here/archives";;
  d|3) root=$(/usr/bin/osascript -e 'POSIX path of (choose folder with prompt "选择 Cargo、Dart、Python 或 TypeScript 工程根目录")');;
  *) exit 1;;
esac
if [[ "$n" = d ]]; then
  action=10
else
  echo "1  仅测试     2  生成修复预览     3  查看上次差异及摘要"
  echo "4  批准写入   5  回滚上次修改     6  清除本机回滚记录"
  echo "7  本机模型编程 · 从需求和失败测试生成修改预览"
  echo "8  写入中断后继续（需使用新的 resume 摘要）"
  echo "9  新建源码文件 · 指定目标与函数接口，先验证再批准"
  echo "10  与桌面配对 · 在工作台发起测试和编程"
  read -r -p "操作编号  " action
fi
case "$action" in
  1) op=check;;
  2) op=plan;;
  3) exec "$here/orange-project" status "$root";;
  4) op=apply;;
  5) op=rollback;;
  6) op=retire;;
  7) op=code;;
  9) op=create;;
  10) op=desk;;
  8) op=resume;;
  *) exit 1;;
esac
if [[ "$op" != retire ]]; then
  select_local_cargo "$root"
  if [[ -f "$root/Cargo.toml" && ! -x "${ORANGE_CARGO:-}" ]]; then
    echo "未找到 Rust 1.98.1。请安装该工具链或指定 ORANGE_CARGO 的绝对路径。"; exit 1
  fi
  if [[ "$n" = d && -z "${ORANGE_CRATE_DIR:-}" && -f "$here/archives/approved.json" ]]; then
    export ORANGE_CRATE_DIR="$here/archives"
  fi
  if [[ "$n" = 3 && -f "$root/Cargo.toml" && -z "${ORANGE_CRATE_DIR:-}" ]]; then
    read -r -p "回车使用随工具提供的离线依赖，输入 y 选择其他可信 .crate 目录  " deps
    if [[ "$deps" = y ]]; then
      ORANGE_CRATE_DIR=$(/usr/bin/osascript -e 'POSIX path of (choose folder with prompt "选择可信的 .crate 归档目录")')
      export ORANGE_CRATE_DIR
    elif [[ -f "$here/archives/approved.json" ]]; then
      export ORANGE_CRATE_DIR="$here/archives"
    fi
  fi
  if [[ -f "$root/pubspec.yaml" && ! -x "${ORANGE_DART:-}" ]]; then
    echo "请在对话框中选择本机 Dart SDK 的 bin/dart。"
    ORANGE_DART=$(/usr/bin/osascript -e 'POSIX path of (choose file with prompt "选择本机 Dart SDK 中的 bin/dart")')
    export ORANGE_DART
  fi
  if [[ ! -f "$root/Cargo.toml" && ! -f "$root/pubspec.yaml" ]]; then
    if [[ -f "$root/pyproject.toml" && ! -x "${ORANGE_PYTHON:-}" ]]; then
      echo "需要独立安装的 Python 3.12，请设置 ORANGE_PYTHON。"; exit 1
    fi
    if [[ -f "$root/package.json" && ! -x "${ORANGE_NODE:-}" ]]; then
      echo "需要支持 TypeScript 的 Node 22，请设置 ORANGE_NODE。"; exit 1
    fi
  fi
  if [[ "$op" = desk ]]; then
    printf '本次目录  %s\n' "$root"
    echo "仅为此目录开放一次本机配对。可从桌面主动比较当前源码和清单在本机 Git HEAD 中的内容。配对桌面可以在隔离副本运行项目测试、读取提案、单独批准写入或回滚。"
    echo "不导出项目报告。请仅对可信项目使用，不要分享配对码。"
    if [[ ! -f "$root/Cargo.toml" && ! -f "$root/pubspec.yaml" ]]; then
      read -r -p "输入 t 启用隔离测试和运算符修复，回车取消  " mode
      [[ "$mode" = t ]] || exit 1
    else
      read -r -p "输入 y 启用编程模型，输入 t 启用测试与受控修复，回车取消  " mode
    fi
    case "$mode" in
      y)
        if [[ ! -f "$ORANGE_CODER_GGUF" ]]; then
          ORANGE_CODER_GGUF=$(/usr/bin/osascript -e 'POSIX path of (choose file with prompt "选择 Qwen2.5 Coder 0.5B Instruct Q4_K_M 模型文件")')
          export ORANGE_CODER_GGUF
        fi;;
      t) unset ORANGE_CODER_GGUF;;
      *) exit 1;;
    esac
    unset ORANGE_EXPORT_REPORT
    # Reconnect never resubmits a command. The new process generates its
    # own one-use code and the desktop checks the original directory again.
    tool_stamp() {
      (cd "$here" && /usr/bin/shasum -a 256 orange-project Orange-Project.command && {
        if [[ -f PROGRAMS.sha256 ]]; then /usr/bin/shasum -a 256 PROGRAMS.sha256; fi
      })
    }
    program=$(tool_stamp)
    stamp=$(/usr/bin/stat -f '%d:%i:%B' "$root")
    while true; do
      if [[ ! -d "$root" || "$stamp" != "$(/usr/bin/stat -f '%d:%i:%B' "$root")" ]]; then
        echo "原项目目录已变化，请重新选择。"
        exit 1
      fi
      status=0
      "$here/orange-project" desk "$root" || status=$?
      if [[ ! -t 0 ]]; then exit "$status"; fi
      echo "连接已结束。请先核对原任务状态，不要重复执行。"
      printf '原项目  %s\n' "$root"
      read -r -p "输入 r 仅重新生成配对码，回车退出  " again || exit "$status"
      if [[ "$again" != r ]]; then exit "$status"; fi
      if [[ "$(tool_stamp)" != "$program" ]]; then
        echo "项目工具已变化，请重新核对工具包。"
        exit 1
      fi
      if [[ -f "$here/PROGRAMS.sha256" ]]; then
        (cd "$here" && /usr/bin/shasum -a 256 -c PROGRAMS.sha256 > /dev/null) || exit 1
      fi
    done
  fi
  read -r -p "是否在项目中写入或更新 orange-project.json（可能包含需求、源码及诊断，请勿上传）？输入 y 同意  " answer
  if [[ "$answer" = y ]]; then export ORANGE_EXPORT_REPORT=1; else unset ORANGE_EXPORT_REPORT; fi
fi
case "$op" in
  code|create)
    echo "本机 Qwen Coder 0.5B 将读取需求、函数和测试片段，在隔离副本运行生成的代码。源文件写入需另行批准。"
    if [[ ! -f "$ORANGE_CODER_GGUF" ]]; then
      ORANGE_CODER_GGUF=$(/usr/bin/osascript -e 'POSIX path of (choose file with prompt "选择 Qwen2.5 Coder 0.5B Instruct Q4_K_M 模型文件")')
      export ORANGE_CODER_GGUF
    fi
    if [[ "$n" = 4 || "$n" = 5 || "$n" = 6 ]]; then
      echo "示例需求可使用下面的英文，或自行输入需求。"
      echo "Normalize labels by trimming whitespace and converting to lowercase. A label needs review if and only if it is empty after trimming."
    fi
    if [[ "$n" = 10 && "$op" = code ]]; then
      goal='cap_minutes should cap the number of minutes at u16::MAX instead of wrapping. Keep smaller numbers unchanged.'
      echo "$goal"
      read -r -p "仅生成并复测修改候选？输入 y 同意  " use
      [[ "$use" = y ]] || exit 1
      printf '%s\n' "$goal" | "$here/orange-project" code "$root"
      exit $?
    fi
    if [[ "$n" = 9 && "$op" = code ]]; then
      goal='normalizeLabel trims whitespace and converts to lowercase. labelSize returns the length after trimming whitespace. needsReview returns true only if the input is empty after trimming whitespace.'
      echo "$goal"
      read -r -p "使用以上需求修复编译错误并重新检查测试？输入 y 同意  " use
      [[ "$use" = y ]] || exit 1
      printf '%s\n' "$goal" | "$here/orange-project" code "$root"
      exit $?
    fi
    if [[ "$op" = create ]]; then
      if [[ "$n" = 7 || "$n" = 8 ]]; then
        if [[ "$n" = 7 ]]; then
          goal='normalize must trim surrounding whitespace and lowercase the input. word_count counts words with split_whitespace().'
          declaration='src/labels.rs | pub fn normalize(s: &str) -> String;'
        else
          goal='normalize must trim whitespace and convert to lowercase. twice returns n multiplied by two.'
          declaration='lib/labels.dart | String normalize(String s);'
        fi
        printf '%s\n%s\n' "$goal" "$declaration"
        read -r -p "用以上需求和接口生成提案？输入 y 同意  " use
        [[ "$use" = y ]] || exit 1
        printf '%s\n%s\n' "$goal" "$declaration" | "$here/orange-project" create "$root"
        exit $?
      fi
      read -r -p "单行需求，回车取消  " goal
      [[ -n "$goal" ]] || exit 1
      echo "每行输入 相对路径 | 函数签名，空行结束。示例  src/labels.rs | pub fn normalize(s: &str) -> String;"
      entries=()
      while IFS= read -r declaration && [[ -n "$declaration" ]]; do
        entries+=("$declaration")
        [[ "${#entries[@]}" -le 8 ]] || exit 1
      done
      [[ "${#entries[@]}" -gt 0 ]] || exit 1
      printf '%s\n' "$goal" "${entries[@]}" | "$here/orange-project" create "$root"
      exit $?
    fi
    read -r -p "单行需求，回车取消  " goal
    [[ -n "$goal" ]] || exit 1
    printf '%s\n' "$goal" | "$here/orange-project" code "$root";;
  apply|resume|rollback|retire)
    "$here/orange-project" status "$root"
    echo "apply 写入文件，resume 继续中断的写入，rollback 还原原件，retire 永久移除备份并保留当前源码。"
    read -r -p "确认执行 $op 请粘贴上方完整摘要，回车取消  " digest
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || exit 1
    exec "$here/orange-project" "$op" "$root" "$digest";;
  *) exec "$here/orange-project" "$op" "$root";;
esac
