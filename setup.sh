#!/bin/bash
# =============================================================================
#  doubao-walkie-talkie  一键开局脚本
#  目标机器：2015 MacBook Pro（Intel）/ macOS 12.x，什么都没装
#
#  用法：把整个项目目录拷到目标机，在「终端」里进入目录执行：
#      bash setup.sh
#  可重复执行：已经装好的部分会自动跳过。
#
#  本脚本会依次做 7 件事：
#    1. 环境自检（系统版本、架构、磁盘、网络）
#    2. 找到或安装 Python 3.13（python.org 官方包；安装时需输入一次管理员密码）
#    3. 补齐 SSL 根证书（python.org 版 Python 必需，否则连不上火山引擎）
#    4. 建虚拟环境并安装全部依赖（全是预编译 wheel，不需要 Xcode / Homebrew）
#    5. 把顶部填写的豆包凭证写入 radio-agent/.env
#    6. 跑一遍项目自带的单元测试，确认安装可用（模拟硬件，不发射、不联网）
#    7. 如果插着 AIOC，检查设备并切换为串口 PTT
# =============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# ① 豆包凭证：把 API Key 粘到下面等号后面（只需要填这一项）
#    来源：火山引擎「语音控制台」→ 实时语音 → API Key，需开通端到端实时语音 O2.0
# ---------------------------------------------------------------------------
VOLC_API_KEY=""

# 旧版语音控制台才需要下面两项（与 API Key 二选一），一般留空
VOLC_APP_ID=""
VOLC_ACCESS_KEY=""

# ---------------------------------------------------------------------------
# ② Python 安装包（一般不用改）。版本与 SHA-256 来自 python.org 官方发布页：
#    https://www.python.org/downloads/release/python-31317/
# ---------------------------------------------------------------------------
PYTHON_VERSION="3.13.17"
PYTHON_SHA256="3053592af66128269efab37fe7851a4894920b27c442aeec99ce4d34d17c07e3"
PYTHON_URL="https://www.python.org/ftp/python/${PYTHON_VERSION}/python-${PYTHON_VERSION}-macos11.pkg"
# python.org 安装包固定安装到这里：
PYFRAME="/Library/Frameworks/Python.framework/Versions/3.13/bin/python3.13"

# ③ 火山引擎实时语音域名（仅用于检查 SSL 证书是否可用）
VOLC_HOST="openspeech.bytedance.com"

# =============================================================================
#  以下为实现部分，一般不需要修改
# =============================================================================

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi

# ---------- 输出工具（非终端输出时自动去掉颜色） ----------
if [[ -t 1 ]]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_ERR=$'\033[31m'; C_STEP=$'\033[1;34m'; C_0=$'\033[0m'
else
  C_OK=''; C_WARN=''; C_ERR=''; C_STEP=''; C_0=''
fi
step() { printf '\n%s==> %s%s\n' "$C_STEP" "$*" "$C_0"; }
ok()   { printf '  %s[OK]%s %s\n' "$C_OK" "$C_0" "$*"; }
warn() { printf '  %s[!!]%s %s\n' "$C_WARN" "$C_0" "$*"; }
die()  { printf '  %s[XX]%s %s\n' "$C_ERR" "$C_0" "$*" >&2; exit 1; }

# ---------- 定位项目目录 ----------
cd "$(dirname "$0")" || die "无法进入脚本所在目录"
ROOT="$(pwd -P)"
[[ -f "$ROOT/radio-agent/requirements.lock" && -f "$ROOT/cli/pyproject.toml" ]] \
  || die "请把 setup.sh 放在 doubao-walkie-talkie 项目根目录（与 README.md 同级）再运行"
[[ "${EUID}" -ne 0 ]] || die "请不要用 sudo 运行整个脚本（只有安装 Python 那一步会单独请求密码）"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dwt-setup.XXXXXX")"
trap '[ -n "${TMP_DIR:-}" ] && rm -rf "${TMP_DIR}"' EXIT

# 判断某个 python 可执行文件是否在受支持范围内（3.12 ~ 3.14）
python_ok() {
  [[ -x "$1" ]] && "$1" -c 'import sys; v=sys.version_info; sys.exit(0 if (3,12)<=v<(3,15) else 1)' >/dev/null 2>&1
}
pyversion() { "$1" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])'; }

