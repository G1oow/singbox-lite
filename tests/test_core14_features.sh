#!/usr/bin/env bash
# sing-box 1.14 内核兼容改造回归；外部写入仅落在测试自有临时目录内。
# 覆盖点：固定版核心选项移除与遗留锁清理、libcronet.so 暂存/回滚/提交生命周期、
#         双配置校验带核心库路径、Hy2 混淆与 BBR 辅助函数、Naive 分享链接与入站/修改流程、
#         进阶转发脚本的 Hy2 增强参数与 Naive 落地/入口渲染。
# 依赖: bash、jq、sed、grep、awk、openssl、mktemp
# 用法: bash tests/test_core14_features.sh
set -uo pipefail
# 任何交互式读取都直接失败而不是挂起 CI
exec < /dev/null

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
# Windows 上的 jq/openssl 是原生程序，无法解析 MSYS 的 /tmp/... 路径；
# 转成 C:/... 形式才能让 bash 与原生程序同时读写同一目录。
if command -v cygpath >/dev/null 2>&1; then
    WORK="$(cygpath -m "$WORK")"
fi
trap 'rm -rf "$WORK"' EXIT

for bin in bash jq sed grep awk openssl mktemp; do
    command -v "$bin" >/dev/null 2>&1 || { echo "缺少依赖: $bin" >&2; exit 1; }
done

fail=0
check() { # 描述 期望 实际
    if [ "$2" = "$3" ]; then
        printf 'ok    %s\n' "$1"
    else
        printf 'FAIL  %s\n      期望: %s\n      实际: %s\n' "$1" "$2" "$3"
        fail=$((fail + 1))
    fi
}
check_rc() { # 描述 期望(0/非0) 实际返回码
    if { [ "$2" -eq 0 ] && [ "$3" -eq 0 ]; } || { [ "$2" -ne 0 ] && [ "$3" -ne 0 ]; }; then
        printf 'ok    %s\n' "$1"
    else
        printf 'FAIL  %s\n      期望返回: %s  实际返回: %s\n' "$1" "$2" "$3"
        fail=$((fail + 1))
    fi
}

# singbox.sh / advanced_relay.sh 都会直接进主菜单，不能整体 source，按函数边界抽取。
load_fn() { source <(sed -n "/^${1}() [({]$/,/^[)}]$/p" "$ROOT/singbox.sh"); }
load_relay_fn() { source <(sed -n "/^${1}() {/,/^}$/p" "$ROOT/advanced_relay.sh"); }

RED=''; GREEN=''; YELLOW=''; CYAN=''; NC=''; ORANGE=''
_info() { :; }
_success() { :; }
_warning() { :; }
_warn() { printf '[warn] %s\n' "$1" >&2; [ -z "${WARN_LOG:-}" ] || printf '%s\n' "$1" >> "$WARN_LOG"; }
_error() { printf '[error] %s\n' "$1" >&2; [ -z "${ERR_LOG:-}" ] || printf '%s\n' "$1" >> "$ERR_LOG"; }

# --- 通用夹具 -----------------------------------------------------------

# 假 sing-box 核心：只实现测试用到的 generate / version 子命令。
make_fake_singbox() { # 目标路径
    local path="$1"
    mkdir -p "$(dirname "$path")"
    cat > "$path" <<'FAKE'
#!/usr/bin/env bash
case "${1:-}" in
    generate)
        case "${2:-}" in
            rand) printf '%*s\n' $(( ${4:-16} * 2 )) '' | tr ' ' 'a' ;;
            uuid) printf '11111111-1111-1111-1111-111111111111\n' ;;
            reality-keypair) printf 'PrivateKey: fake-private\nPublicKey: fake-public\n' ;;
        esac
        ;;
    version) printf 'sing-box version 1.14.0\n' ;;
    *) exit 0 ;;
esac
FAKE
    chmod 755 "$path"
}

# 取一个确定已退出的 PID：启动一个立即结束的进程并回收它。
dead_pid() {
    local pid
    ( exit 0 ) &
    pid=$!
    wait "$pid" 2>/dev/null
    printf '%s' "$pid"
}

# 自签证书一律走配置文件：本机 openssl -subj 会被 MSYS 路径转换破坏。
make_cert() { # 目录 名字 密钥类型(ed25519|rsa:2048) 证书CN/SAN
    local dir="$1" tag="$2" keytype="$3" cn="$4"
    mkdir -p "$dir"
    cat > "${dir}/${tag}.cnf" <<EOF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=${cn}
[ext]
subjectAltName=DNS:${cn}
EOF
    openssl req -x509 -newkey "$keytype" -nodes -days 2 \
        -keyout "${dir}/${tag}.key" -out "${dir}/${tag}.crt" \
        -config "${dir}/${tag}.cnf" >/dev/null 2>&1
}

make_cert "$WORK/certs" example.com rsa:2048 example.com
make_cert "$WORK/certs" ed25519-cert ed25519 example.com
make_cert "$WORK/certs" other.example.com rsa:2048 other.example.com
[ -s "$WORK/certs/example.com.crt" ] || { echo "自签证书夹具生成失败" >&2; exit 1; }
[ -s "$WORK/certs/ed25519-cert.crt" ] || { echo "Ed25519 证书夹具生成失败" >&2; exit 1; }

# --- 一、已删除的固定版本机制不得回退 ------------------------------------

check "脚本不再定义固定版核心开关" no \
    "$(grep -qE '^SINGBOX_FIXED_VERSION=|^_singbox_core_is_locked\(\)|^_write_singbox_core_lock\(\)' "$ROOT/singbox.sh" && echo yes || echo no)"

: > "$WORK/curl-called"
(
    load_fn _install_sing_box
    curl() { printf 'called\n' >> "$WORK/curl-called"; return 1; }
    _install_sing_box 1.13.21
) > "$WORK/fixed-install.log" 2>&1
check_rc "固定版 1.13.21 安装请求被拒绝" 1 $?
check "拒绝固定版时不发起任何联网下载" no "$(grep -q called "$WORK/curl-called" && echo yes || echo no)"
check "拒绝固定版时给出仅支持最新稳定版的提示" yes \
    "$(grep -q '已取消固定版本安装选项' "$WORK/fixed-install.log" && echo yes || echo no)"

: > "$WORK/update-called"
(
    load_fn _do_update_singbox
    _cleanup_legacy_singbox_core_lock() { printf 'cleanup\n' >> "$WORK/update-called"; return 0; }
    _install_dependencies() { printf 'deps\n' >> "$WORK/update-called"; return 0; }
    _install_sing_box() { printf 'install:%s\n' "$1" >> "$WORK/update-called"; return 1; }
    _sweep_singbox_core_leftovers() { :; }
    _do_update_singbox 1.13.21
) >/dev/null 2>&1
check_rc "固定版 1.13.21 更新请求被拒绝" 1 $?
check "拒绝固定版更新时不进入依赖安装与下载流程" "" "$(grep -vE '^(deps|install:)' "$WORK/update-called" | tr -d '\n')"

: > "$WORK/latest-called"
(
    load_fn _do_update_singbox
    _cleanup_legacy_singbox_core_lock() { printf 'cleanup\n' >> "$WORK/latest-called"; return 0; }
    _install_dependencies() { printf 'deps\n' >> "$WORK/latest-called"; return 0; }
    _install_sing_box() { printf 'install:%s\n' "$1" >> "$WORK/latest-called"; return 1; }
    _sweep_singbox_core_leftovers() { printf 'sweep\n' >> "$WORK/latest-called"; return 0; }
    _do_update_singbox latest
) >/dev/null 2>&1
check "latest 更新先清理旧锁再安装" "cleanup
deps
install:latest" "$(grep -vE '^sweep$' "$WORK/latest-called")"

(
    load_fn _install_or_update_singbox
    _cleanup_legacy_singbox_core_lock() { return 0; }
    clear() { :; }
    SINGBOX_BIN="$WORK/absent-sing-box"
    _do_update_singbox() { printf 'target=%s\n' "$1" >> "$WORK/menu-target"; return 0; }
    _install_or_update_singbox <<< "1"
) > "$WORK/core-menu.log" 2>&1
check_rc "核心菜单选择 [1] 正常返回" 0 $?
check "核心菜单 [1] 安装/更新最新稳定版" latest "$(sed -n 's/^target=//p' "$WORK/menu-target")"
check "核心菜单提示跟随最新稳定版" yes \
    "$(grep -q '版本策略: 跟随最新稳定版' "$WORK/core-menu.log" && echo yes || echo no)"
check "核心菜单不再提供固定版本选项" no \
    "$(grep -q '1\.13\.21' "$WORK/core-menu.log" && echo yes || echo no)"

(
    load_fn _install_or_update_singbox
    _cleanup_legacy_singbox_core_lock() { return 0; }
    clear() { :; }
    SINGBOX_BIN="$WORK/absent-sing-box"
    _do_update_singbox() { printf 'unexpected\n' >> "$WORK/menu-target2"; return 0; }
    _install_or_update_singbox <<< "0"
) >/dev/null 2>&1
check_rc "核心菜单选择 [0] 返回主菜单" 0 $?
check "核心菜单选择 [0] 不触发安装" no "$([ -e "$WORK/menu-target2" ] && echo yes || echo no)"

(
    load_fn _install_or_update_singbox
    _cleanup_legacy_singbox_core_lock() { return 0; }
    clear() { :; }
    SINGBOX_BIN="$WORK/absent-sing-box"
    _install_or_update_singbox <<< "2"
) >/dev/null 2>&1
check_rc "核心菜单选择 [2] 判为非法输入" 1 $?

# 遗留锁文件：升级前的机器上可能存在，必须删掉且不报错。
mkdir -p "$WORK/legacy"
printf '1.13.21\n' > "$WORK/legacy/core-version.lock"
(
    load_fn _cleanup_legacy_singbox_core_lock
    SINGBOX_CORE_LOCK_FILE="$WORK/legacy/core-version.lock"
    _cleanup_legacy_singbox_core_lock
) >/dev/null 2>&1
check_rc "遗留固定版锁文件清理返回成功" 0 $?
check "遗留固定版锁文件被删除" no "$([ -e "$WORK/legacy/core-version.lock" ] && echo yes || echo no)"
(
    load_fn _cleanup_legacy_singbox_core_lock
    SINGBOX_CORE_LOCK_FILE="$WORK/legacy/absent.lock"
    _cleanup_legacy_singbox_core_lock
) >/dev/null 2>&1
check_rc "锁文件不存在时清理仍返回成功" 0 $?

# --- 二、libcronet.so 生命周期 -------------------------------------------

dead=$(dead_pid)
sleep 300 &
live=$!
trap 'kill "$live" 2>/dev/null; rm -rf "$WORK"' EXIT

mkdir -p "$WORK/core1"
printf 'core' > "$WORK/core1/sing-box"
printf 'lib' > "$WORK/core1/libcronet.so"
printf 'new' > "$WORK/core1/.libcronet.new.$dead.AAAAAA"
printf 'old' > "$WORK/core1/.libcronet.rollback.$dead"
printf 'new' > "$WORK/core1/.libcronet.new.$$.BBBBBB"
printf 'old' > "$WORK/core1/.libcronet.rollback.$$"
printf 'old' > "$WORK/core1/.libcronet.rollback.$live"
(
    load_fn _singbox_core_leftover_pid; load_fn _sweep_singbox_core_leftovers
    SINGBOX_BIN="$WORK/core1/sing-box"
    _sweep_singbox_core_leftovers
) >/dev/null 2>&1
check "死进程的 libcronet 暂存库被清理" no "$([ -e "$WORK/core1/.libcronet.new.$dead.AAAAAA" ] && echo yes || echo no)"
check "死进程的 libcronet 回滚副本被清理" no "$([ -e "$WORK/core1/.libcronet.rollback.$dead" ] && echo yes || echo no)"
check "本进程的 libcronet 暂存库与回滚副本被清理" no \
    "$({ [ -e "$WORK/core1/.libcronet.new.$$.BBBBBB" ] || [ -e "$WORK/core1/.libcronet.rollback.$$" ]; } && echo yes || echo no)"
check "存活面板实例的 libcronet 回滚副本被保留" yes \
    "$([ -e "$WORK/core1/.libcronet.rollback.$live" ] && echo yes || echo no)"
check "libcronet.so 本体不受残留清理影响" lib "$(cat "$WORK/core1/libcronet.so" 2>/dev/null)"

# 回滚一：原本有 libcronet.so，回滚恢复旧库内容。
mkdir -p "$WORK/core2"
printf 'new-core' > "$WORK/core2/sing-box"
printf 'new-lib' > "$WORK/core2/libcronet.so"
printf 'old-lib' > "$WORK/core2/.libcronet.rollback.$$"
(
    load_fn _rollback_singbox_binary
    SINGBOX_BIN="$WORK/core2/sing-box"
    SINGBOX_UPDATE_HAD_OLD=false
    SINGBOX_UPDATE_INFLIGHT=1
    SINGBOX_LIBCRONET_MANAGED=true
    SINGBOX_LIBCRONET_HAD_OLD=true
    SINGBOX_LIBCRONET_TARGET="$WORK/core2/libcronet.so"
    SINGBOX_LIBCRONET_BACKUP="$WORK/core2/.libcronet.rollback.$$"
    _rollback_singbox_binary
) >/dev/null 2>&1
check "回滚时恢复旧 libcronet.so 内容" old-lib "$(cat "$WORK/core2/libcronet.so" 2>/dev/null)"
check "回滚后不留 libcronet 回滚副本" no "$([ -e "$WORK/core2/.libcronet.rollback.$$" ] && echo yes || echo no)"
check "原本没有旧核心时回滚删除新核心" no "$([ -e "$WORK/core2/sing-box" ] && echo yes || echo no)"

# 回滚二：原本没有 libcronet.so，回滚必须删掉新放入的库，避免留下错配运行时。
mkdir -p "$WORK/core3"
printf 'new-lib' > "$WORK/core3/libcronet.so"
(
    load_fn _rollback_singbox_binary
    SINGBOX_BIN="$WORK/core3/absent-core"
    SINGBOX_UPDATE_HAD_OLD=false
    SINGBOX_UPDATE_INFLIGHT=1
    SINGBOX_LIBCRONET_MANAGED=true
    SINGBOX_LIBCRONET_HAD_OLD=false
    SINGBOX_LIBCRONET_TARGET="$WORK/core3/libcronet.so"
    SINGBOX_LIBCRONET_BACKUP=""
    _rollback_singbox_binary
) >/dev/null 2>&1
check "原本没有 libcronet.so 时回滚删除新库" no "$([ -e "$WORK/core3/libcronet.so" ] && echo yes || echo no)"

# 回滚三：本次更新未接管 libcronet.so 时不得删除它。
mkdir -p "$WORK/core4"
printf 'keep-lib' > "$WORK/core4/libcronet.so"
(
    load_fn _rollback_singbox_binary
    SINGBOX_BIN="$WORK/core4/absent-core"
    SINGBOX_UPDATE_HAD_OLD=false
    SINGBOX_UPDATE_INFLIGHT=1
    SINGBOX_LIBCRONET_MANAGED=false
    SINGBOX_LIBCRONET_HAD_OLD=false
    SINGBOX_LIBCRONET_TARGET="$WORK/core4/libcronet.so"
    SINGBOX_LIBCRONET_BACKUP=""
    _rollback_singbox_binary
) >/dev/null 2>&1
check "未接管 libcronet.so 时回滚不动既有库" keep-lib "$(cat "$WORK/core4/libcronet.so" 2>/dev/null)"

# 提交：删除核心与 libcronet 的回滚副本，并复位所有标志位。
mkdir -p "$WORK/core5"
printf 'core' > "$WORK/core5/sing-box"
printf 'lib' > "$WORK/core5/libcronet.so"
printf 'old-core' > "$WORK/core5/.sing-box.rollback.$$"
printf 'old-lib' > "$WORK/core5/.libcronet.rollback.$$"
(
    load_fn _commit_singbox_binary
    SINGBOX_UPDATE_BACKUP="$WORK/core5/.sing-box.rollback.$$"
    SINGBOX_LIBCRONET_BACKUP="$WORK/core5/.libcronet.rollback.$$"
    SINGBOX_LIBCRONET_MANAGED=true
    SINGBOX_UPDATE_INFLIGHT=1
    _commit_singbox_binary
    printf '%s|%s|%s|%s\n' "$SINGBOX_UPDATE_BACKUP" "$SINGBOX_LIBCRONET_BACKUP" \
        "$SINGBOX_LIBCRONET_MANAGED" "$SINGBOX_UPDATE_INFLIGHT" > "$WORK/commit-flags"
) >/dev/null 2>&1
check "提交后核心回滚副本被删除" no "$([ -e "$WORK/core5/.sing-box.rollback.$$" ] && echo yes || echo no)"
check "提交后 libcronet 回滚副本被删除" no "$([ -e "$WORK/core5/.libcronet.rollback.$$" ] && echo yes || echo no)"
check "提交后标志位与备份路径全部复位" "||false|0" "$(cat "$WORK/commit-flags" 2>/dev/null)"
check "提交后新核心与新库仍在原路径" "core/lib" "$(cat "$WORK/core5/sing-box" 2>/dev/null)/$(cat "$WORK/core5/libcronet.so" 2>/dev/null)"