# 判断某个 python 能否用默认证书库完成 TLS 握手（有 HTTP 状态码即视为成功）
tls_ok() {
  "$1" - "$2" <<'PYEOF'
import sys, urllib.request, urllib.error
try:
    urllib.request.urlopen("https://" + sys.argv[1] + "/", timeout=15).read(1)
except urllib.error.HTTPError:
    pass
except Exception as exc:
    print(exc, file=sys.stderr)
    sys.exit(1)
PYEOF
}

# =============================================================================
step "1/7 环境自检"
[[ "$(uname -s)" == "Darwin" ]] || die "这个脚本只适用于 macOS"
OS_VER="$(sw_vers -productVersion)"
case "$OS_VER" in
  10.[0-9]|10.1[0-2]) die "macOS ${OS_VER} 太旧，Python ${PYTHON_VERSION} 需要 macOS 10.13 以上" ;;
esac
ok "macOS ${OS_VER}（$(uname -m)）"

AVAIL_GB="$(df -g "$ROOT" | awk 'NR==2 {print $4}')"
if [[ "${AVAIL_GB:-0}" =~ ^[0-9]+$ ]] && (( AVAIL_GB < 3 )); then
  warn "磁盘只剩 ${AVAIL_GB} GB，建议至少预留 3 GB"
else
  ok "磁盘可用 ${AVAIL_GB:-?} GB"
fi

curl -fsSI --max-time 20 https://pypi.org/simple/ >/dev/null 2>&1 \
  || die "连不上 PyPI（pypi.org）。请先联网，或检查代理 / 防火墙后重新运行"
ok "网络可达（pypi.org）"

if [[ -z "$VOLC_API_KEY" && ( -z "$VOLC_APP_ID" || -z "$VOLC_ACCESS_KEY" ) ]]; then
  warn "顶部 VOLC_API_KEY 还是空的。依赖会照常安装，但运行前必须填好 Key 再执行一次本脚本（或手动编辑 radio-agent/.env）"
fi

# =============================================================================
step "2/7 检查 Python（需要 3.12 ~ 3.14，推荐 3.13）"
# 注意：绝不调用 /usr/bin/python3 —— 在没装 Xcode 的 Mac 上它会弹出安装开发者工具的窗口
PY=""
for candidate in "${PYTHON_BIN:-}" "$PYFRAME" \
    /Library/Frameworks/Python.framework/Versions/3.14/bin/python3.14 \
    /Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12 \
    /usr/local/bin/python3.13 /usr/local/bin/python3 \
    /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3; do
  [[ -n "$candidate" ]] || continue
  if python_ok "$candidate"; then PY="$candidate"; break; fi
done

if [[ -n "$PY" ]]; then
  ok "使用已有 Python $(pyversion "$PY")：$PY"
else
  step "下载 Python ${PYTHON_VERSION}（约 67 MB，来自 python.org）"
  PKG="$TMP_DIR/python-${PYTHON_VERSION}-macos11.pkg"
  curl -fL --retry 3 --progress-bar -o "$PKG" "$PYTHON_URL" || die "下载失败：$PYTHON_URL"
  ok "下载完成"
  step "校验安装包 SHA-256"
  printf '%s  %s\n' "$PYTHON_SHA256" "$PKG" | shasum -a 256 -c - >/dev/null \
    || die "SHA-256 校验失败，安装包可能损坏，请重新运行本脚本"
  ok "校验通过"
  step "安装 Python（系统会请求权限，请输入一次管理员密码）"
  sudo installer -pkg "$PKG" -target / || die "Python 安装失败"
  python_ok "$PYFRAME" || die "安装后仍未找到可用的 Python：$PYFRAME"
  PY="$PYFRAME"
  ok "已安装 Python ${PYTHON_VERSION} → $PYFRAME"
fi

# =============================================================================
step "3/7 检查 SSL 根证书（连接火山引擎 wss 必需）"
if tls_ok "$PY" "$VOLC_HOST"; then
  ok "证书可用（${VOLC_HOST}）"