# 双配置校验必须把核心所在目录加入 LD_LIBRARY_PATH，否则 Naive 出站加载不到 libcronet.so。
mkdir -p "$WORK/core6"
cat > "$WORK/core6/sing-box" <<'FAKE'
#!/usr/bin/env bash
printf 'LD=%s\n' "${LD_LIBRARY_PATH:-}"
printf 'ARGS=%s\n' "$*"
exit 0
FAKE
chmod 755 "$WORK/core6/sing-box"
printf '{"inbounds":[],"outbounds":[]}\n' > "$WORK/core6/config.json"
printf '{"inbounds":[],"outbounds":[]}\n' > "$WORK/core6/relay.json"
(
    load_fn _check_combined_config_files
    _check_combined_config_files "$WORK/core6/sing-box" "$WORK/core6/config.json" "$WORK/core6/relay.json"
) > "$WORK/combined.log" 2>&1
check_rc "组合配置校验调用核心 check" 0 $?
check "组合校验把核心目录加入 LD_LIBRARY_PATH" yes \
    "$(grep -q "^LD=.*core6" "$WORK/combined.log" && echo yes || echo no)"
check "组合校验以双 -c 传入主配置与中转配置" "check -c $WORK/core6/config.json -c $WORK/core6/relay.json" \
    "$(sed -n 's/^ARGS=//p' "$WORK/combined.log")"
(
    load_fn _check_combined_config_files
    _check_combined_config_files "$WORK/core6/sing-box" "$WORK/core6/config.json" "$WORK/core6/absent.json"
) >/dev/null 2>&1
check_rc "中转配置缺失时拒绝校验" 1 $?

# --- 三、Hy2 混淆与 BBR 辅助函数（主脚本） -------------------------------

load_fn _url_encode
load_fn _hy2_obfs_json
load_fn _hy2_obfs_link_params
load_fn _hy2_clash_obfs_json
load_fn _hy2_validate_bbr_profile

check "无混淆类型输出 null" null "$(_hy2_obfs_json '' '')"
check "salamander 输出 type 与 password" '{"type":"salamander","password":"obfs-pw"}' \
    "$(_hy2_obfs_json salamander obfs-pw)"
check "gecko 默认包长 512-1200" '{"type":"gecko","password":"obfs-pw","min_packet_size":512,"max_packet_size":1200}' \
    "$(_hy2_obfs_json gecko obfs-pw)"
check "gecko 自定义包长透传" '{"type":"gecko","password":"obfs-pw","min_packet_size":800,"max_packet_size":1000}' \
    "$(_hy2_obfs_json gecko obfs-pw 800 1000)"
for bad_case in "gecko|" "gecko|pw|0|100" "gecko|pw|900|100" "gecko|pw|512|65536" "gecko|pw|abc|100" "unknown|pw"; do
    IFS='|' read -r -a fields <<< "$bad_case"
    _hy2_obfs_json "${fields[@]}" >/dev/null 2>&1
    check_rc "非法混淆参数被拒绝: ${bad_case}" 1 $?
done
_hy2_obfs_json salamander '' >/dev/null 2>&1
check_rc "salamander 缺口令被拒绝" 1 $?

check "口令为空时链接不附加混淆参数" "" "$(_hy2_obfs_link_params salamander '')"
check "salamander 链接参数做 URL 编码" '&obfs=salamander&obfs-password=a%26b' \
    "$(_hy2_obfs_link_params salamander 'a&b')"
check "混淆类型为空且有口令时按 salamander 输出" '&obfs=salamander&obfs-password=pw' \
    "$(_hy2_obfs_link_params '' pw)"
check "gecko 默认包长不附加扩展参数" '&obfs=gecko&obfs-password=pw' \
    "$(_hy2_obfs_link_params gecko pw 512 1200)"
check "gecko 非默认包长附加扩展参数" '&obfs=gecko&obfs-password=pw&minPacketSize=800&maxPacketSize=1000' \
    "$(_hy2_obfs_link_params gecko pw 800 1000)"
_hy2_obfs_link_params gecko pw 0 100 >/dev/null 2>&1
check_rc "gecko 链接参数包长越界被拒绝" 1 $?
_hy2_obfs_link_params unknown pw >/dev/null 2>&1
check_rc "链接参数拒绝未知混淆类型" 1 $?

check "无混淆时 Clash 字段为空对象" '{}' "$(_hy2_clash_obfs_json 'null')"
check "空类型 Clash 字段为空对象" '{}' "$(_hy2_clash_obfs_json '{"type":""}')"
check "salamander 转 Clash 字段" '{"obfs":"salamander","obfs-password":"p"}' \
    "$(_hy2_clash_obfs_json '{"type":"salamander","password":"p"}')"
check "gecko 转 Clash 字段带包长" '{"obfs":"gecko","obfs-password":"p","obfs-min-packet-size":800,"obfs-max-packet-size":1000}' \
    "$(_hy2_clash_obfs_json '{"type":"gecko","password":"p","min_packet_size":800,"max_packet_size":1000}')"
check "gecko 缺包长时 Clash 字段回落默认值" '{"obfs":"gecko","obfs-password":"p","obfs-min-packet-size":512,"obfs-max-packet-size":1200}' \
    "$(_hy2_clash_obfs_json '{"type":"gecko","password":"p"}')"

for ok_bbr in '' standard conservative aggressive; do
    _hy2_validate_bbr_profile "$ok_bbr"
    check_rc "BBR 配置合法值被接受: ${ok_bbr:-空}" 0 $?
done
_hy2_validate_bbr_profile turbo >/dev/null 2>&1
check_rc "BBR 配置非法值被拒绝" 1 $?

# --- 四、分享链接 --------------------------------------------------------

DEFAULT_SNI=example.com
SINGBOX_DIR="$WORK/etc-state"
mkdir -p "$SINGBOX_DIR"
METADATA_FILE="$SINGBOX_DIR/metadata.json"
printf '{}\n' > "$METADATA_FILE"
SINGBOXLITE_LOCK_HELD=1
variant=naive
server=192.0.2.10
_cert_sha256_hex() { :; }
load_fn _show_node_link
load_fn _atomic_modify_json
load_fn _atomic_modify_json_locked
load_fn _with_state_lock
load_fn _state_write_allowed

# Hy2 分享链接的混淆参数来自 inbound，包长非默认值才带扩展参数。
hy2_default=$(_show_node_link hysteria2 "Hy2" 192.0.2.10 8443 '' hy2pw example.com obfs-pw '' false gecko 512 1200 2>&1)
check "Hy2 Gecko 默认包长链接只带 obfs" yes \
    "$(printf '%s' "$hy2_default" | grep -qF 'hysteria2://hy2pw@192.0.2.10:8443?sni=example.com&obfs=gecko&obfs-password=obfs-pw#' && echo yes || echo no)"
check "Hy2 Gecko 默认包长不带扩展参数" no \
    "$(printf '%s' "$hy2_default" | grep -q 'minPacketSize' && echo yes || echo no)"
hy2_custom=$(_show_node_link hysteria2 "Hy2" 192.0.2.10 8443 '' hy2pw example.com obfs-pw 20000-20100 false gecko 800 1000 2>&1)
check "Hy2 Gecko 非默认包长链接带扩展参数" yes \
    "$(printf '%s' "$hy2_custom" | grep -qF 'minPacketSize=800&maxPacketSize=1000' && echo yes || echo no)"
check "Hy2 链接保留端口跳跃参数" yes \
    "$(printf '%s' "$hy2_custom" | grep -qF 'mport=20000-20100&ports=20000-20100' && echo yes || echo no)"
hy2_salamander=$(_show_node_link hysteria2 "Hy2" 192.0.2.10 8443 '' hy2pw example.com obfs-pw '' false '' '' '' 2>&1)
check "Hy2 未指定混淆类型时按 salamander 输出链接" yes \
    "$(printf '%s' "$hy2_salamander" | grep -qF 'obfs=salamander&obfs-password=obfs-pw' && echo yes || echo no)"
_show_node_link hysteria2 "Hy2" 192.0.2.10 8443 '' hy2pw example.com obfs-pw '' false gecko 0 100 >/dev/null 2>&1
check_rc "Hy2 链接包长非法时拒绝生成" 1 $?

# Naive 链接：UDP 走 naive+quic，其余 naive+https，且绝不带 insecure。
naive_quic=$(_show_node_link naive "Naive Node" 192.0.2.10 8443 '' 'user name' 'p@ss' example.com true udp 2>&1)
check "Naive UDP 链接使用 naive+quic 且凭据经 URL 编码" yes \
    "$(printf '%s' "$naive_quic" | grep -qF 'naive+quic://user%20name:p%40ss@192.0.2.10:8443?sni=example.com#Naive%20Node' && echo yes || echo no)"
check "Naive 链接在自签场景也不带 insecure" no \
    "$(printf '%s' "$naive_quic" | grep '^naive+quic://' | grep -q 'insecure' && echo yes || echo no)"
check "Naive 自签场景提示客户端需用 ca 或公网可信证书" yes \
    "$(printf '%s' "$naive_quic" | grep -q '不支持跳过证书验证' && echo yes || echo no)"
naive_default=$(_show_node_link naive "Naive Node" 192.0.2.10 8443 '' alice naivepw example.com false 2>&1)
check "Naive 默认链接使用 naive+https" yes \
    "$(printf '%s' "$naive_default" | grep -qF 'naive+https://alice:naivepw@192.0.2.10:8443?sni=example.com#Naive%20Node' && echo yes || echo no)"
naive_tcp=$(_show_node_link naive "Naive Node" 192.0.2.10 8443 '' alice naivepw example.com false tcp 2>&1)
check "Naive 仅 TCP 监听同样使用 naive+https" yes \
    "$(printf '%s' "$naive_tcp" | grep -qF 'naive+https://alice:naivepw@' && echo yes || echo no)"
_show_node_link naive "Naive Node" 192.0.2.10 8443 naive-in-8443 alice naivepw example.com false >/dev/null 2>&1
check "Naive 分享链接写入元数据" "Naive Node|naive|naive+https://alice:naivepw@192.0.2.10:8443?sni=example.com" \
    "$(jq -r '."naive-in-8443" | [(.name // ""), (.variant // ""), ((.share_link // "") | split("#")[0])] | join("|")' "$METADATA_FILE" 2>/dev/null)"

# --- 五、Naive 入站创建与修改 --------------------------------------------

# 入站默认（双协议）不写 .network，内核 NetworkList 默认即双栈；bbr 也是默认值不写。
add_naive_case() { # 目录名 网络 拥塞控制
    local dir="$WORK/$1" net="$2" cc="$3"
    mkdir -p "$dir"
    printf '{"inbounds":[]}\n' > "$dir/config.json"
    printf '{}\n' > "$dir/metadata.json"
    cp "$WORK/certs/example.com.crt" "$dir/example.com.pem"
    printf 'key\n' > "$dir/example.com.key"
    make_fake_singbox "$dir/sing-box"
    (
        load_fn _add_naive; load_fn _show_node_link; load_fn _url_encode
        load_fn _hy2_obfs_link_params; load_fn _atomic_modify_json
        load_fn _atomic_modify_json_locked; load_fn _with_state_lock; load_fn _state_write_allowed
        SINGBOXLITE_LOCK_HELD=1
        DEFAULT_SNI=example.com
        SINGBOX_DIR="$dir"; CONFIG_FILE="$dir/config.json"
        METADATA_FILE="$dir/metadata.json"; CLASH_YAML_FILE="$dir/clash.yaml"
        SINGBOX_BIN="$dir/sing-box"
        server_ip=192.0.2.10; variant=naive; server=192.0.2.10
        _cert_sha256_hex() { :; }
        _choose_tls_material() { printf '%s\t%s\t%s\n' "$dir/example.com.pem" "$dir/example.com.key" true; }
        _node_default_name() { printf 'Naive-%s' "$2"; }
        _add_node_to_yaml() { printf '%s\n' "$1" > "$dir/proxy.json"; return 0; }
        _rollback_main_node_creation() { printf 'rollback:%s\n' "$1" > "$dir/rollback"; return 0; }
        BATCH_MODE=true; BATCH_PORT=8443; BATCH_SNI=example.com
        BATCH_NAIVE_NETWORK="$net"; BATCH_NAIVE_CC="$cc"
        _add_naive
    ) > "$dir/out.log" 2>&1
}

add_naive_case naive-dual 'tcp+udp' bbr
naive_dual_rc=$?
check_rc "Naive 双协议入站创建成功" 0 "$naive_dual_rc"
check "Naive 入站类型为 naive" naive "$(jq -r '.inbounds[0].type' "$WORK/naive-dual/config.json" 2>/dev/null)"
check "Naive 双协议入站省略 network 字段" false "$(jq -r '.inbounds[0] | has("network")' "$WORK/naive-dual/config.json" 2>/dev/null)"
check "Naive 入站绝不写入 tcp+udp 网络值" true \
    "$(jq -r '[.inbounds[] | select((.network // "omitted") == "tcp+udp")] | length == 0' "$WORK/naive-dual/config.json" 2>/dev/null)"
check "Naive 入站默认 bbr 时省略 quic_congestion_control" false \
    "$(jq -r '.inbounds[0] | has("quic_congestion_control")' "$WORK/naive-dual/config.json" 2>/dev/null)"
check "Naive 入站 TLS 不写 alpn" false "$(jq -r '.inbounds[0].tls | has("alpn")' "$WORK/naive-dual/config.json" 2>/dev/null)"
check "Naive YAML 节点类型与协议" "naive|https|true|true" \
    "$(jq -r '[.type, .protocol, (.udp|tostring), (."udp-over-tcp"|tostring)] | join("|")' "$WORK/naive-dual/proxy.json" 2>/dev/null)"
check "Naive YAML 自签场景内嵌 ca 且不写 skip-cert-verify" "true|false" \
    "$(jq -r '[(has("ca")|tostring), (has("skip-cert-verify")|tostring)] | join("|")' "$WORK/naive-dual/proxy.json" 2>/dev/null)"
check "Naive 元数据记录监听网络" "tcp+udp|true" \
    "$(jq -r '[."naive-in-8443".network, (."naive-in-8443".yaml|tostring)] | join("|")' "$WORK/naive-dual/metadata.json" 2>/dev/null)"
check "Naive 创建后输出分享链接" yes \
    "$(grep -q '^naive+https://user' "$WORK/naive-dual/out.log" && echo yes || echo no)"
check "Naive 创建未触发回滚" no "$([ -e "$WORK/naive-dual/rollback" ] && echo yes || echo no)"

add_naive_case naive-udp udp cubic
naive_udp_rc=$?
check_rc "Naive 仅 UDP 入站创建成功" 0 "$naive_udp_rc"
check "Naive 仅 UDP 入站写入 network=udp" udp "$(jq -r '.inbounds[0].network' "$WORK/naive-udp/config.json" 2>/dev/null)"
check "Naive 非 bbr 拥塞控制写入 quic_congestion_control" cubic \
    "$(jq -r '.inbounds[0].quic_congestion_control' "$WORK/naive-udp/config.json" 2>/dev/null)"
check "Naive 仅 UDP 的 YAML 协议为 quic" quic "$(jq -r '.protocol' "$WORK/naive-udp/proxy.json" 2>/dev/null)"
check "Naive 仅 UDP 的分享链接使用 naive+quic" yes \
    "$(grep -q '^naive+quic://' "$WORK/naive-udp/out.log" && echo yes || echo no)"
check "Naive 仅 UDP 的元数据记录 network=udp" udp \
    "$(jq -r '."naive-in-8443".network' "$WORK/naive-udp/metadata.json" 2>/dev/null)"