else
  warn "默认证书库不可用（python.org 版 Python 的常见情况），正在修复…"
  CERT_CMD="/Applications/Python 3.13/Install Certificates.command"
  if [[ -f "$CERT_CMD" ]]; then
    bash "$CERT_CMD" </dev/null >/dev/null 2>&1 || true
  fi
  if ! tls_ok "$PY" "$VOLC_HOST"; then
    # 兜底：手动完成 Install Certificates.command 所做的事
    "$PY" -m pip install --quiet --disable-pip-version-check certifi 2>/dev/null || true
    CAFILE="$("$PY" -c 'import certifi; print(certifi.where())' 2>/dev/null || true)"
    OSSL_CA="$("$PY" -c 'import ssl; print(ssl.get_default_verify_paths().openssl_cafile)' 2>/dev/null || true)"
    if [[ -n "$CAFILE" && -n "$OSSL_CA" ]]; then
      if ! ln -sf "$CAFILE" "$OSSL_CA" 2>/dev/null; then
        warn "写入证书链接需要管理员权限，请输入密码"
        sudo ln -sf "$CAFILE" "$OSSL_CA" || true
      fi
    fi
  fi
  if tls_ok "$PY" "$VOLC_HOST"; then
    ok "证书已修复"
  else
    die "SSL 证书修复失败。请手动双击运行 /Applications/Python 3.13/Install Certificates.command 后再执行本脚本"
  fi
fi

# =============================================================================
step "4/7 创建虚拟环境并安装依赖"
VENV="$ROOT/radio-agent/.venv"
VENV_PY="$VENV/bin/python"
if [[ -x "$VENV_PY" ]] && ! python_ok "$VENV_PY"; then
  warn "已有的 radio-agent/.venv 不是 3.12 ~ 3.14 创建的（可能是从别的机器拷来的），重建"
  rm -rf "${VENV:?}"
fi
if [[ ! -x "$VENV_PY" ]]; then
  "$PY" -m venv "$VENV" || die "创建虚拟环境失败"
fi
ok "虚拟环境：radio-agent/.venv（Python $(pyversion "$VENV_PY")）"

"$VENV_PY" -m pip install --disable-pip-version-check \
  -r "$ROOT/radio-agent/requirements.lock" -e "$ROOT/cli" -e "$ROOT/radio-agent" \
  || die "依赖安装失败。若提示 No matching distribution found，多半是 Python 版本不对"
ok "依赖安装完成（numpy / sounddevice / soxr / websockets / pyserial / hidapi …）"

# =============================================================================
step "5/7 写入豆包凭证到 radio-agent/.env"
ENV_FILE="$ROOT/radio-agent/.env"
[[ -f "$ENV_FILE" ]] || cp "$ROOT/radio-agent/.env.example" "$ENV_FILE"
chmod 600 "$ENV_FILE"
WROTE="$("$VENV_PY" - "$ENV_FILE" "VOLC_API_KEY=$VOLC_API_KEY" "VOLC_APP_ID=$VOLC_APP_ID" "VOLC_ACCESS_KEY=$VOLC_ACCESS_KEY" <<'PYEOF' || die "写入 .env 失败"
import sys, pathlib, re
path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
changed = []
for pair in sys.argv[2:]:
    key, value = pair.split("=", 1)
    if not value:
        continue  # 顶部留空的项不覆盖 .env 里已有的值
    if "'" in value:
        sys.exit(f"{key} 含有单引号，无法自动写入，请手动编辑 {path}")
    quoted = value if re.fullmatch(r"[A-Za-z0-9._:/+=@~-]+", value) else "'" + value + "'"
    text, n = re.subn(rf"(?m)^{key}=.*$", lambda m: f"{key}={quoted}", text)
    if n == 0:
        text = text.rstrip("\n") + f"\n{key}={quoted}\n"
    changed.append(key)
path.write_text(text, encoding="utf-8")
print(" ".join(changed))
PYEOF
)"
if [[ -n "$WROTE" ]]; then ok "已写入：$WROTE"; fi
if grep -qE '^VOLC_API_KEY=.+' "$ENV_FILE" || { grep -qE '^VOLC_APP_ID=.+' "$ENV_FILE" && grep -qE '^VOLC_ACCESS_KEY=.+' "$ENV_FILE"; }; then
  ok "radio-agent/.env 已包含凭证"