add_naive_case naive-tcp tcp reno
naive_tcp_rc=$?
check_rc "Naive 仅 TCP 入站创建成功" 0 "$naive_tcp_rc"
check "Naive 仅 TCP 入站写入 network=tcp" tcp "$(jq -r '.inbounds[0].network' "$WORK/naive-tcp/config.json" 2>/dev/null)"
check "Naive 仅 TCP 的分享链接仍使用 naive+https" yes \
    "$(grep -q '^naive+https://' "$WORK/naive-tcp/out.log" && echo yes || echo no)"

# 端口占用判定：Naive 默认双协议，显式 tcp/udp 时只占对应传输层。
load_fn _check_port_in_singbox_file
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443}]}\n' > "$WORK/port-dual.json"
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"network":"udp"}]}\n' > "$WORK/port-udp.json"
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"network":"tcp"}]}\n' > "$WORK/port-tcp.json"
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"network":["udp"]}]}\n' > "$WORK/port-udp-array.json"
check_rc "Naive 默认入站占用 TCP 端口" 0 "$(_check_port_in_singbox_file "$WORK/port-dual.json" 8443 tcp; echo $?)"
check_rc "Naive 默认入站占用 UDP 端口" 0 "$(_check_port_in_singbox_file "$WORK/port-dual.json" 8443 udp; echo $?)"
check_rc "Naive 仅 UDP 入站不占用 TCP 端口" 1 "$(_check_port_in_singbox_file "$WORK/port-udp.json" 8443 tcp; echo $?)"
check_rc "Naive 仅 UDP 入站占用 UDP 端口" 0 "$(_check_port_in_singbox_file "$WORK/port-udp.json" 8443 udp; echo $?)"
check_rc "Naive 仅 TCP 入站不占用 UDP 端口" 1 "$(_check_port_in_singbox_file "$WORK/port-tcp.json" 8443 udp; echo $?)"
check_rc "Naive 数组形式 network 也按 UDP 判定" 0 "$(_check_port_in_singbox_file "$WORK/port-udp-array.json" 8443 udp; echo $?)"
check_rc "排除自身 tag 后不再判定为端口冲突" 1 \
    "$(_check_port_in_singbox_file "$WORK/port-dual.json" 8443 udp naive-in-8443; echo $?)"

# 修改监听协议：写 .network / 删 .network，且不产生 tcp+udp。
modify_naive_net() { # 目录名 网络参数 拥塞控制参数
    local dir="$WORK/$1" net="$2" cc="$3" expected_node expected_meta
    mkdir -p "$dir"
    cp "$WORK/certs/example.com.crt" "$dir/example.com.pem"
    printf 'key\n' > "$dir/example.com.key"
    printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"users":[{"username":"alice","password":"naivepw"}],"tls":{"enabled":true,"server_name":"example.com","certificate_path":"%s","key_path":"%s"}}]}\n' \
        "$dir/example.com.pem" "$dir/example.com.key" > "$dir/config.json"
    printf '{"naive-in-8443":{"serverName":"example.com","skipVerify":true,"network":"tcp+udp","yaml":true}}\n' > "$dir/metadata.json"
    printf 'proxies: []\n' > "$dir/clash.yaml"
    printf '{"inbounds":[],"outbounds":[]}\n' > "$dir/relay.json"
    expected_node=$(jq -cS --arg tag naive-in-8443 '.inbounds[] | select(.tag == $tag)' "$dir/config.json")
    expected_meta=$(jq -cS --arg tag naive-in-8443 '.[$tag] // {}' "$dir/metadata.json")
    (
        load_fn _modify_node_apply; load_fn _atomic_modify_json; load_fn _atomic_modify_json_locked
        SINGBOXLITE_LOCK_HELD=1
        SINGBOX_DIR="$dir"; CONFIG_FILE="$dir/config.json"; METADATA_FILE="$dir/metadata.json"
        CLASH_YAML_FILE="$dir/clash.yaml"; RELAY_CONFIG_FILE="$dir/relay.json"
        SINGBOX_BIN="$dir/absent-core"
        _main_tx_begin() { printf '%s' "$dir/tx"; }
        _main_create_tx_snapshot() { mkdir -p "$1"; return 0; }
        _main_tx_cleanup() { :; }
        _main_tx_commit() { :; }
        _restore_full_transaction_snapshot() { return 0; }
        _validate_protected_yaml_metadata() { return 0; }
        _is_argo_inbound_tag() { return 1; }
        _is_shadowtls_inner_tag() { return 1; }
        _detect_main_node_variant() { printf 'naive'; }
        _check_port_conflict() { return 1; }
        _refresh_modified_node_artifacts() { return 0; }
        _check_combined_config_files() { return 0; }
        _manage_service() { return 0; }
        _modify_node_apply naive-in-8443 "$expected_node" "$expected_meta" "" naive_network_cc "$net" "$cc"
    ) > "$dir/out.log" 2>&1
}

modify_naive_net modify-udp udp cubic
modify_udp_rc=$?
check_rc "Naive 修改为仅 UDP 成功" 0 "$modify_udp_rc"
check "Naive 修改后写入 network=udp 与 cubic" "udp|cubic" \
    "$(jq -r '[.inbounds[0].network, .inbounds[0].quic_congestion_control] | join("|")' "$WORK/modify-udp/config.json" 2>/dev/null)"
check "Naive 修改后元数据同步监听网络" udp \
    "$(jq -r '."naive-in-8443".network' "$WORK/modify-udp/metadata.json" 2>/dev/null)"
check "Naive 修改不会把拥塞控制写到配置根部" false \
    "$(jq -r 'has("quic_congestion_control")' "$WORK/modify-udp/config.json" 2>/dev/null)"

modify_naive_net modify-dual '' ''
modify_dual_rc=$?
check_rc "Naive 修改回双协议成功" 0 "$modify_dual_rc"
check "Naive 改回双协议时删除 network 与拥塞控制字段" "false|false" \
    "$(jq -r '[(.inbounds[0] | has("network") | tostring), (.inbounds[0] | has("quic_congestion_control") | tostring)] | join("|")' "$WORK/modify-dual/config.json" 2>/dev/null)"
check "Naive 改回双协议时元数据记为 tcp+udp" tcp+udp \
    "$(jq -r '."naive-in-8443".network' "$WORK/modify-dual/metadata.json" 2>/dev/null)"

# 添加菜单与修改菜单必须列出 Naive 及 Hy2 的 1.14 新选项。
(
    load_fn _show_add_node_menu
    clear() { :; }
    server_ip=192.0.2.10
    _run_main_create_transaction() { printf '%s\n' "$1" >> "$WORK/add-menu-dispatch"; return 0; }
    _show_add_node_menu <<< "11"
    _show_add_node_menu <<< "12"
) > "$WORK/add-menu.log" 2>&1
check "添加菜单同时列出 Naive 与批量创建节点" yes \
    "$(grep -q '\[11\].*Naive' "$WORK/add-menu.log" && grep -q '\[12\].*批量创建节点' "$WORK/add-menu.log" && echo yes || echo no)"
check "添加菜单选择 11/12 分别进入 Naive 与批量创建" "_add_naive
_batch_create_nodes" "$(cat "$WORK/add-menu-dispatch" 2>/dev/null)"
check "修改菜单提供 Hy2 混淆与 BBR 配置入口" yes \
    "$(grep -qF '6) 修改 QUIC 混淆 (Salamander / Gecko)' "$ROOT/singbox.sh" && grep -qF '9) 修改 BBR 拥塞配置' "$ROOT/singbox.sh" && echo yes || echo no)"
check "修改菜单提供 Naive 监听协议与拥塞控制入口" yes \
    "$(grep -qF '6) 修改监听协议与 QUIC 拥塞控制' "$ROOT/singbox.sh" && echo yes || echo no)"

# --- 六、进阶转发：Hy2 增强参数与 Naive 渲染 ------------------------------

load_relay_fn _relay_hy2_obfs_json
load_relay_fn _relay_hy2_obfs_link_params
load_relay_fn _relay_hy2_clash_obfs_json
load_relay_fn _relay_hy2_bbr_valid
load_relay_fn _relay_naive_network_mode
load_relay_fn _relay_token_type_supported
load_relay_fn _relay_udp_landing_capable
load_relay_fn _json_config_port_conflict

check "转发脚本无混淆时输出 null" null "$(_relay_hy2_obfs_json '' pw)"
check "转发脚本 salamander obfs" '{"type":"salamander","password":"obfs-pw"}' \
    "$(_relay_hy2_obfs_json salamander obfs-pw)"
check "转发脚本 gecko 包长透传" '{"type":"gecko","password":"obfs-pw","min_packet_size":800,"max_packet_size":1000}' \
    "$(_relay_hy2_obfs_json gecko obfs-pw 800 1000)"
_relay_hy2_obfs_json gecko pw 900 100 >/dev/null 2>&1
check_rc "转发脚本拒绝非法 gecko 包长" 1 $?
_relay_hy2_obfs_json other pw >/dev/null 2>&1
check_rc "转发脚本拒绝未知混淆类型" 1 $?
check "转发脚本链接参数默认包长不扩展" '&obfs=gecko&obfs-password=pw' \
    "$(_relay_hy2_obfs_link_params gecko pw)"
check "转发脚本链接参数非默认包长扩展" '&obfs=gecko&obfs-password=pw&minPacketSize=800&maxPacketSize=1000' \
    "$(_relay_hy2_obfs_link_params gecko pw 800 1000)"
check "转发脚本链接参数做 URL 编码" '&obfs=salamander&obfs-password=a%26b' \
    "$(_relay_hy2_obfs_link_params salamander 'a&b')"
check "转发脚本空口令不输出混淆参数" "" "$(_relay_hy2_obfs_link_params salamander '')"
check "转发脚本 Clash 字段带 gecko 包长" '{"obfs":"gecko","obfs-password":"p","obfs-min-packet-size":800,"obfs-max-packet-size":1000}' \
    "$(_relay_hy2_clash_obfs_json '{"type":"gecko","password":"p","min_packet_size":800,"max_packet_size":1000}')"
check "转发脚本 Clash 字段无混淆为空对象" '{}' "$(_relay_hy2_clash_obfs_json 'null')"
for ok_bbr in '' standard conservative aggressive; do
    _relay_hy2_bbr_valid "$ok_bbr"
    check_rc "转发脚本 BBR 合法值被接受: ${ok_bbr:-空}" 0 $?
done
_relay_hy2_bbr_valid turbo >/dev/null 2>&1
check_rc "转发脚本 BBR 非法值被拒绝" 1 $?

check "Naive 入站缺失 network 视为双协议" tcp+udp "$(_relay_naive_network_mode '{"type":"naive"}')"
check "Naive 入站 network=tcp 归一为 tcp" tcp "$(_relay_naive_network_mode '{"network":"tcp"}')"
check "Naive 入站 network=udp 归一为 udp" udp "$(_relay_naive_network_mode '{"network":"udp"}')"
check "Naive 入站数组 network 归一为双协议" tcp+udp "$(_relay_naive_network_mode '{"network":["tcp","udp"]}')"
check "Naive 入站单元素数组 network 归一为 udp" udp "$(_relay_naive_network_mode '{"network":["udp"]}')"
check_rc "独占凭据支持 naive 落地" 0 "$(_relay_token_type_supported naive; echo $?)"
check_rc "独占凭据拒绝未知协议" 1 "$(_relay_token_type_supported unknown; echo $?)"
check_rc "UDP 直通矩阵认可 naive 落地" 0 "$(_relay_udp_landing_capable naive; echo $?)"

printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443}]}\n' > "$WORK/relay-dual.json"
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"network":"tcp"}]}\n' > "$WORK/relay-tcp.json"
printf '{"inbounds":[{"type":"naive","tag":"naive-in-8443","listen_port":8443,"network":"udp"}]}\n' > "$WORK/relay-udp.json"
check_rc "转发脚本判 Naive 默认入站占 UDP" 0 "$(_json_config_port_conflict "$WORK/relay-dual.json" 8443 udp; echo $?)"
check_rc "转发脚本判 Naive 默认入站占 TCP" 0 "$(_json_config_port_conflict "$WORK/relay-dual.json" 8443 tcp; echo $?)"
check_rc "转发脚本判 Naive 仅 TCP 入站不占 UDP" 1 "$(_json_config_port_conflict "$WORK/relay-tcp.json" 8443 udp; echo $?)"
check_rc "转发脚本判 Naive 仅 UDP 入站不占 TCP" 1 "$(_json_config_port_conflict "$WORK/relay-udp.json" 8443 tcp; echo $?)"

# 落地侧 Naive 出站：不写 insecure/alpn/certificate_path，自签时内嵌 PEM 证书。
mkdir -p "$WORK/relay"
make_fake_singbox "$WORK/relay/sing-box"
naive_node() { # 证书路径 SNI 网络(JSON 片段)
    printf '{"type":"naive","tag":"naive-in-8443","listen_port":8443,"users":[{"username":"alice","password":"naivepw"}],"tls":{"enabled":true,"server_name":"%s","certificate_path":"%s","key_path":"%s"}%s}' \
        "$2" "$1" "$WORK/certs/example.com.key" "$3"
}

(
    load_relay_fn _relay_resolve_sni; load_relay_fn _relay_clash_lookup
    load_relay_fn _relay_tls_cert_matches_name; load_relay_fn _relay_render_landing_naive
    _relay_render_landing_naive "$(naive_node "$WORK/certs/example.com.crt" example.com '')" 192.0.2.10 8443 insecure
) > "$WORK/landing-naive.json" 2>"$WORK/landing-naive.err"
check_rc "Naive 落地出站渲染成功" 0 $?
check "Naive 落地出站类型与凭据" "naive|alice|naivepw|192.0.2.10|8443" \
    "$(jq -r '[.type, .username, .password, .server, (.server_port|tostring)] | join("|")' "$WORK/landing-naive.json" 2>/dev/null)"
check "Naive 落地出站开启 UoT" true "$(jq -r '.udp_over_tcp.enabled' "$WORK/landing-naive.json" 2>/dev/null)"
check "Naive 落地出站不写 insecure/alpn/certificate_path" "false|false|false" \
    "$(jq -r '[(.tls | has("insecure") | tostring), (.tls | has("alpn") | tostring), (.tls | has("certificate_path") | tostring)] | join("|")' "$WORK/landing-naive.json" 2>/dev/null)"
check "Naive 落地自签时内嵌 PEM 证书" true \
    "$(jq -r '(.tls.certificate[0] // "") | startswith("-----BEGIN CERTIFICATE-----")' "$WORK/landing-naive.json" 2>/dev/null)"
check "Naive 落地双协议入站不启用 quic" false "$(jq -r '.quic // false' "$WORK/landing-naive.json" 2>/dev/null)"

(
    load_relay_fn _relay_resolve_sni; load_relay_fn _relay_clash_lookup
    load_relay_fn _relay_tls_cert_matches_name; load_relay_fn _relay_render_landing_naive
    _relay_render_landing_naive "$(naive_node "$WORK/certs/example.com.crt" example.com ',"network":"udp"')" 192.0.2.10 8443 insecure
) > "$WORK/landing-naive-quic.json" 2>/dev/null
check "Naive 仅 UDP 入站的落地出站启用 quic" true \
    "$(jq -r '.quic // false' "$WORK/landing-naive-quic.json" 2>/dev/null)"

(
    load_relay_fn _relay_resolve_sni; load_relay_fn _relay_clash_lookup
    load_relay_fn _relay_tls_cert_matches_name; load_relay_fn _relay_render_landing_naive
    _relay_render_landing_naive "$(naive_node "$WORK/certs/example.com.crt" example.com '')" 192.0.2.10 8443 strict
) > "$WORK/landing-naive-strict.json" 2>/dev/null
check "Naive 落地可信证书不内嵌 ca" false \
    "$(jq -r '.tls | has("certificate")' "$WORK/landing-naive-strict.json" 2>/dev/null)"

(
    load_relay_fn _relay_resolve_sni; load_relay_fn _relay_clash_lookup
    load_relay_fn _relay_tls_cert_matches_name; load_relay_fn _relay_render_landing_naive
    _relay_render_landing_naive "$(naive_node "$WORK/absent.crt" example.com '')" 192.0.2.10 8443 insecure
) >/dev/null 2>&1
check_rc "Naive 落地证书不可读时拒绝渲染" 1 $?
(
    load_relay_fn _relay_resolve_sni; load_relay_fn _relay_clash_lookup
    load_relay_fn _relay_tls_cert_matches_name; load_relay_fn _relay_render_landing_naive
    _relay_render_landing_naive "$(naive_node "$WORK/certs/other.example.com.crt" example.com '')" 192.0.2.10 8443 insecure
) >/dev/null 2>&1
check_rc "Naive 落地证书不覆盖 SNI 时拒绝渲染" 1 $?