else
  warn "radio-agent/.env 里还没有凭证，运行前请填写"
fi

# =============================================================================
step "6/7 运行项目自带单元测试（模拟硬件，不发射、不联网）"
TESTS_OK=1
for suite in cli/tests radio-agent/tests; do
  if output="$("$VENV_PY" -m unittest discover -s "$ROOT/$suite" 2>&1)"; then
    ok "${suite}：$(printf '%s\n' "$output" | grep -E '^(Ran |OK)' | tr '\n' ' ')"
  else
    TESTS_OK=0
    warn "$suite 测试失败："
    printf '%s\n' "$output" | tail -n 15 | sed 's/^/      /'
  fi
done

# =============================================================================
step "7/7 检查 AIOC 设备（现在没插也没关系，稍后插上再执行下面的命令即可）"
AIOC_OK=0
if inventory="$("$VENV/bin/aioc" --json devices 2>"$TMP_DIR/aioc.err")"; then
  count="$("$VENV_PY" -c 'import json,sys; d=json.load(sys.stdin)["result"]; print(len(d["serial_devices"]), len(d["audio_devices"]))' <<<"$inventory")"
  if [[ "$count" == "1 1" ]]; then
    ok "检测到 1 块 AIOC（串口 + 音频接口正常）"
    if doctor="$("$VENV/bin/radio-agent" doctor 2>&1)"; then
      ok "AIOC 配置检查通过（串口 PTT 已启用，AutoPTT 已关闭）"
      AIOC_OK=1
    elif printf '%s' "$doctor" | grep -q "serial PTT"; then
      warn "AIOC 需要切换为串口 PTT，正在设置（只改 RAM，不写 Flash；重新上电后可能需要再做一次）"
      if "$VENV/bin/aioc" config --serial-ptt >/dev/null 2>&1 && "$VENV/bin/radio-agent" doctor >/dev/null 2>&1; then
        ok "已切换为串口 PTT"
        AIOC_OK=1
      else
        warn "设置失败，请手动执行：radio-agent/.venv/bin/aioc config --serial-ptt"
      fi
    else
      warn "radio-agent doctor 未通过："
      printf '%s\n' "$doctor" | tail -n 3 | sed 's/^/      /'
    fi
  elif [[ "$count" == "0 0" ]]; then
    warn "未检测到 AIOC。插好板子后执行：radio-agent/.venv/bin/aioc devices"
  else
    warn "AIOC 接口数量异常（串口 ${count%% *} 个，音频 ${count##* } 个），本版本要求只连接一块 AIOC"
  fi
else
  warn "未检测到 AIOC。插好板子后执行：radio-agent/.venv/bin/aioc devices"
fi

# =============================================================================
step "完成"
if [[ "$TESTS_OK" -ne 1 ]]; then
  warn "依赖已安装，但单元测试有失败。请把上面的输出发回来排查"
  exit 1
fi
ok "环境就绪"
if [[ "$AIOC_OK" -ne 1 ]]; then
  warn "AIOC 尚未就绪，先完成硬件连接，再按下面步骤验证"
fi

cat <<EOF

  下一步（都在项目根目录执行）：
    1. 允许麦克风：系统偏好设置 → 安全性与隐私 → 隐私 → 麦克风 → 勾选「终端」
    2. 插好 AIOC 和对讲机（先用低功率），然后逐级验证：
         radio-agent/.venv/bin/aioc devices
         radio-agent/.venv/bin/radio-agent doctor
         radio-agent/.venv/bin/radio-agent listen --seconds 10     # 只收音，不上传、不发射
         radio-agent/.venv/bin/radio-agent run                      # 正式运行，Ctrl+C 停止
    3. 看到事件 "listening" 后，用另一台同频道对讲机按住 PTT 说话，松开后等待 AI 回复。
    4. 若发射语音断续，请把 AIOC 固件升级到官方 v1.4.1（见 hardware/firmware/README.md）。

EOF