# 落地侧 Hy2 出站：混淆/BBR/跳端口周期透传，Chrome parrot 按证书公钥算法自动判定。
hy2_node() { # 证书路径 携带的扩展字段
    printf '{"type":"hysteria2","tag":"hy2-in-8443","listen_port":8443,"users":[{"password":"hy2pw"}]%s,"tls":{"enabled":true,"server_name":"example.com","certificate_path":"%s","key_path":"%s"}}' \
        "$2" "$1" "$WORK/certs/example.com.key"
}
load_relay_fn _relay_resolve_sni
load_relay_fn _relay_clash_lookup
load_relay_fn _relay_cert_is_ed25519
load_relay_fn _relay_render_landing_hysteria2
load_relay_fn _relay_tls_insecure_json
load_relay_fn _relay_tls_stamp_outbound
load_relay_fn _relay_tls_cert_matches_name
load_relay_fn _relay_render_landing_naive
load_relay_fn _relay_render_landing_outbound

hy2_full=$(_relay_render_landing_hysteria2 \
    "$(hy2_node "$WORK/certs/example.com.crt" ',"obfs":{"type":"gecko","password":"obfspw","min_packet_size":800,"max_packet_size":1000},"bbr_profile":"aggressive","hop_interval":10,"hop_interval_max":"30s"')" \
    192.0.2.10 8443 insecure on 2>/dev/null)
check "Hy2 落地出站透传 gecko 混淆与包长" "gecko|obfspw|800|1000" \
    "$(printf '%s' "$hy2_full" | jq -r '[.obfs.type, .obfs.password, (.obfs.min_packet_size|tostring), (.obfs.max_packet_size|tostring)] | join("|")' 2>/dev/null)"
check "Hy2 落地出站透传 BBR 配置" aggressive "$(printf '%s' "$hy2_full" | jq -r '.bbr_profile' 2>/dev/null)"
check "Hy2 落地出站口令与节点凭据一致" hy2pw \
    "$(printf '%s' "$hy2_full" | jq -r '.password' 2>/dev/null)"
check "Hy2 落地出站把纯数字跳端口周期转为秒" "10s|30s" \
    "$(printf '%s' "$hy2_full" | jq -r '[.hop_interval, .hop_interval_max] | join("|")' 2>/dev/null)"
check "Hy2 落地显式开启 Chrome parrot 时不写关闭键" false \
    "$(printf '%s' "$hy2_full" | jq -r '.disable_chrome_parrot // false' 2>/dev/null)"
check "Hy2 落地自签策略写入 tls.insecure" true "$(printf '%s' "$hy2_full" | jq -r '.tls.insecure // false' 2>/dev/null)"

hy2_off=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/example.com.crt" '')" 192.0.2.10 8433 strict off 2>/dev/null)
check "Hy2 落地显式关闭 Chrome parrot" true "$(printf '%s' "$hy2_off" | jq -r '.disable_chrome_parrot // false' 2>/dev/null)"
check "Hy2 落地可信证书不写 tls.insecure" false "$(printf '%s' "$hy2_off" | jq -r '.tls.insecure // false' 2>/dev/null)"

WARN_LOG="$WORK/chrome-parrot-warn"
: > "$WARN_LOG"
hy2_auto_ed=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/ed25519-cert.crt" '')" 192.0.2.10 8443 insecure 2>/dev/null)
check "Hy2 落地遇到 Ed25519 证书自动关闭 Chrome parrot" true \
    "$(printf '%s' "$hy2_auto_ed" | jq -r '.disable_chrome_parrot // false' 2>/dev/null)"
check "Hy2 落地自动关闭 Chrome parrot 时给出告警" yes \
    "$(grep -q 'Ed25519' "$WARN_LOG" && echo yes || echo no)"
hy2_auto_rsa=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/example.com.crt" '')" 192.0.2.10 8443 insecure 2>/dev/null)
check "Hy2 落地遇到 RSA 证书保持 Chrome parrot" false \
    "$(printf '%s' "$hy2_auto_rsa" | jq -r '.disable_chrome_parrot // false' 2>/dev/null)"
WARN_LOG=""

hy2_standard=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/example.com.crt" '')" 192.0.2.10 8443 insecure on standard 2>/dev/null)
check "Hy2 落地 standard 不写 bbr_profile" false "$(printf '%s' "$hy2_standard" | jq -r 'has("bbr_profile")' 2>/dev/null)"
hy2_hop_bad=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/example.com.crt" '')" 192.0.2.10 8443 insecure on '' 'abc' 2>/dev/null; echo "rc=$?")
check_rc "Hy2 落地拒绝非法跳端口周期" 1 "${hy2_hop_bad##rc=}"
hy2_hop_ok=$(_relay_render_landing_hysteria2 "$(hy2_node "$WORK/certs/example.com.crt" '')" 192.0.2.10 8443 insecure on '' '15' '2m' 2>/dev/null)
check "Hy2 落地按参数拼接跳端口周期" "15s|2m" \
    "$(printf '%s' "$hy2_hop_ok" | jq -r '[.hop_interval, .hop_interval_max] | join("|")' 2>/dev/null)"

hy2_outbound=$(_relay_render_landing_outbound \
    "$(hy2_node "$WORK/certs/example.com.crt" ',"obfs":{"type":"salamander","password":"obfspw"}')" \
    192.0.2.10 8443 main hy2-in-8443 insecure off aggressive 7 9 2>/dev/null)
check "Hy2 落地统一入口转发 parrot/BBR/跳端口参数" "true|aggressive|7s|9s" \
    "$(printf '%s' "$hy2_outbound" | jq -r '[(.disable_chrome_parrot // false | tostring), (.bbr_profile // ""), (.hop_interval // ""), (.hop_interval_max // "")] | join("|")' 2>/dev/null)"
check "Hy2 落地统一入口保留 salamander 混淆" salamander \
    "$(printf '%s' "$hy2_outbound" | jq -r '.obfs.type' 2>/dev/null)"
naive_outbound=$(_relay_render_landing_outbound \
    "$(naive_node "$WORK/certs/example.com.crt" example.com '')" 192.0.2.10 8443 main naive-in-8443 insecure 2>/dev/null)
check "统一落地入口支持 naive 协议" "naive|alice" "$(printf '%s' "$naive_outbound" | jq -r '[.type, .username] | join("|")' 2>/dev/null)"

# 入口侧渲染：Naive/Hy2 的 inbound、分享链接与 Clash proxy 共用同一份凭据。
SINGBOX_BIN="$WORK/relay/sing-box"
RELAY_CLASH_YAML="$WORK/relay/absent-clash.yaml"
RELAY_DEFAULT_SNI=example.com
_cert_sha256_hex() {
    openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | \
        awk -F= 'NR==1 { gsub(":", "", $2); print tolower($2) }'
}
load_relay_fn _relay_tls_pin_param
load_relay_fn _relay_render_entry_inbound
load_relay_fn _relay_render_entry_proxy
load_relay_fn _relay_tls_stamp_proxy

hy2_entry=$(_relay_render_entry_inbound hysteria2 hy2-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Hy2 入口" obfspw '' insecure '' 512 1200 2>/dev/null)
check "入口 Hy2 默认混淆为 salamander" "salamander|obfspw" \
    "$(printf '%s' "$hy2_entry" | jq -r '[.inbound.obfs.type, .inbound.obfs.password] | join("|")' 2>/dev/null)"
check "入口 Hy2 链接带 salamander 混淆参数" yes \
    "$(printf '%s' "$hy2_entry" | jq -r '.link' 2>/dev/null | grep -qF 'obfs=salamander&obfs-password=obfspw' && echo yes || echo no)"
check "入口 Hy2 信封保留口令与端口跳跃字段" "obfspw|" \
    "$(printf '%s' "$hy2_entry" | jq -r '[.obfs_password, .port_range] | join("|")' 2>/dev/null)"
check "入口 Hy2 入站写入 alpn h3" h3 "$(printf '%s' "$hy2_entry" | jq -r '.inbound.tls.alpn[0]' 2>/dev/null)"
check "入口 Hy2 入站口令与分享链接一致" true \
    "$(printf '%s' "$hy2_entry" | jq -r '(.inbound.users[0].password) == (.link | split("://")[1] | split("@")[0])' 2>/dev/null)"

hy2_entry_gecko=$(_relay_render_entry_inbound hysteria2 hy2-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Hy2 入口" obfspw 20000-20100 insecure gecko 800 1000 2>/dev/null)
check "入口 Hy2 gecko 入站混淆带包长" "gecko|obfspw|800|1000" \
    "$(printf '%s' "$hy2_entry_gecko" | jq -r '[.inbound.obfs.type, .inbound.obfs.password, (.inbound.obfs.min_packet_size|tostring), (.inbound.obfs.max_packet_size|tostring)] | join("|")' 2>/dev/null)"
check "入口 Hy2 gecko 链接带扩展包长" yes \
    "$(printf '%s' "$hy2_entry_gecko" | jq -r '.link' 2>/dev/null | grep -qF 'obfs=gecko&obfs-password=obfspw&minPacketSize=800&maxPacketSize=1000' && echo yes || echo no)"
check "入口 Hy2 链接保留端口跳跃" yes \
    "$(printf '%s' "$hy2_entry_gecko" | jq -r '.link' 2>/dev/null | grep -qF 'mport=20000-20100' && echo yes || echo no)"

naive_entry_dual=$(_relay_render_entry_inbound naive naive-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Naive 入口" '' '' insecure tcp+udp 2>/dev/null)
check "入口 Naive 双协议不写 network 字段" false \
    "$(printf '%s' "$naive_entry_dual" | jq -r '.inbound | has("network")' 2>/dev/null)"
check "入口 Naive 入站不写 tls.alpn" false \
    "$(printf '%s' "$naive_entry_dual" | jq -r '.inbound.tls | has("alpn")' 2>/dev/null)"
check "入口 Naive 入站口令与分享链接一致" true \
    "$(printf '%s' "$naive_entry_dual" | jq -r '(.inbound.users[0].password) == (.link | split("://")[1] | split("@")[0] | split(":")[1])' 2>/dev/null)"
check "入口 Naive 双协议链接为 naive+https" yes \
    "$(printf '%s' "$naive_entry_dual" | jq -r '.link' 2>/dev/null | grep -q '^naive+https://' && echo yes || echo no)"
check "入口 Naive 链接不带 insecure" no \
    "$(printf '%s' "$naive_entry_dual" | jq -r '.link' 2>/dev/null | grep -q 'insecure' && echo yes || echo no)"

naive_entry_udp=$(_relay_render_entry_inbound naive naive-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Naive 入口" '' '' insecure udp 2>/dev/null)
check "入口 Naive 仅 UDP 写入 network=udp" udp \
    "$(printf '%s' "$naive_entry_udp" | jq -r '.inbound.network' 2>/dev/null)"
check "入口 Naive 仅 UDP 链接为 naive+quic" yes \
    "$(printf '%s' "$naive_entry_udp" | jq -r '.link' 2>/dev/null | grep -q '^naive+quic://' && echo yes || echo no)"

naive_entry_tcp=$(_relay_render_entry_inbound naive naive-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Naive 入口" '' '' insecure tcp 2>/dev/null)
check "入口 Naive 仅 TCP 写入 network=tcp" tcp \
    "$(printf '%s' "$naive_entry_tcp" | jq -r '.inbound.network' 2>/dev/null)"
naive_entry_bad=$(_relay_render_entry_inbound naive naive-in-8443 8443 example.com \
    "$WORK/certs/example.com.crt" "$WORK/certs/example.com.key" 192.0.2.10 "Naive 入口" '' '' insecure quic 2>/dev/null; echo "rc=$?")
check_rc "入口 Naive 拒绝非法监听网络" 1 "${naive_entry_bad##rc=}"

hy2_proxy=$(_relay_render_entry_proxy hysteria2 "$hy2_entry" 192.0.2.10 "Hy2 入口" 2>/dev/null)
check "入口 Hy2 Clash 节点类型与口令" "hysteria2|32" \
    "$(printf '%s' "$hy2_proxy" | jq -r '[.type, (.password | length | tostring)] | join("|")' 2>/dev/null)"
check "入口 Hy2 Clash 节点口令与入站一致" true \
    "$(printf '%s' "$hy2_proxy" | jq -r --argjson e "$hy2_entry" '.password == $e.inbound.users[0].password' 2>/dev/null)"
check "入口 Hy2 Clash 节点带 salamander 混淆且无包长键" "salamander|obfspw|false" \
    "$(printf '%s' "$hy2_proxy" | jq -r '[.obfs, ."obfs-password", (has("obfs-min-packet-size")|tostring)] | join("|")' 2>/dev/null)"
check "入口 Hy2 Clash 节点按自签策略写 skip-cert-verify" true \
    "$(printf '%s' "$hy2_proxy" | jq -r '.["skip-cert-verify"] // false' 2>/dev/null)"

hy2_proxy_gecko=$(_relay_render_entry_proxy hysteria2 "$hy2_entry_gecko" 192.0.2.10 "Hy2 入口" 2>/dev/null)
check "入口 Hy2 Clash 节点带 gecko 包长" "800|1000" \
    "$(printf '%s' "$hy2_proxy_gecko" | jq -r '[(."obfs-min-packet-size"|tostring), (."obfs-max-packet-size"|tostring)] | join("|")' 2>/dev/null)"
check "入口 Hy2 Clash 节点保留端口跳跃" 20000-20100 \
    "$(printf '%s' "$hy2_proxy_gecko" | jq -r '.ports // ""' 2>/dev/null)"

hy2_env_custom=$(jq -cn --argjson e "$hy2_entry" '$e
    | .inbound.bbr_profile = "aggressive"
    | .inbound.obfs = null
    | .obfs_password = ""
    | .tls_policy = "strict"
    | .port_range = "20000-20100"')
hy2_proxy_custom=$(_relay_render_entry_proxy hysteria2 "$hy2_env_custom" 192.0.2.10 "Hy2 入口" 2>/dev/null)
check "入口 Hy2 Clash 节点透传 bbr-profile" aggressive \
    "$(printf '%s' "$hy2_proxy_custom" | jq -r '."bbr-profile" // ""' 2>/dev/null)"
check "入口 Hy2 无混淆时不写 obfs 字段" false \
    "$(printf '%s' "$hy2_proxy_custom" | jq -r 'has("obfs")' 2>/dev/null)"
check "入口 Hy2 可信证书不写 skip-cert-verify" false \
    "$(printf '%s' "$hy2_proxy_custom" | jq -r 'has("skip-cert-verify")' 2>/dev/null)"
check "入口 Hy2 Clash 节点保留端口跳跃字段" 20000-20100 \
    "$(printf '%s' "$hy2_proxy_custom" | jq -r '.ports // ""' 2>/dev/null)"

naive_proxy=$(_relay_render_entry_proxy naive "$naive_entry_udp" 192.0.2.10 "Naive 入口" 2>/dev/null)
check "入口 Naive Clash 节点基础字段" "naive|quic|true|true" \
    "$(printf '%s' "$naive_proxy" | jq -r '[.type, .protocol, (.udp|tostring), (."udp-over-tcp"|tostring)] | join("|")' 2>/dev/null)"
check "入口 Naive Clash 节点自签时内嵌 ca" true \
    "$(printf '%s' "$naive_proxy" | jq -r '(.ca // "") | startswith("-----BEGIN CERTIFICATE-----")' 2>/dev/null)"
check "入口 Naive Clash 节点永不写 skip-cert-verify" false \
    "$(printf '%s' "$naive_proxy" | jq -r 'has("skip-cert-verify")' 2>/dev/null)"

naive_proxy_dual=$(_relay_render_entry_proxy naive "$naive_entry_dual" 192.0.2.10 "Naive 入口" 2>/dev/null)
check "入口 Naive 双协议 Clash 协议为 https" https \
    "$(printf '%s' "$naive_proxy_dual" | jq -r '.protocol' 2>/dev/null)"
naive_env_strict=$(jq -cn --argjson e "$naive_entry_dual" '$e | .tls_policy = "strict"')
naive_proxy_strict=$(_relay_render_entry_proxy naive "$naive_env_strict" 192.0.2.10 "Naive 入口" 2>/dev/null)
check "入口 Naive 可信证书不内嵌 ca" false \
    "$(printf '%s' "$naive_proxy_strict" | jq -r 'has("ca")' 2>/dev/null)"

echo
if [ "$fail" -eq 0 ]; then
    echo "全部通过"
    exit 0
fi
echo "失败 ${fail} 项"
exit 1
