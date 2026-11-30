#!/bin/bash
#==============================================================================
#  sing-box 一键安装脚本  (single-file installer)
#  协议: VLESS-Reality / Hysteria2 / TUIC v5 / AnyTLS / Shadowsocks-2022
#        / Trojan / VMess-WS-TLS(Cloudflare Argo)
#  订阅: 内置 HTTP 订阅服务 (v2ray base64 / Clash-Mihomo / sing-box 客户端)
#  系统: Debian Ubuntu Rocky Alma CentOS Fedora Alpine (systemd / openrc)
#
#  安装: bash <(curl -Ls https://raw.githubusercontent.com/500wango/singbox-onekey/main/sb.sh)
#  管理: sb
#==============================================================================

export LANG=en_US.UTF-8
umask 022

# ------------------------------ 基本常量 ------------------------------
SB_RAW_URL="${SB_RAW_URL:-https://raw.githubusercontent.com/500wango/singbox-onekey/main/sb.sh}"
WORK_DIR="${WORK_DIR:-/etc/sing-box}"
BIN="${WORK_DIR}/sing-box"
CONF="${WORK_DIR}/config.json"
META="${WORK_DIR}/meta.json"
SUB_DIR="${WORK_DIR}/sub"
LOG_DIR="${WORK_DIR}/logs"
SB_VERSION="${SB_VERSION:-latest}"
# Reality 伪装目标: 需支持 TLS1.3 与 h2; 可用 SNI=xxx 覆盖
DEFAULT_SNI="${DEFAULT_SNI:-www.iij.ad.jp}"

# 环境变量:
#   PORT=起始端口(连续占用 8 个) SNI=Reality伪装域名 UUID=指定UUID
#   IP_MODE=auto|dual|v4|v6 (默认auto, 双栈机器同时生成IPv4+IPv6节点) IPV4=xx IPV6=xx
#   ENABLE_ARGO=1 ARGO_DOMAIN=xx ARGO_AUTH=token|json
#   SUB_PORT=订阅端口 DISABLE_SUB=1 不装订阅 OPEN_PORTS=1 自动放行防火墙
#   HY2_OBFS=1|0 (默认1, Salamander混淆) HY2_OBFS_PASSWORD=自定义混淆密码
#   HY2_HOP=auto|0|起始-结束 (默认auto, Hy2 UDP端口跳跃) HY2_HOP_INTERVAL=30
#   CFIP/CFPORT=Argo 优选域名/端口   SB_VERSION=1.14.4 固定内核版本

# ------------------------------ 输出函数 ------------------------------
if [ -t 1 ]; then
    C_R=$'\033[1;91m'; C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'
    C_P=$'\033[1;35m'; C_B=$'\033[1;36m'; C_N=$'\033[0m'
else
    C_R=""; C_G=""; C_Y=""; C_P=""; C_B=""; C_N=""
fi
info()  { printf '%s %s\n' "${C_B}[信息]${C_N}" "$*"; }
ok()    { printf '%s %s\n' "${C_G}[完成]${C_N}" "$*"; }
warn()  { printf '%s %s\n' "${C_Y}[注意]${C_N}" "$*"; }
err()   { printf '%s %s\n' "${C_R}[错误]${C_N}" "$*" >&2; }
die()   { err "$*"; exit 1; }
title() { printf '%s\n' "${C_P}$*${C_N}"; }
line()  { printf '%s\n' "${C_Y}----------------------------------------------------------------${C_N}"; }
need()  { command -v "$1" >/dev/null 2>&1; }
ask() {
    local q=$1 d=$2 a
    printf '%s' "${C_Y}${q}${C_N}${d:+ [$d]}: " >&2
    if ! read -r a; then
        # 标准输入已关闭(如 CI/管道结束), 直接退出, 避免死循环
        printf '\n' >&2
        exit 0
    fi
    printf '%s' "${a:-$d}"
}

# ------------------------------ 环境检测 ------------------------------
detect_os() {
    OS_ID=unknown; PKG=""; INIT=nohup
    if [ -r /etc/os-release ]; then . /etc/os-release; OS_ID=${ID:-unknown}; fi
    if need apk;        then PKG=apk
    elif need apt-get;  then PKG=apt
    elif need dnf;      then PKG=dnf
    elif need yum;      then PKG=yum
    fi
    [ -n "$PKG" ] || die "无法识别包管理器 (apt / dnf / yum / apk 均不存在)"
    if need systemctl && systemctl show-environment >/dev/null 2>&1; then
        INIT=systemd
    elif need rc-service && [ -d /etc/init.d ]; then
        INIT=openrc
    else
        INIT=nohup
    fi
}

pkg_install() {
    local p missing=()
    for p in "$@"; do need "$p" || missing+=("$p"); done
    [ ${#missing[@]} -eq 0 ] && return 0
    info "安装依赖: ${missing[*]}"
    case "$PKG" in
        apt) DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1
             DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1 ;;
        dnf) dnf install -y -q "${missing[@]}" >/dev/null 2>&1 ;;
        yum) yum install -y -q "${missing[@]}" >/dev/null 2>&1 ;;
        apk) apk add --no-cache "${missing[@]}" >/dev/null 2>&1 ;;
    esac
    return 0
}
require_root() { [ "$(id -u)" -eq 0 ] || die "请用 root 运行: su - 或 sudo -i"; }

arch_detect() {
    ARCH_RAW=$(uname -m)
    case "$ARCH_RAW" in
        x86_64|amd64)   ARCH=amd64 ;;
        i386|i686|x86)  ARCH=386 ;;
        aarch64|arm64)  ARCH=arm64 ;;
        armv7l|armv7)   ARCH=armv7 ;;
        armv6l)         ARCH=armv6 ;;
        armv5tel)       ARCH=armv5 ;;
        s390x)          ARCH=s390x ;;
        riscv64)        ARCH=riscv64 ;;
        loongarch64)    ARCH=loong64 ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
    LIBC=""
    if [ -f /etc/alpine-release ] || (ldd /bin/sh 2>/dev/null | grep -qi musl); then LIBC="-musl"; fi
}

# ------------------------------ 网络/下载 ------------------------------
dl() {
    if need curl; then
        curl -fL --retry 2 --retry-delay 1 --connect-timeout 15 --max-time 900 -o "$2" "$1" 2>/dev/null
    elif need wget; then
        wget -q -T 25 -t 2 -O "$2" "$1" 2>/dev/null
    else
        return 1
    fi
}

dl_mirror() {
    local u
    for u in \
        "https://github.com/$1" \
        "https://ghfast.top/https://github.com/$1" \
        "https://gh-proxy.com/https://github.com/$1" \
        "https://ghproxy.net/https://github.com/$1"
    do
        dl "$u" "$2" && [ -s "$2" ] && return 0
    done
    return 1
}

api_json() {
    if need curl; then curl -fsSL --connect-timeout 10 --max-time 30 "$1" 2>/dev/null
    else wget -q -T 15 -O - "$1" 2>/dev/null; fi
}

is_ipv6() {
    local raw=${1//[\[\]]/}
    [[ "$raw" == *:* ]]
}

ip_raw() { # 去掉 IPv6 外层方括号 (用于 YAML/JSON server 字段、nc 等)
    printf '%s' "${1//[\[\]]/}"
}

ip_url() { # IPv6 自动包方括号 (用于 URI / HTTP 订阅地址), IPv4/域名原样返回
    local raw; raw=$(ip_raw "$1")
    [ -n "$raw" ] || return 0
    if [[ "$raw" == *:* ]]; then printf '[%s]' "$raw"
    else printf '%s' "$raw"; fi
}

get_public_ipv4() {
    local ip url
    for url in https://api.ipify.org https://ipv4.ip.sb https://v4.ident.me; do
        ip=$(curl -4 -fsm 5 "$url" 2>/dev/null | tr -d '\r\n ')
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            printf '%s' "$ip"; return 0
        fi
    done
    return 1
}

get_public_ipv6() {
    local ip url
    for url in https://api6.ipify.org https://ipv6.ip.sb https://v6.ident.me https://api64.ipify.org; do
        ip=$(curl -6 -fsm 5 "$url" 2>/dev/null | tr -d '\r\n ')
        if [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9A-Fa-f:]+$ ]]; then
            printf '%s' "$ip"; return 0
        fi
    done
    return 1
}

get_public_ip() {
    local ip
    ip=$(get_public_ipv4) && { printf '%s' "$ip"; return 0; }
    ip=$(get_public_ipv6) && { printf '%s' "$ip"; return 0; }
    printf '127.0.0.1'
}

get_isp() {
    local j v
    # 依次尝试多个免费接口, 任一成功即返回
    j=$(api_json "https://ipwho.is/")
    if [ -n "$j" ]; then
        v=$(printf '%s' "$j" | jq -r 'select(.success==true) | (.country_code//"XX")+"-"+(.connection.isp//.connection.org//"ISP")' 2>/dev/null)
        [ -n "$v" ] && { printf '%s' "${v// /_}"; return; }
    fi
    v=$(curl -fsm 6 https://ipinfo.io/org 2>/dev/null)
    if [ -n "$v" ]; then
        local cc; cc=$(curl -fsm 6 https://ipinfo.io/country 2>/dev/null)
        printf '%s' "${cc:-XX}-${v// /_}" | tr -d '\n'; return
    fi
    j=$(api_json "http://ip-api.com/json/?fields=countryCode,isp")
    if [ -n "$j" ]; then
        v=$(printf '%s' "$j" | jq -r '(.countryCode//"XX")+"-"+(.isp//"ISP")' 2>/dev/null)
        [ -n "$v" ] && { printf '%s' "${v// /_}"; return; }
    fi
    j=$(api_json "https://api.ip.sb/geoip")
    if [ -n "$j" ]; then
        v=$(printf '%s' "$j" | jq -r '(.country_code//"XX")+"-"+(.isp//.organization//"ISP")' 2>/dev/null)
        [ -n "$v" ] && { printf '%s' "${v// /_}"; return; }
    fi
    printf 'NODE'
}

port_free() {
    local p=$1 proto=$2
    port_reserved "$p" && return 1
    need ss || return 0
    if [ "$proto" = udp ]; then
        ss -Hlun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$" && return 1
    else
        ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$" && return 1
    fi
    return 0
}

# 判断端口是否已被本脚本占用 (仅统计已启用协议 + 预留的 vmess/订阅端口)
port_reserved() {
    local p=$1
    [ "${SB_RESERVING:-1}" = "1" ] || return 1
    [ "$p" = "${SB_ALLOW_PORT:-}" ] && return 1
    [ -f "$META" ] || return 1
    local used
    used=$(jq -r '
        (.enabled // []) as $en
        | [ (if ($en|index("reality")) then .reality.port else empty end),
            (if ($en|index("hy2")) then .hy2.port else empty end),
            (if ($en|index("tuic")) then .tuic.port else empty end),
            (if ($en|index("anytls")) then .anytls.port else empty end),
            (if ($en|index("trojan")) then .trojan.port else empty end),
            (if ($en|index("ss2022")) then .ss2022.port else empty end),
            .vmess.port, .sub.port ]
        | map(select(. != null and . != 0)) | join(" ")' "$META" 2>/dev/null)
    case " $used " in *" $p "*) return 0 ;; esac
    # 避免新协议端口落入已启用的 Hy2 端口跳跃范围内
    local hs he
    hs=$(jq -r 'if ((.enabled//[])|index("hy2"))!=null then (.hy2.hop_start//0) else 0 end' "$META" 2>/dev/null)
    he=$(jq -r 'if ((.enabled//[])|index("hy2"))!=null then (.hy2.hop_end//0) else 0 end' "$META" 2>/dev/null)
    if [[ "$hs" =~ ^[0-9]+$ ]] && [[ "$he" =~ ^[0-9]+$ ]] && (( hs > 0 && he > hs && p >= hs && p <= he )); then
        return 0
    fi
    return 1
}

pick_block() { # 安装用: 从起始值向上找连续 8 个可用端口块
    local start=$1 i b
    for i in $(seq 0 500); do
        b=$((start + i))
        (( b < 1024 || b + 8 > 65535 )) && continue
        if port_free $b tcp && port_free $((b+1)) udp && port_free $((b+2)) udp \
           && port_free $((b+3)) tcp && port_free $((b+4)) tcp && port_free $((b+5)) tcp \
           && port_free $((b+6)) tcp && port_free $((b+7)) tcp; then
            printf '%s' "$b"; return 0
        fi
    done
    printf '%s' "$1"
}

pick_one() { # 单个新协议用: 从起始值向上找第一个空闲且未被占用的端口
    local start=$1 proto=$2 i p
    for i in $(seq 0 900); do
        p=$((start + i))
        (( p < 1024 || p > 65535 )) && continue
        port_free "$p" "$proto" && { printf '%s' "$p"; return 0; }
    done
    printf '%s' "$1"
}

open_firewall() { # open_firewall 20338/tcp 20339/udp ...
    # 策略: 把本机所有"会拦入站"的防火墙都放行, 覆盖四层
    #   1. ufw        2. firewalld
    #   3. nftables: 优先往"已存在且 hook input 且 policy drop"的表里插规则
    #      (这是最容易漏的一层: 独立 inet 表, iptables -L 完全看不到)
    #   4. iptables: policy drop 时才需要插
    # OPEN_PORTS=0 跳过; OPEN_PORTS=1 额外在无 drop 策略时也建规则(显式白名单)
    local mode=${OPEN_PORTS:-auto}
    if [ "$mode" = "0" ]; then
        info "已跳过防火墙配置 (OPEN_PORTS=0)"
        return 0
    fi

    local r p pr p_colon p_dash touched=0

    # ---------- 1. ufw ----------
    if need ufw && ufw status 2>/dev/null | grep -qi active; then
        for r in "$@"; do
            p=${r%/*}; pr=${r#*/}; p_colon=${p//-/:}
            ufw allow in "${p_colon}/${pr}" >/dev/null 2>&1
        done
        ok "ufw 已放行: $*"
        touched=1
    fi

    # ---------- 2. firewalld ----------
    if need firewall-cmd && systemctl is-active firewalld >/dev/null 2>&1; then
        for r in "$@"; do
            p=${r%/*}; pr=${r#*/}; p_dash=${p//:/-}
            firewall-cmd --permanent --add-port="${p_dash}/${pr}" >/dev/null 2>&1
        done
        firewall-cmd --reload >/dev/null 2>&1
        ok "firewalld 已放行: $*"
        touched=1
    fi

    # ---------- 3. nftables (含独立表) ----------
    local nft_chains=""
    if need nft; then
        # 找出所有 hook input 且 policy drop 的链; 注意 nft -j 里表名在 chain.table
        nft_chains=$(nft -j list ruleset 2>/dev/null | jq -r '
            .nftables[]?
            | select(has("chain"))
            | .chain
            | select((.hook // "") == "input" and (.policy // "accept") == "drop")
            | "\(.family)\u001f\(.table)\u001f\(.name)"' 2>/dev/null | sort -u)
    fi
    if [ -n "$nft_chains" ]; then
        local fam tbl chn added
        while IFS=$'\x1f' read -r fam tbl chn; do
            [ -n "$fam" ] && [ -n "$tbl" ] && [ -n "$chn" ] || continue
            added=0
            for r in "$@"; do
                p=${r%/*}; pr=${r#*/}; p_dash=${p//:/-}
                # insert 默认加到链首, 保证先于 drop 命中
                if nft insert rule "$fam" "$tbl" "$chn" "$pr" dport "$p_dash" counter accept 2>/tmp/nft_err; then
                    added=$((added+1))
                else
                    err "nft 放行失败 ($fam $tbl $chn $pr $p_dash): $(tr -d '\n' </tmp/nft_err)"
                fi
            done
            if [ "$added" -gt 0 ]; then
                # 回读验证: 确认规则真的在链里
                if nft list chain "$fam" "$tbl" "$chn" 2>/dev/null | grep -q "dport"; then
                    ok "nftables 已放行 $added 条规则 (表: $fam $tbl, 链: $chn)"
                else
                    err "nft 规则写入后回读失败 (表: $fam $tbl)"
                fi
                touched=1
            fi
        done <<< "$nft_chains"
        warn "nft 规则是内存态, 重启后失效。持久化: nft list ruleset > /etc/nftables.conf && systemctl enable nftables"
    elif [ "$mode" = "1" ] && need nft; then
        local nft_fam
        for nft_fam in inet ip6; do
            nft list chain "$nft_fam" filter input >/dev/null 2>&1 || continue
            for r in "$@"; do
                p=${r%/*}; pr=${r#*/}; p_dash=${p//:/-}
                nft insert rule "$nft_fam" filter input "$pr" dport "$p_dash" counter accept 2>/dev/null
            done
            ok "nftables(${nft_fam} filter) 已放行: $*"
            touched=1
        done
    fi

    # ---------- 4. iptables / ip6tables (policy drop 才需要) ----------
    local ipt_cmd ipt_save
    for ipt_cmd in iptables ip6tables; do
        need "$ipt_cmd" || continue
        [ "$ipt_cmd" = iptables ] && ipt_save="/etc/iptables/rules.v4" || ipt_save="/etc/iptables/rules.v6"
        local pol
        pol=$("$ipt_cmd" -S INPUT 2>/dev/null | awk '/^-P INPUT/ {print $3; exit}')
        if [ "$pol" = "DROP" ]; then
            for r in "$@"; do
                p=${r%/*}; pr=${r#*/}; p_colon=${p//-/:}
                "$ipt_cmd" -C INPUT -p "$pr" --dport "$p_colon" -j ACCEPT 2>/dev/null || \
                    "$ipt_cmd" -I INPUT 1 -p "$pr" --dport "$p_colon" -j ACCEPT 2>/dev/null
            done
            ok "${ipt_cmd}(INPUT policy drop) 已放行: $*"
            warn "${ipt_cmd} 规则重启后可能失效, 持久化: netfilter-persistent save 或 ${ipt_cmd}-save > ${ipt_save}"
            touched=1
        elif [ "$mode" = "1" ]; then
            for r in "$@"; do
                p=${r%/*}; pr=${r#*/}; p_colon=${p//-/:}
                "$ipt_cmd" -C INPUT -p "$pr" --dport "$p_colon" -j ACCEPT 2>/dev/null || \
                    "$ipt_cmd" -I INPUT 2 -p "$pr" --dport "$p_colon" -j ACCEPT 2>/dev/null
            done
            ok "${ipt_cmd} 已放行: $*"
            touched=1
        fi
    done

    [ "$touched" -eq 0 ] && info "本机未检测到会拦截入站的防火墙 (ufw/firewalld/nft/iptables/ip6tables 均放行)"
    # 云厂商安全组是另一层, 脚本改不了, 必须提醒
    printf '  %s注意%s: 云厂商安全组(AWS/阿里云/腾讯云/Contabo 等)需在控制台单独放行, 脚本无法修改。\n' "$C_Y" "$C_N"
    return 0
}

# ------------------------------ Hy2 端口跳跃 ------------------------------
# 通过内核 NAT 将 UDP 端口段重定向到 Hysteria2 主监听端口, 避免单端口长期 UDP 被限速/QoS
# 优先使用独立 nftables 表 (inet sb_hy2_hop / ip sb_hy2_hop), 兼容回退到 iptables/ip6tables 独立链 (SB_HY2_HOP)
parse_hop_range() { # parse_hop_range "20000-25000" -> "20000 25000"
    local spec=${1//:/-} s e
    [[ "$spec" =~ ^([0-9]+)-([0-9]+)$ ]] || return 1
    s=${BASH_REMATCH[1]}; e=${BASH_REMATCH[2]}
    (( s >= 1024 && e <= 65535 && s < e )) || return 1
    printf '%s %s' "$s" "$e"
}

udp_range_listening() { # 检查 [s,e] 内是否有外部 UDP 监听端口 (排除 ignore_port)
    local s=$1 e=$2 ignore=${3:-0} lp
    need ss || return 1
    while IFS= read -r lp; do
        [[ "$lp" =~ ^[0-9]+$ ]] || continue
        [ "$lp" = "$ignore" ] && continue
        if (( lp >= s && lp <= e )); then
            printf '%s' "$lp"
            return 0
        fi
    done < <(ss -Hlun 2>/dev/null | awk '{print $4}' | sed -n 's/.*[:.]\([0-9][0-9]*\)$/\1/p' | sort -un)
    return 1
}

pick_hop_range() { # pick_hop_range <base_port> -> "start end"
    local base=${1:-30000} cand s e
    for cand in \
        20000-25000 30000-35000 40000-45000 50000-55000 \
        25000-30000 35000-40000 45000-50000 \
        21000-22000 31000-32000 41000-42000 51000-52000
    do
        s=${cand%-*}; e=${cand#*-}
        # 不与本脚本 8 端口块重叠 (避免劫持 TUIC UDP 端口)
        (( e >= base && s <= base + 7 )) && continue
        udp_range_listening "$s" "$e" >/dev/null && continue
        printf '%s %s' "$s" "$e"
        return 0
    done
    # 兜底: 避开 base 所在区间选 1000 端口段
    if (( base < 40000 )); then printf '45000 46000'; else printf '20000 21000'; fi
}

validate_hop_range() { # validate_hop_range <start> <end> <tuic_port> <hy2_port>
    local s=$1 e=$2 tp=${3:-0} hp=${4:-0} clash
    (( s >= 1024 && e <= 65535 && s < e )) || { err "端口跳跃范围不合法 (需在 1024-65535 且起始 < 结束)"; return 1; }
    if [ "${tp:-0}" -gt 0 ] && (( s <= tp && tp <= e )); then
        err "跳跃范围 ${s}-${e} 包含 TUIC 端口 ${tp}/udp, 会劫持 TUIC 流量, 请避开该端口"
        return 1
    fi
    clash=$(udp_range_listening "$s" "$e" "$hp" || true)
    [ -n "$clash" ] && warn "跳跃范围 ${s}-${e} 内检测到已有 UDP 监听端口 ${clash}, 请确认不冲突"
    return 0
}

clear_hy2_hop() {
    if need nft; then
        nft delete table inet sb_hy2_hop >/dev/null 2>&1 || true
        nft delete table ip sb_hy2_hop >/dev/null 2>&1 || true
        nft delete table ip6 sb_hy2_hop >/dev/null 2>&1 || true
    fi
    local cmd
    for cmd in iptables ip6tables; do
        need "$cmd" || continue
        while "$cmd" -t nat -D PREROUTING -j SB_HY2_HOP >/dev/null 2>&1; do :; done
        while "$cmd" -t nat -D OUTPUT -d 127.0.0.1/32 -j SB_HY2_HOP >/dev/null 2>&1; do :; done
        while "$cmd" -t nat -D OUTPUT -d ::1/128 -j SB_HY2_HOP >/dev/null 2>&1; do :; done
        while "$cmd" -t nat -D OUTPUT -j SB_HY2_HOP >/dev/null 2>&1; do :; done
        "$cmd" -t nat -F SB_HY2_HOP >/dev/null 2>&1 || true
        "$cmd" -t nat -X SB_HY2_HOP >/dev/null 2>&1 || true
    done
    return 0
}

apply_hy2_hop() { # apply_hy2_hop <start> <end> <target_port>
    local s=$1 e=$2 hp=$3
    HOP_BACKEND=""
    [[ "$s" =~ ^[0-9]+$ ]] && [[ "$e" =~ ^[0-9]+$ ]] && [[ "$hp" =~ ^[0-9]+$ ]] || return 1
    (( s >= 1024 && e <= 65535 && s < e && hp > 0 )) || return 1
    clear_hy2_hop

    # 1) 优先使用 nftables 独立表 (双栈 inet -> 回退独立 ip + ip6)
    if need nft && nft list ruleset >/dev/null 2>&1; then
        if nft -f - >/dev/null 2>&1 <<EOF
table inet sb_hy2_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport ${s}-${e} counter redirect to :${hp}
    }
    chain output {
        type nat hook output priority -100; policy accept;
        ip daddr 127.0.0.1 udp dport ${s}-${e} counter redirect to :${hp}
        ip6 daddr ::1 udp dport ${s}-${e} counter redirect to :${hp}
    }
}
EOF
        then
            if nft list table inet sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}"; then
                HOP_BACKEND="nftables(inet)"
                return 0
            fi
            nft delete table inet sb_hy2_hop >/dev/null 2>&1 || true
        fi

        local nft4=0 nft6=0
        if nft -f - >/dev/null 2>&1 <<EOF
table ip sb_hy2_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport ${s}-${e} counter redirect to :${hp}
    }
    chain output {
        type nat hook output priority -100; policy accept;
        ip daddr 127.0.0.1 udp dport ${s}-${e} counter redirect to :${hp}
    }
}
EOF
        then
            if nft list table ip sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}"; then
                nft4=1
            else
                nft delete table ip sb_hy2_hop >/dev/null 2>&1 || true
            fi
        fi

        if nft -f - >/dev/null 2>&1 <<EOF
table ip6 sb_hy2_hop {
    chain prerouting {
        type nat hook prerouting priority dstnat; policy accept;
        udp dport ${s}-${e} counter redirect to :${hp}
    }
    chain output {
        type nat hook output priority -100; policy accept;
        ip6 daddr ::1 udp dport ${s}-${e} counter redirect to :${hp}
    }
}
EOF
        then
            if nft list table ip6 sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}"; then
                nft6=1
            else
                nft delete table ip6 sb_hy2_hop >/dev/null 2>&1 || true
            fi
        fi

        if [ "$nft4" -eq 1 ] && [ "$nft6" -eq 1 ]; then
            HOP_BACKEND="nftables(ip+ip6)"; return 0
        elif [ "$nft4" -eq 1 ]; then
            HOP_BACKEND="nftables(ip)"; return 0
        elif [ "$nft6" -eq 1 ]; then
            HOP_BACKEND="nftables(ip6)"; return 0
        fi
    fi

    # 2) 回退 iptables / ip6tables 独立链 (IPv4 与 IPv6 各自独立尝试, 兼容纯 IPv6 VPS)
    local ipt4=0 ipt6=0
    if need iptables && iptables -t nat -L >/dev/null 2>&1; then
        if iptables -t nat -N SB_HY2_HOP >/dev/null 2>&1 && \
           iptables -t nat -A SB_HY2_HOP -p udp --dport "${s}:${e}" -j REDIRECT --to-ports "$hp" >/dev/null 2>&1 && \
           iptables -t nat -I PREROUTING 1 -j SB_HY2_HOP >/dev/null 2>&1; then
            iptables -t nat -I OUTPUT 1 -d 127.0.0.1/32 -j SB_HY2_HOP >/dev/null 2>&1 || true
            iptables -t nat -S SB_HY2_HOP 2>/dev/null | grep -q -- "--to-ports ${hp}" && ipt4=1
        fi
    fi
    if need ip6tables && ip6tables -t nat -L >/dev/null 2>&1; then
        if ip6tables -t nat -N SB_HY2_HOP >/dev/null 2>&1 && \
           ip6tables -t nat -A SB_HY2_HOP -p udp --dport "${s}:${e}" -j REDIRECT --to-ports "$hp" >/dev/null 2>&1 && \
           ip6tables -t nat -I PREROUTING 1 -j SB_HY2_HOP >/dev/null 2>&1; then
            ip6tables -t nat -I OUTPUT 1 -d ::1/128 -j SB_HY2_HOP >/dev/null 2>&1 || true
            ip6tables -t nat -S SB_HY2_HOP 2>/dev/null | grep -q -- "--to-ports ${hp}" && ipt6=1
        fi
    fi

    if [ "$ipt4" -eq 1 ] && [ "$ipt6" -eq 1 ]; then
        HOP_BACKEND="iptables+ip6tables"; return 0
    elif [ "$ipt4" -eq 1 ]; then
        HOP_BACKEND="iptables"; return 0
    elif [ "$ipt6" -eq 1 ]; then
        HOP_BACKEND="ip6tables"; return 0
    fi

    clear_hy2_hop
    return 1
}

hy2_hop_active() { # 检查内核里是否真的存在 Hy2 端口跳跃规则
    local hp=${1:-$(meta_get .hy2.port)}
    [ -n "$hp" ] || return 1
    if need nft; then
        nft list table inet sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}" && { printf 'nftables(inet)'; return 0; }
        local n4=0 n6=0
        nft list table ip sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}" && n4=1
        nft list table ip6 sb_hy2_hop 2>/dev/null | grep -q "redirect to :${hp}" && n6=1
        [ "$n4" -eq 1 ] && [ "$n6" -eq 1 ] && { printf 'nftables(ip+ip6)'; return 0; }
        [ "$n4" -eq 1 ] && { printf 'nftables(ip)'; return 0; }
        [ "$n6" -eq 1 ] && { printf 'nftables(ip6)'; return 0; }
    fi
    local i4=0 i6=0
    if need iptables; then
        iptables -t nat -S SB_HY2_HOP 2>/dev/null | grep -q -- "--to-ports ${hp}" && i4=1
    fi
    if need ip6tables; then
        ip6tables -t nat -S SB_HY2_HOP 2>/dev/null | grep -q -- "--to-ports ${hp}" && i6=1
    fi
    [ "$i4" -eq 1 ] && [ "$i6" -eq 1 ] && { printf 'iptables+ip6tables'; return 0; }
    [ "$i4" -eq 1 ] && { printf 'iptables'; return 0; }
    [ "$i6" -eq 1 ] && { printf 'ip6tables'; return 0; }
    return 1
}

sync_hy2_hop() { # 根据 meta.json 同步端口跳跃 NAT 规则
    [ -f "$META" ] || return 0
    local hs he hp
    hs=$(meta_get .hy2.hop_start); he=$(meta_get .hy2.hop_end); hp=$(meta_get .hy2.port)
    if proto_on hy2 && [[ "$hs" =~ ^[0-9]+$ ]] && [[ "$he" =~ ^[0-9]+$ ]] && (( hs > 0 && he > hs )) && [[ "$hp" =~ ^[0-9]+$ ]] && (( hp > 0 )); then
        apply_hy2_hop "$hs" "$he" "$hp"
        return $?
    else
        clear_hy2_hop
        return 0
    fi
}

# ------------------------------ 端口可达性自检 ------------------------------
# 判断"本机在看/本机可连/外部可连", 把"配置错/防火墙拦/上游拦"三种情况区分开
public_ipv4() { get_public_ipv4 2>/dev/null || true; }
public_ipv6() { get_public_ipv6 2>/dev/null || true; }

tcp_probe() { # tcp_probe <host> <port> [timeout_sec] (同时兼容 IPv4 与 IPv6)
    local host; host=$(ip_raw "$1")
    local port=$2 sec=${3:-3}
    if need python3; then
        python3 -c '
import socket, sys
h, p, t = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
af = socket.AF_INET6 if ":" in h else socket.AF_INET
s = socket.socket(af, socket.SOCK_STREAM)
s.settimeout(t)
try:
    s.connect((h, p))
finally:
    s.close()
' "$host" "$port" "$sec" >/dev/null 2>&1
    else
        timeout "$sec" bash -c "echo > /dev/tcp/$host/$port" 2>/dev/null
    fi
}

port_reachable() { # port_reachable <port> <tcp|udp> [pub4] [pub6]
    local p=$1 pr=$2 pub4=${3:-} pub6=${4:-}
    # 1) 本机是否在监听
    local listening=0
    if need ss; then
        if [ "$pr" = udp ]; then
            ss -Hlun 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$" && listening=1
        else
            ss -Hltn 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}$" && listening=1
        fi
    fi
    [ "$listening" -eq 1 ] || { printf 'notlistening'; return; }
    [ "$pr" = udp ] && { printf 'ok'; return; }   # UDP 无法用 TCP 探测, 监听即可
    # 2) 本机回环连通 (IPv4 127.0.0.1 或 IPv6 ::1)
    tcp_probe 127.0.0.1 "$p" 3 || tcp_probe "::1" "$p" 3 || { printf 'localblocked'; return; }
    # 3) 用本机公网 IP 自连(能测出仅本机可达的 NAT 情况)
    if [ -n "$pub4" ]; then
        tcp_probe "$pub4" "$p" 4 && { printf 'ok'; return; }
        [ -n "$pub6" ] && tcp_probe "$pub6" "$p" 4 && { printf 'ok'; return; }
        printf 'natonly'; return
    elif [ -n "$pub6" ]; then
        tcp_probe "$pub6" "$p" 4 && { printf 'ok'; return; }
        printf 'natonly'; return
    fi
    printf 'ok'
}

check_ports_report() { # check_ports_report <base> <subp>
    local base=$1 subp=$2 r res bad=0 pub pub6 pname
    pub=$(public_ipv4)
    pub6=$(public_ipv6)
    line
    title "  端口自检"
    line
    printf '  %-7s %-5s %-10s %-8s %s\n' 端口 协议 用途 本机状态 结果
    for r in \
        "$base/tcp:$((base+0)):reality" \
        "$((base+1))/udp:$((base+1)):hy2" \
        "$((base+2))/udp:$((base+2)):tuic" \
        "$((base+3))/tcp:$((base+3)):anytls" \
        "$((base+4))/tcp:$((base+4)):trojan" \
        "$((base+5))/tcp:$((base+5)):ss2022" \
        "$((base+6))/tcp:$((base+6)):订阅" \
        "$((base+7))/tcp:$((base+7)):vmess/argo"
    do
        local rp=${r%%:*} rest=${r#*:}
        local pn=${rest%%:*} pname=${rest#*:}
        # 只检查已启用协议对应的端口; 未启用的跳过
        local noskip=0
        case "$pname" in
            reality|hy2|tuic|anytls|trojan|ss2022) proto_on "$pname" && noskip=1 ;;
            vmess/argo) proto_on vmess && noskip=1 ;;
            *) noskip=1 ;;
        esac
        [ "$noskip" -eq 0 ] && continue
        res=$(port_reachable "${rp%/*}" "${rp#*/}" "$pub" "$pub6")
        case "$res" in
            ok)           printf '  %-7s %-5s %-10s %-8s %s\n' "${rp%/*}" "${rp#*/}" "$pname" "监听中" "${C_G}正常${C_N}" ;;
            notlistening) printf '  %-7s %-5s %-10s %-8s %s\n' "${rp%/*}" "${rp#*/}" "$pname" "未监听" "${C_R}异常${C_N}"; bad=1 ;;
            localblocked) printf '  %-7s %-5s %-10s %-8s %s\n' "${rp%/*}" "${rp#*/}" "$pname" "本机拒连" "${C_R}异常${C_N}"; bad=1 ;;
            natonly)      printf '  %-7s %-5s %-10s %-8s %s\n' "${rp%/*}" "${rp#*/}" "$pname" "仅内网" "${C_Y}需映射${C_N}"; bad=1 ;;
        esac
    done
    local hy_hs hy_he hy_hp hy_obfs hy_be
    hy_hs=$(meta_get .hy2.hop_start); hy_he=$(meta_get .hy2.hop_end)
    hy_hp=$(meta_get .hy2.port); hy_obfs=$(meta_get .hy2.obfs)
    if proto_on hy2 && [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then
        if hy_be=$(hy2_hop_active "$hy_hp"); then
            printf '  %-13s %-5s %-10s %-8s %s\n' "${hy_hs}-${hy_he}" "udp" "hy2-hop" "转发->${hy_hp}" "${C_G}正常 (${hy_be})${C_N}"
        else
            printf '  %-13s %-5s %-10s %-8s %s\n' "${hy_hs}-${hy_he}" "udp" "hy2-hop" "规则缺失" "${C_R}异常${C_N}"
            bad=1
        fi
    fi
    line
    if proto_on hy2; then
        printf '  Hy2 抗QoS: 混淆=%s   端口跳跃=%s\n' \
            "${hy_obfs:-未开启}" \
            "$(if [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then printf 'UDP %s-%s -> %s (间隔 %ss)' "$hy_hs" "$hy_he" "$hy_hp" "$(meta_get .hy2.hop_interval)"; else printf '未开启'; fi)"
    fi
    if [ "$bad" -ne 0 ]; then
        warn "存在异常端口或转发规则。若上面显示'未监听'但服务在跑, 先看 $LOG_DIR/sing-box.log; 跳跃规则缺失可在菜单里重新应用"
    else
        ok "已启用协议的端口在本机侧全部就绪"
    fi

    # 云厂商安全组放行清单(脚本改不到这一层, 直接给出可复制的规则)
    local need_tcp="" need_udp="" t
    for r in \
        "$base/tcp:$((base+0)):reality" \
        "$((base+1))/udp:$((base+1)):hy2" \
        "$((base+2))/udp:$((base+2)):tuic" \
        "$((base+3))/tcp:$((base+3)):anytls" \
        "$((base+4))/tcp:$((base+4)):trojan" \
        "$((base+5))/tcp:$((base+5)):ss2022" \
        "$((base+6))/tcp:$((base+6)):订阅" \
        "$((base+7))/tcp:$((base+7)):vmess/argo"
    do
        # 注意: local 不能在同一行给多个变量赋值(bash 陷阱), 分开写
        local rp2="${r%%:*}"
        local rest2="${r#*:}"
        local pname2="${rest2#*:}"
        local keep=0
        case "$pname2" in
            reality|hy2|tuic|anytls|trojan|ss2022) proto_on "$pname2" && keep=1 ;;
            vmess/argo) proto_on vmess && keep=1 ;;
            *) keep=1 ;;
        esac
        [ "$keep" -eq 1 ] || continue
        case "${rp2#*/}" in
            udp) need_udp="$need_udp ${rp2%/*}" ;;
            *)   need_tcp="$need_tcp ${rp2%/*}" ;;
        esac
    done
    if proto_on hy2 && [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then
        need_udp="$need_udp ${hy_hs}-${hy_he}"
    fi
    printf '\n  %s云厂商安全组需要放行的端口%s (脚本改不到, 需在控制台手动加):\n' "$C_Y" "$C_N"
    [ -n "$(echo $need_tcp | tr -d ' ')" ] && \
        printf '    TCP  %s\n' "$(echo $need_tcp | tr ' ' ',' | sed 's/,/, /g')"
    [ -n "$(echo $need_udp | tr -d ' ')" ] && \
        printf '    UDP  %s\n' "$(echo $need_udp | tr ' ' ',' | sed 's/,/, /g')"
    if proto_on hy2 && [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then
        printf '    省事做法: 放行 TCP %s-%s、UDP %s-%s 以及 Hy2 跳跃段 UDP %s-%s\n' "$base" "$((base+7))" "$base" "$((base+7))" "$hy_hs" "$hy_he"
    else
        printf '    省事做法: 直接放行 TCP %s-%s 与 UDP %s-%s 整段\n' "$base" "$((base+7))" "$base" "$((base+7))"
    fi
    printf '    别忘了保留 TCP 22 (SSH), 否则会把自己锁在外面\n'
    [ -n "$pub6" ] && printf '    IPv6 机器请在安全组中同时放行 IPv6 源地址 (::/0)\n'

    printf '\n  %s本机侧正常 ≠ 外部能连%s。从另一台机器验证:\n' "$C_Y" "$C_N"
    if [ -n "$pub" ]; then
        printf '    curl -4 -m 5 http://%s:%s/          (IPv4 订阅端口, 返回 404 正常; 超时=被拦)\n' "$pub" "$subp"
        printf '    nc -4 -vz %s %s\n' "$pub" "$base"
    fi
    if [ -n "$pub6" ]; then
        printf '    curl -6 -g -m 5 "http://[%s]:%s/"    (IPv6 订阅端口, 返回 404 正常; 超时=被拦)\n' "$pub6" "$subp"
        printf '    nc -6 -vz %s %s\n' "$pub6" "$base"
    fi
    if [ -z "$pub" ] && [ -z "$pub6" ]; then
        printf '    curl -m 5 http://<你的公网IP>:%s/     (订阅端口, 返回 404 正常; 超时=被拦)\n' "$subp"
        printf '    nc -vz <你的公网IP> %s\n' "$base"
    fi
    printf '  若外部超时而本机正常, 拦截在云厂商安全组或上游机房, 需在控制台放行或开工单。\n'
}

# ------------------------------ 内核安装 ------------------------------
resolve_version() {
    if [ "$SB_VERSION" != "latest" ]; then VER=${SB_VERSION#v}; return 0; fi
    VER=$(api_json "https://api.github.com/repos/SagerNet/sing-box/releases/latest" \
          | jq -r '.tag_name//empty' 2>/dev/null | sed 's/^v//')
    [ -n "$VER" ] || VER=$(api_json "https://api.github.com/repos/SagerNet/sing-box/tags" \
          | jq -r '.[0].name//empty' 2>/dev/null | sed 's/^v//')
    [ -n "$VER" ] || die "无法获取 sing-box 版本, 请指定 SB_VERSION=1.14.4"
}

install_binary() {
    local name tar want got
    name="sing-box-${VER}-linux-${ARCH}${LIBC}"
    tar="${WORK_DIR}/${name}.tar.gz"
    info "下载 sing-box ${VER} (linux-${ARCH}${LIBC:-/glibc}) ..."
    if ! dl_mirror "SagerNet/sing-box/releases/download/v${VER}/${name}.tar.gz" "$tar"; then
        LIBC=""; name="sing-box-${VER}-linux-${ARCH}"; tar="${WORK_DIR}/${name}.tar.gz"
        info "改用通用包 ${name} ..."
        dl_mirror "SagerNet/sing-box/releases/download/v${VER}/${name}.tar.gz" "$tar" \
            || die "sing-box 下载失败 (网络受限), 可手动放入 ${BIN} 后重试"
    fi
    want=$(api_json "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${VER}" \
        | jq -r --arg n "${name}.tar.gz" '.assets[]?|select(.name==$n)|(.digest//"")' 2>/dev/null | sed 's/^sha256://')
    if [ "${#want}" -eq 64 ]; then
        got=$(sha256sum "$tar" | awk '{print $1}')
        [ "$got" = "$want" ] && ok "sha256 校验通过" || { rm -f "$tar"; die "sha256 校验失败, 已中止安装"; }
    else
        warn "未取到官方 sha256, 跳过校验"
    fi
    tar -xzf "$tar" -C "$WORK_DIR" || die "解压失败"
    install -m 0755 "${WORK_DIR}/${name}/sing-box" "$BIN" || die "安装内核失败"
    rm -rf "${WORK_DIR}/${name}" "$tar"
    info "内核版本: $("$BIN" version | head -1 | awk '{print $3}')"
}

install_cloudflared() {
    local out="${WORK_DIR}/cloudflared"
    case "$ARCH" in amd64|arm64|386|armv7) ;; *) warn "cloudflared 不支持 $ARCH"; return 1 ;; esac
    [ -x "$out" ] && return 0
    info "下载 cloudflared ..."
    dl_mirror "cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}" "$out" \
        || { warn "cloudflared 下载失败"; return 1; }
    chmod +x "$out"
}

# ------------------------------ 密钥/证书 ------------------------------
gen_secret() {
    local l=${1:-24}
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c "$l"
}

new_uuid() {
    [ -r /proc/sys/kernel/random/uuid ] && { cat /proc/sys/kernel/random/uuid; return; }
    "$BIN" generate uuid 2>/dev/null || openssl rand -hex 16 \
        | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12})/\1-\2-\3-\4-\5/'
}

make_cert() {
    mkdir -p "$WORK_DIR"
    openssl ecparam -genkey -name prime256v1 -out "${WORK_DIR}/private.key" 2>/dev/null
    openssl req -new -x509 -days 3650 -key "${WORK_DIR}/private.key" \
        -out "${WORK_DIR}/cert.pem" -subj "/CN=${1:-www.bing.com}" 2>/dev/null
    [ -s "${WORK_DIR}/cert.pem" ] || die "自签证书生成失败"
    chmod 600 "${WORK_DIR}/private.key"
    CERT_SHA=$(openssl x509 -noout -fingerprint -sha256 -in "${WORK_DIR}/cert.pem" \
               | cut -d'=' -f2 | tr 'A-Z' 'a-z' | tr -d ':')
}

reality_keypair() {
    local o; o=$("$BIN" generate reality-keypair)
    RK_PRIV=$(printf '%s' "$o" | awk '/PrivateKey/{print $2}')
    RK_PUB=$(printf '%s' "$o" | awk '/PublicKey/{print $2}')
    [ -n "$RK_PRIV" ] && [ -n "$RK_PUB" ] || die "Reality 密钥生成失败"
    RK_SID=$(openssl rand -hex 8)
}

ss_key() {
    local k; k=$(openssl rand -base64 16 | tr -d '\n')
    jq --arg k "$k" '.ss2022.password=$k' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    printf '%s' "$k"
}

meta_get() { jq -r "$1 // empty" "$META" 2>/dev/null; }
proto_on() { jq -e --arg t "$1" '.enabled|index($t)!=null' "$META" >/dev/null 2>&1; }

# ------------------------------ 服务端配置 ------------------------------
write_config() {
    local tmp="${CONF}.new"
    jq -n \
      --argjson rp "$(meta_get .reality.port)" \
      --argjson hp "$(meta_get .hy2.port)" \
      --argjson tp "$(meta_get .tuic.port)" \
      --argjson ap "$(meta_get .anytls.port)" \
      --argjson sp "$(meta_get .ss2022.port)" \
      --argjson trp "$(meta_get .trojan.port)" \
      --argjson vp "$(meta_get .vmess.port)" \
      --arg uuid "$(meta_get .uuid)" \
      --arg sni "$(meta_get .reality.sni)" \
      --arg rpriv "$(meta_get .reality.private_key)" \
      --arg rsid "$(meta_get .reality.short_id)" \
      --arg hyp "$(meta_get .hy2.password)" \
      --arg hyobfs "$(meta_get .hy2.obfs)" \
      --arg hyobfspw "$(meta_get .hy2.obfs_password)" \
      --arg tpw "$(meta_get .tuic.password)" \
      --arg apw "$(meta_get .anytls.password)" \
      --arg spw "$(meta_get .ss2022.password)" \
      --arg trpw "$(meta_get .trojan.password)" \
      --arg vpath "$(meta_get .vmess.path)" \
      --arg en "$(jq -r '.enabled|join(",")' "$META" 2>/dev/null)" \
      --arg cert "${WORK_DIR}/cert.pem" \
      --arg key "${WORK_DIR}/private.key" \
      --arg logf "${LOG_DIR}/sing-box.log" \
    '
    def on($n): ($en|split(",")|index($n)) != null;
    {
      log: { level:"warn", output:$logf, timestamp:true },
      inbounds: [
        (if on("reality") then {
            type:"vless", tag:"vless-reality", listen:"::", listen_port:$rp,
            users:[{uuid:$uuid, flow:"xtls-rprx-vision"}],
            tls:{ enabled:true, server_name:$sni,
                  reality:{ enabled:true, handshake:{server:$sni, server_port:443},
                            private_key:$rpriv, short_id:[$rsid] } }
        } else empty end),
        (if on("hy2") then ({
            type:"hysteria2", tag:"hysteria2", listen:"::", listen_port:$hp,
            users:[{password:$hyp}],
            masquerade:"https://www.bing.com",
            tls:{ enabled:true, alpn:["h3"], min_version:"1.3", max_version:"1.3",
                  certificate_path:$cert, key_path:$key }
        } + (if $hyobfs != "" and $hyobfspw != "" then {
            obfs:{ type:$hyobfs, password:$hyobfspw }
        } else {} end)) else empty end),
        (if on("tuic") then {
            type:"tuic", tag:"tuic", listen:"::", listen_port:$tp,
            users:[{uuid:$uuid, password:$tpw}],
            congestion_control:"bbr", auth_timeout:"3s",
            tls:{ enabled:true, alpn:["h3"], certificate_path:$cert, key_path:$key }
        } else empty end),
        (if on("anytls") then {
            type:"anytls", tag:"anytls", listen:"::", listen_port:$ap,
            users:[{password:$apw}],
            tls:{ enabled:true, certificate_path:$cert, key_path:$key }
        } else empty end),
        (if on("ss2022") then {
            type:"shadowsocks", tag:"ss2022", listen:"::", listen_port:$sp,
            method:"2022-blake3-aes-128-gcm", password:$spw
        } else empty end),
        (if on("trojan") then {
            type:"trojan", tag:"trojan", listen:"::", listen_port:$trp,
            users:[{password:$trpw}],
            tls:{ enabled:true, certificate_path:$cert, key_path:$key }
        } else empty end),
        (if on("vmess") then {
            type:"vmess", tag:"vmess-argo", listen:"::", listen_port:$vp,
            users:[{uuid:$uuid}],
            transport:{ type:"ws", path:$vpath, early_data_header_name:"Sec-WebSocket-Protocol" }
        } else empty end)
      ],
      outbounds:[{ type:"direct", tag:"direct" }],
      route:{ final:"direct" }
    }' >"$tmp" 2>/tmp/sb_jq.log

    if ! jq -e . "$tmp" >/dev/null 2>&1; then
        err "配置生成失败:"; sed 's/^/    /' /tmp/sb_jq.log | tail -5; rm -f "$tmp"; return 1
    fi
    if ! "$BIN" check -c "$tmp" >/tmp/sb_check.log 2>&1; then
        err "sing-box 配置校验失败:"; sed 's/^/    /' /tmp/sb_check.log | tail -10; rm -f "$tmp"; return 1
    fi
    mv "$tmp" "$CONF"; chmod 600 "$CONF"
    return 0
}

# ------------------------------ 服务 ------------------------------
# svc_state <name>   读取进程状态: running/stopped (nohup 模式用 pidfile)
svc_state() {
    local n=$1 pf="/run/${1}.pid"
    [ -f "$pf" ] || { printf 'stopped'; return; }
    local pid; pid=$(cat "$pf" 2>/dev/null)
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && printf 'running' || printf 'stopped'
}

svc_cmd_nohup() { # svc_cmd_nohup <name> <start|stop|restart> <cmdline>
    local n=$1 a=$2 pf="/run/${1}.pid" cmd=$3 pat
    case "$n" in
        sing-box) pat="${BIN} run -c ${CONF}" ;;
        sb-sub)   pat="subsrv.py" ;;
        sb-argo)  pat="cloudflared tunnel" ;;
    esac
    case "$a" in
        stop)
            if [ -f "$pf" ]; then
                local p; p=$(cat "$pf" 2>/dev/null)
                [ -n "$p" ] && { kill "$p" 2>/dev/null; sleep 1; kill -9 "$p" 2>/dev/null; }
                rm -f "$pf"
            fi
            # 兜底: 按 /proc 命令行匹配(无需 pkill/procps)
            local d pid cl
            for d in /proc/[0-9]*; do
                pid=${d#/proc/}
                [ "$pid" = "$$" ] && continue
                cl=$( { tr '\0' ' ' <"$d/cmdline"; } 2>/dev/null ) || continue
                case "$cl" in *"$pat"*) kill "$pid" 2>/dev/null ;; esac
            done
            ;;
        start|restart)
            [ "$a" = restart ] && svc_cmd_nohup "$n" stop
            # 已有 pidfile: 必须核对该进程确实是本服务且配置路径一致, 否则视为陈旧残留
            if [ -f "$pf" ]; then
                local oldpid oldcl
                oldpid=$(cat "$pf" 2>/dev/null)
                if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null; then
                    oldcl=$( { tr '\0' ' ' <"/proc/${oldpid}/cmdline"; } 2>/dev/null )
                    case "$oldcl" in
                        *"$pat"*) return 0 ;;                 # 确实在跑, 不重复启动
                        *) kill "$oldpid" 2>/dev/null; sleep 1 ;;  # 陈旧 pidfile, 清掉
                    esac
                fi
                rm -f "$pf"
            fi
            mkdir -p "$LOG_DIR" /run
            setsid nohup sh -c "$cmd" >>"${LOG_DIR}/${n}.log" 2>&1 &
            echo $! >"$pf"
            sleep 1
            ;;
    esac
}

write_services() {
    local subp SUB_EXEC; subp=$(meta_get .sub.port)
    SUB_EXEC=$(sub_exec)
    if [ "$INIT" = systemd ]; then
        cat >/etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
User=root
WorkingDirectory=${WORK_DIR}
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
ExecStartPre=-/usr/bin/env bash ${WORK_DIR}/sb.sh --apply-hop
ExecStart=${BIN} run -c ${CONF}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
        if [ "${subp:-0}" != "0" ]; then
            cat >/etc/systemd/system/sb-sub.service <<EOF
[Unit]
Description=sing-box subscription server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${SUB_DIR}
ExecStart=/usr/bin/env ${SUB_EXEC}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
        fi
        systemctl daemon-reload >/dev/null 2>&1
    elif [ "$INIT" = openrc ]; then
        cat >/etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
description="sing-box service"
command="${BIN}"
command_args="run -c ${CONF}"
command_background=true
pidfile="/run/sing-box.pid"
output_log="${LOG_DIR}/openrc.log"
error_log="${LOG_DIR}/openrc.log"
depend() { need net; }
start_pre() {
    [ -f "${WORK_DIR}/sb.sh" ] && /usr/bin/env bash "${WORK_DIR}/sb.sh" --apply-hop >/dev/null 2>&1 || true
}
EOF
        chmod +x /etc/init.d/sing-box
        if [ "${subp:-0}" != "0" ]; then
            cat >/etc/init.d/sb-sub <<EOF
#!/sbin/openrc-run
description="sing-box subscription server"
command="/usr/bin/env"
command_args="${SUB_EXEC}"
directory="${SUB_DIR}"
command_background=true
pidfile="/run/sb-sub.pid"
depend() { need net; }
EOF
            chmod +x /etc/init.d/sb-sub
        fi
    fi
    # INIT=nohup 时无需服务文件, 由 svc() 直接 setsid 启动
}

svc() {
    local n=$1 a=$2
    if [ "${INIT:-nohup}" = systemd ]; then
        case $a in
            status) systemctl is-active "$n" >/dev/null 2>&1 && printf 'running' || printf 'stopped' ;;
            enable) systemctl enable --now "$n" >/dev/null 2>&1 ;;
            disable) systemctl disable --now "$n" >/dev/null 2>&1 ;;
            *) systemctl "$a" "$n" >/dev/null 2>&1 ;;
        esac
    elif [ "${INIT:-nohup}" = openrc ]; then
        case $a in
            status) rc-service "$n" status 2>/dev/null | grep -q started && printf 'running' || printf 'stopped' ;;
            enable) rc-update add "$n" default >/dev/null 2>&1; rc-service "$n" start >/dev/null 2>&1 ;;
            disable) rc-update del "$n" default >/dev/null 2>&1; rc-service "$n" stop >/dev/null 2>&1 ;;
            restart) rc-service "$n" restart >/dev/null 2>&1 ;;
            *) rc-service "$n" "$a" >/dev/null 2>&1 ;;
        esac
    else
        # nohup 模式 (容器 / 无 init 系统)
        case $n in
            sing-box) local c="exec ${BIN} run -c ${CONF}" ;;
            sb-sub)   local c="exec /usr/bin/env $(sub_exec)" ;;
            sb-argo)  local c="exec /bin/sh -c '$(argo_exec)'" ;;
            *) return 0 ;;
        esac
        case $a in
            status) svc_state "$n" ;;
            enable|start) svc_cmd_nohup "$n" start "$c" ;;
            disable|stop) svc_cmd_nohup "$n" stop ;;
            restart) svc_cmd_nohup "$n" restart "$c" ;;
        esac
    fi
}

reload_service() {
    if ! "$BIN" check -c "$CONF" >/tmp/sb_check.log 2>&1; then
        err "配置校验失败, 未重启:"; sed 's/^/    /' /tmp/sb_check.log | tail -10; return 1
    fi
    case "$INIT" in
        systemd) systemctl restart sing-box >/dev/null 2>&1 ;;
        openrc)  rc-service sing-box restart >/dev/null 2>&1 ;;
        *)       svc sing-box restart ;;
    esac
    local i
    for i in 1 2 3 4 5; do
        sleep 1
        [ "$(svc sing-box status)" = running ] && { ok "sing-box 已重启"; return 0; }
    done
    err "sing-box 启动失败, 最近日志:"
    tail -15 "${LOG_DIR}/sing-box.log" 2>/dev/null | sed 's/^/    /'
    journalctl -u sing-box -n 10 --no-pager 2>/dev/null | sed 's/^/    /'
    return 1
}

# ------------------------------ 客户端订阅 ------------------------------
argo_domain() {
    local d; d=$(meta_get .argo.domain)
    if [ -n "$d" ]; then printf '%s' "$d"; return 0; fi
    [ -f "${LOG_DIR}/argo.log" ] && \
        sed -n 's|.*https://\([a-z0-9][a-z0-9-]*\.trycloudflare\.com\).*|\1|p' "${LOG_DIR}/argo.log" | tail -1
}

sub_dir_of() { printf '%s/%s' "$SUB_DIR" "$(meta_get .sub.token)"; }

sub_exec() { printf 'python3 %s/subsrv.py %s %s :: %s' "$WORK_DIR" "$(meta_get .sub.token)" "$(meta_get .sub.port)" "$SUB_DIR"; }

meta_ips() { # 读取并规范化 meta 里的 ipv4 / ipv6 / ip_mode, 兼容旧版 meta.json
    META_V4=$(ip_raw "$(meta_get .ipv4)")
    META_V6=$(ip_raw "$(meta_get .ipv6)")
    META_IP_MODE=$(meta_get .ip_mode)
    [ -n "$META_IP_MODE" ] || META_IP_MODE="auto"
    local legacy; legacy=$(ip_raw "$(meta_get .ip)")
    if [ -z "$META_V4" ] && [ -z "$META_V6" ] && [ -n "$legacy" ]; then
        if is_ipv6 "$legacy"; then META_V6=$legacy
        else META_V4=$legacy; fi
    fi
}

sub_urls() {
    local p t h
    p=$(meta_get .sub.port); t=$(meta_get .sub.token)
    [ -n "$p" ] && [ "$p" != "0" ] || return 0
    meta_ips
    if [ "$META_IP_MODE" = "v6" ] && [ -n "$META_V6" ]; then h=$META_V6
    elif [ -n "$META_V4" ]; then h=$META_V4
    elif [ -n "$META_V6" ]; then h=$META_V6
    else h=$(ip_raw "$(meta_get .ip)"); fi
    [ -n "$h" ] || h="127.0.0.1"
    printf 'http://%s:%s/%s/' "$(ip_url "$h")" "$p" "$t"
}

sub_urls_v6() {
    local p t
    p=$(meta_get .sub.port); t=$(meta_get .sub.token)
    [ -n "$p" ] && [ "$p" != "0" ] || return 0
    meta_ips
    [ -n "$META_V6" ] || return 0
    # 仅在主地址不是 IPv6 时单独输出第二条 IPv6 订阅地址
    if [ "$META_IP_MODE" = "v6" ] || [ -z "$META_V4" ]; then return 0; fi
    printf 'http://%s:%s/%s/' "$(ip_url "$META_V6")" "$p" "$t"
}

uri_encode() { jq -rn --arg v "$1" '$v|@uri'; }

qr_compact_uri() { # 生成更紧凑的节点 URI 供二维码使用, 降低 QR 版本与密度以便手机直接扫码
    local uri=$1 base tag short_tag cc suf
    if [[ "$uri" == *"#"* ]]; then
        base=${uri%%#*}
        tag=${uri#*#}
    else
        base=$uri; tag=""
    fi
    # 精简过长的节点备注 (保留国家代码、-v6 标记与协议后缀)
    if [ "${#tag}" -gt 16 ]; then
        cc=${tag%%-*}
        suf=$(printf '%s' "$tag" | sed -n 's/.*\(-v6-[a-z0-9]*\)$/\1/p')
        [ -n "$suf" ] || suf=$(printf '%s' "$tag" | sed -n 's/.*\(-[a-z0-9]*\)$/\1/p')
        short_tag="${cc:0:4}${suf}"
        [ "${#short_tag}" -lt "${#tag}" ] && tag="$short_tag"
    fi
    case "$base" in
        hysteria2://*)
            base="hy2://${base#hysteria2://}"
            base=$(printf '%s' "$base" | sed -E 's/[?&]pinSHA256=[^&]*//g; s/[?&]alpn=h3(&|$)/\1/g; s/\?&/?/; s/&&/\&/g; s/[?&]$//')
            ;;
        vless://*)
            base=$(printf '%s' "$base" | sed -E 's/[?&]headerType=none(&|$)/\1/g; s/\?&/?/; s/&&/\&/g; s/[?&]$//')
            ;;
        tuic://*)
            base=$(printf '%s' "$base" | sed -E 's/[?&]udp_relay_mode=native(&|$)/\1/g; s/\?&/?/; s/&&/\&/g; s/[?&]$//')
            ;;
    esac
    if [ -n "$tag" ]; then printf '%s#%s' "$base" "$tag"
    else printf '%s' "$base"; fi
}

build_client_configs() {
    [ -f "$META" ] || return 0
    local isp uuid sni rp hp tp ap sp trp vp rsid rpub csha d
    local hy_pw hy_obfs hy_obfs_pw hy_hs hy_he hy_hi hy_qs
    local tuic_pw anytls_pw ss_pw ss_b64 trojan_pw
    isp=$(meta_get .isp); uuid=$(meta_get .uuid)
    sni=$(meta_get .reality.sni); rp=$(meta_get .reality.port); rsid=$(meta_get .reality.short_id)
    rpub=$(meta_get .reality.public_key); csha=$(meta_get .cert_sha256)
    hp=$(meta_get .hy2.port); tp=$(meta_get .tuic.port); ap=$(meta_get .anytls.port)
    sp=$(meta_get .ss2022.port); trp=$(meta_get .trojan.port); vp=$(meta_get .vmess.port)
    hy_pw=$(meta_get .hy2.password)
    hy_obfs=$(meta_get .hy2.obfs); hy_obfs_pw=$(meta_get .hy2.obfs_password)
    hy_hs=$(meta_get .hy2.hop_start); hy_he=$(meta_get .hy2.hop_end); hy_hi=$(meta_get .hy2.hop_interval)
    tuic_pw=$(meta_get .tuic.password); anytls_pw=$(meta_get .anytls.password)
    ss_pw=$(meta_get .ss2022.password); trojan_pw=$(meta_get .trojan.password)
    [[ "$hy_hs" =~ ^[0-9]+$ ]] || hy_hs=0
    [[ "$hy_he" =~ ^[0-9]+$ ]] || hy_he=0
    [[ "$hy_hi" =~ ^[0-9]+$ ]] && (( hy_hi >= 5 )) || hy_hi=30
    [ -n "$isp" ] || isp=node
    [ -n "$sni" ] || sni=$DEFAULT_SNI

    # 解析生效的节点入口列表 (raw_ip|name_suffix)
    meta_ips
    local endpoints=()
    case "$META_IP_MODE" in
        v4)
            if [ -n "$META_V4" ]; then endpoints=("${META_V4}|")
            elif [ -n "$META_V6" ]; then endpoints=("${META_V6}|")
            else endpoints=("127.0.0.1|"); fi ;;
        v6)
            if [ -n "$META_V6" ]; then endpoints=("${META_V6}|")
            elif [ -n "$META_V4" ]; then endpoints=("${META_V4}|")
            else endpoints=("127.0.0.1|"); fi ;;
        *)
            if [ -n "$META_V4" ] && [ -n "$META_V6" ]; then
                endpoints=("${META_V4}|" "${META_V6}|-v6")
            elif [ -n "$META_V4" ]; then
                endpoints=("${META_V4}|")
            elif [ -n "$META_V6" ]; then
                endpoints=("${META_V6}|")
            else
                endpoints=("127.0.0.1|")
            fi ;;
    esac

    ss_b64=$(printf '2022-blake3-aes-128-gcm:%s' "$ss_pw" | base64 -w0 2>/dev/null || printf '2022-blake3-aes-128-gcm:%s' "$ss_pw" | base64 | tr -d '\n')

    d=$(sub_dir_of)
    mkdir -p "$d"; chmod 755 "$SUB_DIR" "$d"; : >"${d}/v2ray"
    # 清理遗留的旧订阅目录(重装/重置订阅路径后)
    local oldd
    for oldd in "$SUB_DIR"/*/; do
        [ -d "$oldd" ] || continue
        [ "$(cd "$oldd" && pwd)" = "$(cd "$d" && pwd)" ] || rm -rf "$oldd"
    done

    local ep h_raw h_url sfx
    for ep in "${endpoints[@]}"; do
        h_raw=${ep%%|*}; sfx=${ep#*|}
        h_url=$(ip_url "$h_raw")

        proto_on reality && printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none#%s%s-reality\n' \
            "$uuid" "$h_url" "$rp" "$sni" "$rpub" "$rsid" "$isp" "$sfx" >>"${d}/v2ray"

        if proto_on hy2; then
            hy_qs="sni=www.bing.com&alpn=h3&insecure=1&pinSHA256=${csha}"
            if [ -n "$hy_obfs" ] && [ -n "$hy_obfs_pw" ]; then
                hy_qs="${hy_qs}&obfs=$(uri_encode "$hy_obfs")&obfs-password=$(uri_encode "$hy_obfs_pw")"
            fi
            if (( hy_hs > 0 && hy_he > hy_hs )); then
                hy_qs="${hy_qs}&mport=${hy_hs}-${hy_he}"
            fi
            printf 'hysteria2://%s@%s:%s/?%s#%s%s-hy2\n' \
                "$(uri_encode "$hy_pw")" "$h_url" "$hp" "$hy_qs" "$isp" "$sfx" >>"${d}/v2ray"
        fi

        proto_on tuic && printf 'tuic://%s:%s@%s:%s?congestion_control=bbr&udp_relay_mode=native&alpn=h3&sni=www.bing.com&allow_insecure=1#%s%s-tuic\n' \
            "$uuid" "$tuic_pw" "$h_url" "$tp" "$isp" "$sfx" >>"${d}/v2ray"

        proto_on anytls && printf 'anytls://%s@%s:%s/?sni=www.bing.com&insecure=1&fp=chrome#%s%s-anytls\n' \
            "$anytls_pw" "$h_url" "$ap" "$isp" "$sfx" >>"${d}/v2ray"

        proto_on ss2022 && printf 'ss://%s@%s:%s#%s%s-ss2022\n' \
            "$ss_b64" "$h_url" "$sp" "$isp" "$sfx" >>"${d}/v2ray"

        proto_on trojan && printf 'trojan://%s@%s:%s?security=tls&sni=www.bing.com&allowInsecure=1&type=tcp#%s%s-trojan\n' \
            "$trojan_pw" "$h_url" "$trp" "$isp" "$sfx" >>"${d}/v2ray"
    done

    local ad=""
    if proto_on vmess; then
        ad=$(argo_domain)
        if [ -n "$ad" ]; then
            printf 'vmess://%s\n' "$(jq -cn --arg ps "${isp}-argo" --arg add "$(meta_get .cfip)" \
                --arg port "$(meta_get .cfport)" --arg id "$uuid" --arg host "$ad" \
                '{v:"2",ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",
                  host:$host,path:"/vmess-argo?ed=2048",tls:"tls",sni:$host,alpn:"",fp:"chrome",allowInsecure:"false"}' \
                | base64 -w0)" >>"${d}/v2ray"
        fi
    fi

    base64 -w0 "${d}/v2ray" >"${d}/sub" 2>/dev/null || base64 "${d}/v2ray" | tr -d '\n' >"${d}/sub"
    cp "${d}/v2ray" "${d}/plain.txt"

    # ---------- Clash / Mihomo ----------
    {
        cat <<'EOF'
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
proxies:
EOF
        for ep in "${endpoints[@]}"; do
            h_raw=${ep%%|*}; sfx=${ep#*|}
            proto_on reality && cat <<EOF
  - name: "${isp}${sfx}-reality"
    type: vless
    server: "${h_raw}"
    port: ${rp}
    uuid: ${uuid}
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: ${sni}
    client-fingerprint: chrome
    reality-opts:
      public-key: ${rpub}
      short-id: ${rsid}
EOF
            if proto_on hy2; then
                cat <<EOF
  - name: "${isp}${sfx}-hy2"
    type: hysteria2
    server: "${h_raw}"
    port: ${hp}
EOF
                if (( hy_hs > 0 && hy_he > hy_hs )); then
                    printf '    ports: "%s-%s"\n    hop-interval: %s\n' "$hy_hs" "$hy_he" "$hy_hi"
                fi
                printf '    password: %s\n' "$(printf '%s' "$hy_pw" | jq -Rs .)"
                if [ -n "$hy_obfs" ] && [ -n "$hy_obfs_pw" ]; then
                    printf '    obfs: %s\n    obfs-password: %s\n' "$hy_obfs" "$(printf '%s' "$hy_obfs_pw" | jq -Rs .)"
                fi
                cat <<EOF
    sni: www.bing.com
    skip-cert-verify: true
    alpn:
      - h3
EOF
            fi
            proto_on tuic && cat <<EOF
  - name: "${isp}${sfx}-tuic"
    type: tuic
    server: "${h_raw}"
    port: ${tp}
    uuid: ${uuid}
    password: ${tuic_pw}
    sni: www.bing.com
    alpn:
      - h3
    skip-cert-verify: true
    congestion-controller: bbr
    udp-relay-mode: native
EOF
            proto_on anytls && cat <<EOF
  - name: "${isp}${sfx}-anytls"
    type: anytls
    server: "${h_raw}"
    port: ${ap}
    password: ${anytls_pw}
    sni: www.bing.com
    skip-cert-verify: true
    client-fingerprint: chrome
EOF
            proto_on ss2022 && cat <<EOF
  - name: "${isp}${sfx}-ss2022"
    type: ss
    server: "${h_raw}"
    port: ${sp}
    cipher: 2022-blake3-aes-128-gcm
    password: "${ss_pw}"
    udp: true
EOF
            proto_on trojan && cat <<EOF
  - name: "${isp}${sfx}-trojan"
    type: trojan
    server: "${h_raw}"
    port: ${trp}
    password: ${trojan_pw}
    sni: www.bing.com
    skip-cert-verify: true
    udp: true
EOF
        done
        if proto_on vmess && [ -n "$ad" ]; then
            cat <<EOF
  - name: "${isp}-argo"
    type: vmess
    server: "$(meta_get .cfip)"
    port: $(meta_get .cfport)
    uuid: ${uuid}
    alterId: 0
    cipher: auto
    tls: true
    servername: ${ad}
    network: ws
    udp: true
    ws-opts:
      path: "/vmess-argo?ed=2048"
      headers:
        Host: ${ad}
EOF
        fi
        printf 'proxy-groups:\n  - name: Proxy\n    type: select\n    proxies:\n'
        for ep in "${endpoints[@]}"; do
            sfx=${ep#*|}
            proto_on reality && printf '      - "%s%s-reality"\n' "$isp" "$sfx"
            proto_on hy2     && printf '      - "%s%s-hy2"\n' "$isp" "$sfx"
            proto_on tuic    && printf '      - "%s%s-tuic"\n' "$isp" "$sfx"
            proto_on anytls  && printf '      - "%s%s-anytls"\n' "$isp" "$sfx"
            proto_on ss2022  && printf '      - "%s%s-ss2022"\n' "$isp" "$sfx"
            proto_on trojan  && printf '      - "%s%s-trojan"\n' "$isp" "$sfx"
        done
        [ -n "$ad" ] && proto_on vmess && printf '      - "%s-argo"\n' "$isp"
        printf '      - DIRECT\nrules:\n  - MATCH,Proxy\n'
    } >"${d}/clash.yaml"

    # ---------- sing-box 客户端 ----------
    {
        echo '['
        local first=1 obj
        emit() { [ "$first" -eq 1 ] || printf ',\n'; first=0; printf '%s' "$1"; }
        for ep in "${endpoints[@]}"; do
            h_raw=${ep%%|*}; sfx=${ep#*|}
            if proto_on reality; then
                obj=$(jq -cn --arg tag "proxy${sfx}-reality" --arg s "$h_raw" --argjson p "${rp:-0}" --arg u "$uuid" --arg sni "$sni" --arg pbk "$rpub" --arg sid "$rsid" \
                  '{type:"vless",tag:$tag,server:$s,server_port:$p,uuid:$u,flow:"xtls-rprx-vision",
                    tls:{enabled:true,server_name:$sni,utls:{enabled:true,fingerprint:"chrome"},
                         reality:{enabled:true,public_key:$pbk,short_id:$sid}}}')
                emit "$obj"
            fi
            if proto_on hy2; then
                obj=$(jq -cn --arg tag "proxy${sfx}-hy2" --arg s "$h_raw" --argjson p "${hp:-0}" --arg pw "$hy_pw" \
                  --arg obfs "$hy_obfs" --arg obfspw "$hy_obfs_pw" \
                  --argjson hs "${hy_hs:-0}" --argjson he "${hy_he:-0}" --argjson hi "${hy_hi:-30}" \
                  '({type:"hysteria2",tag:$tag,server:$s,password:$pw,
                     tls:{enabled:true,server_name:"www.bing.com",alpn:["h3"],insecure:true}}
                    + (if $hs > 0 and $he > $hs then {server_ports:["\($hs):\($he)"], hop_interval:"\($hi)s"}
                       else {server_port:$p} end)
                    + (if $obfs != "" and $obfspw != "" then {obfs:{type:$obfs, password:$obfspw}}
                       else {} end))')
                emit "$obj"
            fi
            if proto_on tuic; then
                obj=$(jq -cn --arg tag "proxy${sfx}-tuic" --arg s "$h_raw" --argjson p "${tp:-0}" --arg u "$uuid" --arg pw "$tuic_pw" \
                  '{type:"tuic",tag:$tag,server:$s,server_port:$p,uuid:$u,password:$pw,
                    congestion_control:"bbr",udp_relay_mode:"native",
                    tls:{enabled:true,server_name:"www.bing.com",alpn:["h3"],insecure:true}}')
                emit "$obj"
            fi
            if proto_on anytls; then
                obj=$(jq -cn --arg tag "proxy${sfx}-anytls" --arg s "$h_raw" --argjson p "${ap:-0}" --arg pw "$anytls_pw" \
                  '{type:"anytls",tag:$tag,server:$s,server_port:$p,password:$pw,
                    tls:{enabled:true,server_name:"www.bing.com",utls:{enabled:true,fingerprint:"chrome"},insecure:true}}')
                emit "$obj"
            fi
            if proto_on ss2022; then
                obj=$(jq -cn --arg tag "proxy${sfx}-ss2022" --arg s "$h_raw" --argjson p "${sp:-0}" --arg pw "$ss_pw" \
                  '{type:"shadowsocks",tag:$tag,server:$s,server_port:$p,method:"2022-blake3-aes-128-gcm",password:$pw}')
                emit "$obj"
            fi
            if proto_on trojan; then
                obj=$(jq -cn --arg tag "proxy${sfx}-trojan" --arg s "$h_raw" --argjson p "${trp:-0}" --arg pw "$trojan_pw" \
                  '{type:"trojan",tag:$tag,server:$s,server_port:$p,password:$pw,
                    tls:{enabled:true,server_name:"www.bing.com",insecure:true}}')
                emit "$obj"
            fi
        done
        if proto_on vmess && [ -n "$ad" ]; then
            obj=$(jq -cn --arg s "$(meta_get .cfip)" --argjson p "$(meta_get .cfport)" --arg u "$uuid" --arg ad "$ad" \
              '{type:"vmess",tag:"proxy-argo",server:$s,server_port:$p,uuid:$u,
                tls:{enabled:true,server_name:$ad,utls:{enabled:true,fingerprint:"chrome"}},
                transport:{type:"ws",path:"/vmess-argo?ed=2048",headers:{Host:$ad}}}')
            emit "$obj"
        fi
        printf '\n]\n'
    } >"${d}/proxies.json"

    jq '{ log:{level:"info"},
          experimental:{ clash_api:{ external_controller:"127.0.0.1:9090" } },
          inbounds:[{type:"mixed",tag:"mixed-in",listen:"127.0.0.1",listen_port:2080}],
          outbounds:(. + [{type:"direct",tag:"direct"},{type:"block",tag:"block"}]),
          route:{ final:(.[0].tag) } }' "${d}/proxies.json" >"${d}/singbox.json" 2>/dev/null || {
        warn "sing-box 客户端配置生成失败(可能无节点)"; rm -f "${d}/singbox.json"; }

    local ip_title="${META_V4:-${META_V6:-$(ip_raw "$(meta_get .ip)")}}"
    if [ -n "$META_V4" ] && [ -n "$META_V6" ]; then
        ip_title="${META_V4} / ${META_V6}"
    fi

    # 为聚合网页与本地目录生成紧凑小尺寸二维码 PNG (-s 4 -m 2 -l L)
    local qr_cards="" sub_u
    sub_u=$(sub_urls)
    rm -rf "${d}/qr"
    if need qrencode && [ -s "${d}/v2ray" ]; then
        local qweb="${d}/qr" qdir="${WORK_DIR}/qrcode" qi=1 quri qcomp qname
        mkdir -p "$qweb" "$qdir"; chmod 755 "$qweb" "$qdir"
        rm -f "${qdir}"/node*.png "${qdir}/subscribe.png" 2>/dev/null || true
        if [ -n "$sub_u" ]; then
            qrencode -o "${qweb}/sub.png" -s 4 -m 2 -l L "${sub_u}auto" 2>/dev/null
            cp -f "${qweb}/sub.png" "${qdir}/subscribe.png" 2>/dev/null || true
            qr_cards+="<div class=\"card\"><img src=\"qr/sub.png\" alt=\"聚合订阅\"><div><b>聚合订阅 (全部节点)</b></div></div>"
        fi
        while IFS= read -r quri; do
            [ -n "$quri" ] || continue
            qname=${quri##*#}
            qcomp=$(qr_compact_uri "$quri")
            qrencode -o "${qweb}/node${qi}.png" -s 4 -m 2 -l L "$qcomp" 2>/dev/null
            cp -f "${qweb}/node${qi}.png" "${qdir}/node${qi}.png" 2>/dev/null || true
            qr_cards+="<div class=\"card\"><img src=\"qr/node${qi}.png\" alt=\"${qname}\"><div>${qname}</div></div>"
            qi=$((qi+1))
        done < "${d}/v2ray"
    fi

    cat >"${d}/index.html" <<EOF
<!doctype html><html><head><meta charset="utf-8"><title>$(meta_get .isp) sing-box</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{font:15px/1.7 -apple-system,"Segoe UI",Roboto,sans-serif;max-width:860px;margin:24px auto;padding:0 16px;color:#111}
h2{font-size:18px;margin:22px 0 10px}.row{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 0;border-bottom:1px solid #eee}
.row a{color:#0a58ca;text-decoration:none;word-break:break-all}.btn{padding:4px 10px;border:1px solid #d0d7de;border-radius:6px;background:#f6f8fa;cursor:pointer;font-size:13px;white-space:nowrap}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));gap:14px;margin-top:10px}
.card{border:1px solid #e5e7eb;border-radius:10px;padding:12px;text-align:center;font-size:12px;word-break:break-all}
.card img{width:156px;height:156px;image-rendering:pixelated;display:block;margin:0 auto 8px}
pre{background:#f6f8fa;padding:12px;border-radius:8px;overflow:auto;font-size:12px;line-height:1.6}</style>
</head><body>
<h2>$(meta_get .isp) &middot; ${ip_title}</h2>
<div class="row"><a href="auto">通用聚合订阅 (自动识别客户端)</a><button class="btn" onclick="cp('auto',this)">复制链接</button></div>
<div class="row"><a href="sub">v2rayN / NekoBox / Shadowrocket / Loon (base64)</a><button class="btn" onclick="cp('sub',this)">复制链接</button></div>
<div class="row"><a href="clash.yaml">Clash.Meta / Mihomo / Stash (yaml)</a><button class="btn" onclick="cp('clash.yaml',this)">复制链接</button></div>
<div class="row"><a href="singbox.json">sing-box 客户端 (json)</a><button class="btn" onclick="cp('singbox.json',this)">复制链接</button></div>
<div class="row"><a href="plain.txt">明文节点列表 (plain.txt)</a><button class="btn" onclick="cp('plain.txt',this)">复制链接</button></div>
$([ -n "$qr_cards" ] && printf '<h2>扫码导入</h2><div class="grid">%s</div>' "$qr_cards")
<h2>节点明文 <button class="btn" onclick="cpText(this)">复制全部</button></h2>
<pre id="nodes">$(sed 's/&/\&amp;/g;s/</\&lt;/g' "${d}/v2ray")</pre>
<script>
function cp(rel,btn){var u=new URL(rel,location.href).href;navigator.clipboard.writeText(u).then(function(){var t=btn.textContent;btn.textContent='已复制';setTimeout(function(){btn.textContent=t},1200)})}
function cpText(btn){navigator.clipboard.writeText(document.getElementById('nodes').textContent.trim()).then(function(){var t=btn.textContent;btn.textContent='已复制';setTimeout(function(){btn.textContent=t},1200)})}
</script>
</body></html>
EOF
    chmod -R a+rX "$SUB_DIR" 2>/dev/null
}

# ------------------------------ 信息展示 ------------------------------
show_info() {
    [ -f "$META" ] || { err "尚未安装, 请先安装 (sb -i)"; return 1; }
    local d u u6; d=$(sub_dir_of)
    build_client_configs >/dev/null 2>&1
    meta_ips
    u=$(sub_urls)
    u6=$(sub_urls_v6)
    line
    title "  sing-box  $(meta_get .version)   状态: $(svc sing-box status)"
    line
    if [ -n "$META_V4" ] && [ -n "$META_V6" ]; then
        printf '  IPv4 : %s  (%s)\n' "$META_V4" "$(meta_get .isp)"
        printf '  IPv6 : %s  (模式: %s)\n' "$META_V6" "$META_IP_MODE"
    elif [ -n "$META_V6" ]; then
        printf '  IPv6 : %s  (%s)\n' "$META_V6" "$(meta_get .isp)"
    else
        printf '  IP   : %s  (%s)\n' "${META_V4:-$(meta_get .ip)}" "$(meta_get .isp)"
    fi
    printf '  配置 : %s\n' "$CONF"
    if proto_on hy2; then
        local hy_obfs hy_hs hy_he hy_hi hy_hp hop_desc
        hy_obfs=$(meta_get .hy2.obfs); hy_hp=$(meta_get .hy2.port)
        hy_hs=$(meta_get .hy2.hop_start); hy_he=$(meta_get .hy2.hop_end); hy_hi=$(meta_get .hy2.hop_interval)
        if [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then
            hop_desc="UDP ${hy_hs}-${hy_he} -> ${hy_hp} (间隔 ${hy_hi:-30}s)"
        else
            hop_desc="未开启"
        fi
        printf '  Hy2  : 混淆=%s   端口跳跃=%s\n' "${hy_obfs:-未开启}" "$hop_desc"
    fi
    if [ -n "$u" ]; then
        line
        title "  聚合分享链接 (导入客户端即可同步全部节点)"
        printf '  通用聚合(自动识别) : %sauto\n' "$u"
        printf '  v2ray/小火箭/Neko : %ssub\n' "$u"
        printf '  Clash / Mihomo    : %sclash.yaml\n' "$u"
        printf '  sing-box 客户端   : %ssingbox.json\n' "$u"
        printf '  聚合网页(含二维码) : %s\n' "$u"
        if [ -n "$u6" ]; then
            printf '  IPv6 通用聚合     : %sauto\n' "$u6"
            printf '  IPv6 聚合网页     : %s\n' "$u6"
        fi
    fi
    line
    title "  单节点分享链接"
    sed 's/^/  /' "${d}/v2ray" 2>/dev/null
    line
    # 先输出最紧凑的聚合订阅二维码 (约 31x15, 一次扫码导入全部节点)
    if [ -n "$u" ] && need qrencode; then
        printf '\n  %s[聚合订阅二维码]%s (客户端选"添加订阅", 一次导入全部节点)\n' "$C_Y" "$C_N"
        qrencode -t ANSIUTF8 -l L -m 1 "${u}auto" 2>/dev/null
    fi
    # 逐个节点输出精简紧凑版二维码 (使用 qr_compact_uri 压小 QR 尺寸便于直接扫码)
    if need qrencode && [ -s "${d}/v2ray" ]; then
        local i=1 uri quri name qdir="${WORK_DIR}/qrcode"
        while IFS= read -r uri; do
            [ -n "$uri" ] || continue
            name=${uri##*#}
            quri=$(qr_compact_uri "$uri")
            printf '\n  %s[%d] %s%s\n' "$C_P" "$i" "$name" "$C_N"
            qrencode -t ANSIUTF8 -l L -m 1 "$quri" 2>/dev/null
            i=$((i+1))
        done < "${d}/v2ray"
        printf '\n'
        ok "高清小尺寸二维码 PNG 已保存: ${qdir}/subscribe.png 与 ${qdir}/node*.png"
        [ -n "$u" ] && info "若终端字体导致扫码困难, 推荐直接浏览器打开聚合网页扫码: ${u}"
    fi
    warn "Hy2/TUIC/AnyTLS/Trojan 使用自签证书, 客户端需开启 '跳过证书验证'"
}

# ------------------------------ 端口/凭证 ------------------------------
set_ports() {
    local b hs he nhs nhe fw_ports=()
    b=$(ask "起始端口 (将连续占用 8 个)" "$(meta_get .reality.port)")
    [[ "$b" =~ ^[0-9]+$ ]] || { err "端口必须为数字"; return 1; }
    (( b < 1024 || b + 7 > 65535 )) && { err "端口范围不合法"; return 1; }
    hs=$(meta_get .hy2.hop_start); he=$(meta_get .hy2.hop_end)
    [[ "$hs" =~ ^[0-9]+$ ]] || hs=0
    [[ "$he" =~ ^[0-9]+$ ]] || he=0
    if proto_on hy2 && (( hs > 0 && he > hs && he >= b && hs <= b + 7 )); then
        read -r nhs nhe <<< "$(pick_hop_range "$b")"
        warn "原 Hy2 跳跃段 ${hs}-${he} 与新端口块重叠, 自动调整为 ${nhs}-${nhe}"
        hs=$nhs; he=$nhe
        jq --argjson hs "$hs" --argjson he "$he" '.hy2.hop_start=$hs | .hy2.hop_end=$he' \
            "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    fi
    jq --argjson b "$b" '
      .reality.port=$b | .hy2.port=($b+1) | .tuic.port=($b+2) | .anytls.port=($b+3)
      | .trojan.port=($b+4) | .ss2022.port=($b+5) | .sub.port=($b+6) | .vmess.port=($b+7)' \
      "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    write_config || return 1
    write_services
    reload_service
    if proto_on hy2 && (( hs > 0 && he > hs )); then
        if sync_hy2_hop; then
            ok "Hy2 端口跳跃已更新: UDP ${hs}-${he} -> $((b+1)) (${HOP_BACKEND})"
        else
            warn "Hy2 端口跳跃规则更新失败, 已自动关闭端口跳跃"
            jq '.hy2.hop_start=0 | .hy2.hop_end=0' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
            hs=0; he=0
        fi
    fi
    fw_ports=("$b/tcp" "$((b+1))/udp" "$((b+2))/udp" "$((b+3))/tcp" \
              "$((b+4))/tcp" "$((b+5))/tcp" "$((b+6))/tcp" "$((b+7))/tcp")
    if proto_on hy2 && (( hs > 0 && he > hs )); then
        fw_ports+=("${hs}-${he}/udp")
    fi
    open_firewall "${fw_ports[@]}"
    [ "$(meta_get .sub.port)" != "0" ] && svc sb-sub restart
    build_client_configs
    show_info
}

regen_credentials() {
    info "重新生成 UUID / 各协议密码 / Reality 密钥 / Hy2 混淆密码 ..."
    reality_keypair
    tput civis 2>/dev/null
    jq --arg u "$(new_uuid)" --arg hy "$(gen_secret 24)" --arg hyob "$(gen_secret 24)" \
       --arg tp "$(gen_secret 24)" --arg ap "$(gen_secret 24)" --arg tr "$(gen_secret 24)" \
       --arg rk "$RK_PRIV" --arg rp "$RK_PUB" --arg rs "$RK_SID" \
       '.uuid=$u | .hy2.password=$hy
        | (if (.hy2.obfs//"") != "" then .hy2.obfs_password=$hyob else . end)
        | .tuic.password=$tp | .anytls.password=$ap
        | .trojan.password=$tr | .reality.private_key=$rk | .reality.public_key=$rp | .reality.short_id=$rs' \
       "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    tput cnorm 2>/dev/null
    proto_on ss2022 && ss_key >/dev/null
    write_config && reload_service && build_client_configs
    warn "旧节点已全部失效, 请在客户端重新导入订阅"
    show_info
}

# ------------------------------ 协议增删 ------------------------------
meta_port() { meta_get ".$1.port"; }

add_proto() {
    local t=$1 b p
    proto_on "$t" && { warn "$t 已启用"; return 0; }
    b=$(meta_get .reality.port); b=${b:-30000}
    case "$t" in
        reality)
            reality_keypair; p=$(pick_one "$b" tcp)
            jq --argjson p "$p" --arg pk "$RK_PRIV" --arg pub "$RK_PUB" --arg sid "$RK_SID" --arg sni "${SNI:-$DEFAULT_SNI}" \
               '.reality={port:$p,sni:$sni,private_key:$pk,public_key:$pub,short_id:$sid}' \
               "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        hy2)
            local hs=0 he=0
            p=$(pick_one $((b+1)) udp)
            read -r hs he <<< "$(pick_hop_range "$b")"
            jq --argjson p "$p" --arg pw "$(gen_secret 24)" --arg obpw "$(gen_secret 24)" \
               --argjson hs "$hs" --argjson he "$he" \
               '.hy2={port:$p,password:$pw,obfs:"salamander",obfs_password:$obpw,hop_start:$hs,hop_end:$he,hop_interval:30}' \
               "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        tuic)
            p=$(pick_one $((b+2)) udp)
            jq --argjson p "$p" --arg pw "$(gen_secret 24)" '.tuic={port:$p,password:$pw}' \
               "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        anytls)
            p=$(pick_one $((b+3)) tcp)
            jq --argjson p "$p" --arg pw "$(gen_secret 24)" '.anytls={port:$p,password:$pw}' \
               "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        trojan)
            p=$(pick_one $((b+4)) tcp)
            jq --argjson p "$p" --arg pw "$(gen_secret 24)" '.trojan={port:$p,password:$pw}' \
               "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        ss2022)
            p=$(pick_one $((b+5)) tcp)
            jq --argjson p "$p" '.ss2022={port:$p,password:""}' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
            ss_key >/dev/null ;;
        vmess)
            [ -z "${ARCH:-}" ] && arch_detect
            SB_ALLOW_PORT=$(meta_get .vmess.port)
            p=$(pick_one $((b+7)) tcp)
            SB_ALLOW_PORT="" 
            jq --argjson p "$p" '.vmess={port:$p,path:"/vmess-argo"}' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META" ;;
        *) err "未知协议: $t"; return 1 ;;
    esac
    jq --arg t "$t" '.enabled += [$t]|.enabled|=unique' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"

    if ! write_config; then
        jq --arg t "$t" '.enabled -= [$t]' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
        write_config >/dev/null 2>&1
        err "$t 启用失败, 已回滚"; return 1
    fi
    [ "$t" = vmess ] && enable_argo
    if [ "$t" = hy2 ]; then
        local hs he
        hs=$(meta_get .hy2.hop_start); he=$(meta_get .hy2.hop_end)
        if (( ${hs:-0} > 0 && ${he:-0} > ${hs:-0} )); then
            if apply_hy2_hop "$hs" "$he" "$p"; then
                ok "Hysteria2 端口跳跃已启用: UDP ${hs}-${he} -> ${p} (${HOP_BACKEND})"
                open_firewall "${p}/udp" "${hs}-${he}/udp"
            else
                warn "端口跳跃规则写入失败, 已回退为单端口模式"
                jq '.hy2.hop_start=0 | .hy2.hop_end=0' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                open_firewall "${p}/udp"
            fi
        else
            open_firewall "${p}/udp"
        fi
    fi
    reload_service && build_client_configs && ok "$t 已启用 (端口 $p)"
}

del_proto() {
    local t=$1 n
    proto_on "$t" || { warn "$t 未启用"; return 0; }
    n=$(jq -r '.enabled|length' "$META")
    [ "$n" -le 1 ] && { err "至少需保留一个协议"; return 1; }
    jq --arg t "$t" '.enabled -= [$t]' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    [ "$t" = hy2 ] && clear_hy2_hop
    write_config && reload_service && build_client_configs && ok "$t 已移除"
}

# ------------------------------ Argo ------------------------------
argo_exec() {
    local port domain auth e
    port=$(meta_get .vmess.port); port=${port:-30007}
    domain=$(meta_get .argo.domain); auth=$(meta_get .argo.auth)
    if [ -n "$domain" ] && [ -n "$auth" ]; then
        case "$auth" in
            \{*) e="${WORK_DIR}/cloudflared tunnel --config /dev/null --no-autoupdate run --credentials-file ${WORK_DIR}/argo.json --url http://127.0.0.1:${port}" ;;
            *)   e="${WORK_DIR}/cloudflared tunnel --no-autoupdate run --token ${auth}" ;;
        esac
    else
        e="${WORK_DIR}/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:${port} --edge-ip-version auto --protocol http2"
    fi
    printf '%s' "$e"
}

write_argo_service() {
    local port=$1 domain=$2 auth=$3 exec
    mkdir -p "$LOG_DIR"
    if [ -n "$domain" ] && [ -n "$auth" ]; then
        case "$auth" in
            \{*) printf '%s' "$auth" >"${WORK_DIR}/argo.json"; chmod 600 "${WORK_DIR}/argo.json" ;;
        esac
    fi
    exec=$(argo_exec)
    if [ "$INIT" = systemd ]; then
        cat >/etc/systemd/system/sb-argo.service <<EOF
[Unit]
Description=Cloudflare Tunnel for sing-box
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/bin/sh -c "${exec} >> ${LOG_DIR}/argo.log 2>&1"
Restart=on-failure
RestartSec=8s

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload >/dev/null 2>&1
        systemctl enable sb-argo >/dev/null 2>&1
        systemctl restart sb-argo >/dev/null 2>&1
    elif [ "$INIT" = openrc ]; then
        cat >/etc/init.d/sb-argo <<EOF
#!/sbin/openrc-run
description="Cloudflare Tunnel for sing-box"
command="/bin/sh"
command_args="-c '${exec} >> ${LOG_DIR}/argo.log 2>&1'"
command_background=true
pidfile="/run/sb-argo.pid"
depend() { need net; }
EOF
        chmod +x /etc/init.d/sb-argo
        rc-update add sb-argo default >/dev/null 2>&1
        rc-service sb-argo restart >/dev/null 2>&1
    else
        svc sb-argo restart
    fi
}

enable_argo() {
    install_cloudflared || return 1
    local port domain auth i d
    port=$(meta_get .vmess.port); port=${port:-30007}
    if [ "${ENABLE_ARGO:-0}" = "1" ] || [ -n "${ARGO_DOMAIN:-}" ] || [ -n "${ARGO_AUTH:-}" ]; then
        # 无人值守模式: 完全使用环境变量, 不再询问
        domain=${ARGO_DOMAIN:-}
        auth=${ARGO_AUTH:-}
    else
        domain=$(ask "Argo 固定隧道域名 (留空 = 临时隧道)" "$(meta_get .argo.domain)")
        auth=""
    fi
    if [ -n "$domain" ] && [ -z "$auth" ]; then
        auth=$(ask "Argo Tunnel Token 或 credentials JSON" "")
        [ -n "$auth" ] || { err "固定隧道必须提供 Token"; return 1; }
    fi
    jq --arg d "$domain" --arg a "$auth" '.argo={domain:$d,auth:$a}' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    write_argo_service "$port" "$domain" "$auth"
    if [ -z "$domain" ]; then
        for i in $(seq 1 10); do
            sleep 3
            d=$(argo_domain)
            [ -n "$d" ] && { jq --arg d "$d" '.argo.domain=$d' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                             ok "临时隧道域名: $d"; return 0; }
        done
        warn "未取得临时隧道域名(网络受限?), 稍后在 sb -> Argo 隧道 -> 重启隧道 重试"
    else
        ok "Argo 固定隧道已配置: $domain"
    fi
}

# ------------------------------ 安装/卸载 ------------------------------
install_shortcut() {
    local self="${BASH_SOURCE[0]}" shim basedir
    mkdir -p "$WORK_DIR"
    if [ -f "$self" ] && [ "$(stat -c%s "$self" 2>/dev/null || echo 0)" -gt 2000 ]; then
        cp -f "$self" "${WORK_DIR}/sb.sh" 2>/dev/null
        basedir=$(cd "$(dirname "$self")" && pwd)
        # 同目录下的订阅服务脚本一并安装
        if [ -f "${basedir}/subsrv.py" ]; then
            cp -f "${basedir}/subsrv.py" "${WORK_DIR}/subsrv.py" 2>/dev/null
        fi
    fi
    # 内嵌回退: 脚本本体未带 subsrv.py 时从仓库下载
    if [ ! -s "${WORK_DIR}/subsrv.py" ]; then
        dl "$(printf '%s' "$SB_RAW_URL" | sed 's#/sb\.sh$#/subsrv.py#')" "${WORK_DIR}/subsrv.py" 2>/dev/null || true
    fi
    if [ ! -s "${WORK_DIR}/subsrv.py" ]; then
        warn "订阅服务脚本缺失, 订阅功能不可用"
    fi
    if [ ! -s "${WORK_DIR}/sb.sh" ]; then
        dl "$SB_RAW_URL" "${WORK_DIR}/sb.sh" || true
    fi
    if [ -s "${WORK_DIR}/sb.sh" ]; then
        chmod +x "${WORK_DIR}/sb.sh"
        shim=/usr/local/bin/sb
        ln -sf "${WORK_DIR}/sb.sh" "$shim" 2>/dev/null || { shim=/usr/bin/sb; ln -sf "${WORK_DIR}/sb.sh" "$shim" 2>/dev/null; }
        ok "管理命令: sb"
    else
        cat >/usr/local/bin/sb <<EOF
#!/bin/sh
tmp=\$(mktemp)
curl -fsSL -o "\$tmp" "${SB_RAW_URL}" || { echo "下载脚本失败"; exit 1; }
bash "\$tmp" "\$@"; rm -f "\$tmp"
EOF
        chmod +x /usr/local/bin/sb
        warn "脚本未缓存到本地, sb 命令每次会重新下载"
    fi
}

do_install() {
    clear
    title "========== sing-box 一键安装 =========="
    mkdir -p "$WORK_DIR" "$SUB_DIR" "$LOG_DIR"; chmod 700 "$WORK_DIR"
    detect_os; arch_detect
    info "系统: ${OS_ID}  初始化: ${INIT}  架构: ${ARCH}${LIBC}"

    # 重装前先停掉旧实例, 否则旧进程继续占端口导致端口探测误判
    local KEEP_ENABLED="" OLD_BASE="" OLD_SUB="" KEEP_TOKEN="" OLD_IP_MODE=""
    local OLD_HY2_HAS_OBFS="false" OLD_HY2_OBFS="" OLD_HY2_OBFS_PW=""
    local OLD_HY2_HAS_HOP="false" OLD_HY2_HOP_START="0" OLD_HY2_HOP_END="0" OLD_HY2_HOP_INT="30"
    if [ -f "$META" ]; then
        warn "检测到已安装, 将覆盖配置(原有节点信息会更新)"
        KEEP_ENABLED=$(jq -r '(.enabled // []) | join(",")' "$META" 2>/dev/null)
        OLD_BASE=$(jq -r '.reality.port // empty' "$META" 2>/dev/null)
        OLD_SUB=$(jq -r '.sub.port // empty' "$META" 2>/dev/null)
        KEEP_TOKEN=$(jq -r '.sub.token // empty' "$META" 2>/dev/null)
        OLD_IP_MODE=$(jq -r '.ip_mode // empty' "$META" 2>/dev/null)
        OLD_HY2_HAS_OBFS=$(jq -r '(.hy2 // {} | has("obfs"))' "$META" 2>/dev/null)
        OLD_HY2_OBFS=$(jq -r '.hy2.obfs // empty' "$META" 2>/dev/null)
        OLD_HY2_OBFS_PW=$(jq -r '.hy2.obfs_password // empty' "$META" 2>/dev/null)
        OLD_HY2_HAS_HOP=$(jq -r '(.hy2 // {} | has("hop_start"))' "$META" 2>/dev/null)
        OLD_HY2_HOP_START=$(jq -r '.hy2.hop_start // 0' "$META" 2>/dev/null)
        OLD_HY2_HOP_END=$(jq -r '.hy2.hop_end // 0' "$META" 2>/dev/null)
        OLD_HY2_HOP_INT=$(jq -r '.hy2.hop_interval // 30' "$META" 2>/dev/null)
        SB_RESERVING=0
        svc sing-box stop >/dev/null 2>&1
        svc sb-sub stop >/dev/null 2>&1
        sleep 1
    fi

    pkg_install curl jq openssl tar gzip
    need ss || pkg_install iproute2
    need sha256sum || pkg_install coreutils
    need python3 || pkg_install python3
    need qrencode || pkg_install qrencode
    if [ "${HY2_HOP:-auto}" != "0" ] && ! need nft && ! need iptables; then
        pkg_install nftables >/dev/null 2>&1 || true
    fi
    for c in curl jq openssl tar; do need "$c" || die "依赖缺失: $c"; done

    resolve_version
    install_binary
    make_cert www.bing.com
    reality_keypair

    local base
    if [[ "${PORT:-}" =~ ^[0-9]+$ ]]; then
        base=$PORT                                   # 显式指定, 优先
    elif [[ "$OLD_BASE" =~ ^[0-9]+$ ]]; then
        base=$OLD_BASE                               # 重装: 沿用原端口, 客户端订阅不失效
        info "沿用原端口块: ${base}-$((base+7))"
    else
        base=$((RANDOM + 10000))
    fi
    base=$(pick_block "$base")
    local subp=0
    if [ "${DISABLE_SUB:-0}" != "1" ] && need python3; then
        if [[ "${SUB_PORT:-}" =~ ^[0-9]+$ ]]; then subp=$SUB_PORT
        elif [[ "$OLD_SUB" =~ ^[0-9]+$ ]] && [ "$OLD_SUB" != "0" ] && [[ "$base" = "$OLD_BASE" ]]; then subp=$OLD_SUB
        else subp=$((base+6)); fi
    fi

    # Hysteria2 混淆 (默认开启 salamander, 可用 HY2_OBFS=0 关闭)
    local hy_obfs="" hy_obfs_pw=""
    if [ -n "${HY2_OBFS+x}" ]; then
        case "${HY2_OBFS}" in
            0|off|false|no|none) hy_obfs=""; hy_obfs_pw="" ;;
            *) hy_obfs="salamander"; hy_obfs_pw="${HY2_OBFS_PASSWORD:-${OLD_HY2_OBFS_PW:-$(gen_secret 24)}}" ;;
        esac
    elif [ "$OLD_HY2_HAS_OBFS" = "true" ]; then
        hy_obfs="$OLD_HY2_OBFS"
        [ -n "$hy_obfs" ] && hy_obfs_pw="${HY2_OBFS_PASSWORD:-${OLD_HY2_OBFS_PW:-$(gen_secret 24)}}"
    else
        hy_obfs="salamander"
        hy_obfs_pw="${HY2_OBFS_PASSWORD:-$(gen_secret 24)}"
    fi

    # Hysteria2 端口跳跃 (默认 auto 自动避开协议端口, 可用 HY2_HOP=0 关闭或 HY2_HOP=20000-25000 指定)
    local hy_hs=0 hy_he=0 hy_hi="${HY2_HOP_INTERVAL:-${OLD_HY2_HOP_INT:-30}}" parsed_hop=""
    [[ "$hy_hi" =~ ^[0-9]+$ ]] && (( hy_hi >= 5 )) || hy_hi=30
    if [ -n "${HY2_HOP+x}" ]; then
        case "${HY2_HOP}" in
            0|off|false|no|none|"") hy_hs=0; hy_he=0 ;;
            1|auto|on|true) read -r hy_hs hy_he <<< "$(pick_hop_range "$base")" ;;
            *)
                if parsed_hop=$(parse_hop_range "$HY2_HOP"); then
                    read -r hy_hs hy_he <<< "$parsed_hop"
                    if ! validate_hop_range "$hy_hs" "$hy_he" "$((base+2))" "$((base+1))"; then
                        warn "HY2_HOP=${HY2_HOP} 冲突, 自动改选不重叠的跳跃端口段"
                        read -r hy_hs hy_he <<< "$(pick_hop_range "$base")"
                    fi
                else
                    warn "HY2_HOP=${HY2_HOP} 格式无效 (示例: 20000-25000), 自动选择跳跃端口段"
                    read -r hy_hs hy_he <<< "$(pick_hop_range "$base")"
                fi ;;
        esac
    elif [ "$OLD_HY2_HAS_HOP" = "true" ]; then
        hy_hs=${OLD_HY2_HOP_START:-0}; hy_he=${OLD_HY2_HOP_END:-0}
        if [[ "$hy_hs" =~ ^[0-9]+$ ]] && [[ "$hy_he" =~ ^[0-9]+$ ]] && (( hy_hs > 0 && hy_he > hy_hs )); then
            if (( hy_he >= base && hy_hs <= base + 7 )); then
                read -r hy_hs hy_he <<< "$(pick_hop_range "$base")"
            fi
        else
            hy_hs=0; hy_he=0
        fi
    else
        read -r hy_hs hy_he <<< "$(pick_hop_range "$base")"
    fi

    local ipv4 ipv6 ip ip_mode isp uuid
    ipv4=$(ip_raw "${IPV4:-$(get_public_ipv4 2>/dev/null || true)}")
    ipv6=$(ip_raw "${IPV6:-$(get_public_ipv6 2>/dev/null || true)}")
    ip_mode="${IP_MODE:-${OLD_IP_MODE:-auto}}"
    case "$ip_mode" in auto|dual|v4|v6) ;; *) ip_mode="auto" ;; esac
    if [ "$ip_mode" = "v6" ] && [ -n "$ipv6" ]; then ip=$ipv6
    elif [ -n "$ipv4" ]; then ip=$ipv4
    elif [ -n "$ipv6" ]; then ip=$ipv6
    else ip="127.0.0.1"; fi
    isp=$(get_isp); uuid=${UUID:-$(new_uuid)}
    if [ -n "$ipv4" ] && [ -n "$ipv6" ]; then
        ok "公网 IPv4: $ipv4   IPv6: $ipv6  ($isp, 模式: $ip_mode)"
    elif [ -n "$ipv6" ]; then
        ok "公网 IPv6: $ipv6  ($isp, 纯 IPv6)"
    else
        ok "公网 IP: $ip  ($isp)"
    fi

    jq -n \
      --arg ver "$VER" --arg ip "$ip" --arg ipv4 "$ipv4" --arg ipv6 "$ipv6" --arg ip_mode "$ip_mode" \
      --arg isp "$isp" --arg uuid "$uuid" \
      --argjson b "$base" --argjson subp "$subp" \
      --arg rk "$RK_PRIV" --arg rpub "$RK_PUB" --arg rsid "$RK_SID" \
      --arg hy "$(gen_secret 24)" --arg hyobfs "$hy_obfs" --arg hyobfspw "$hy_obfs_pw" \
      --argjson hyhs "$hy_hs" --argjson hyhe "$hy_he" --argjson hyhi "$hy_hi" \
      --arg tp "$(gen_secret 24)" \
      --arg ap "$(gen_secret 24)" --arg tr "$(gen_secret 24)" \
      --arg sni "${SNI:-$DEFAULT_SNI}" --arg csha "$CERT_SHA" \
      --arg cfip "${CFIP:-cdns.doon.eu.org}" --arg cfport "${CFPORT:-443}" \
      --arg tok "${KEEP_TOKEN:-$(gen_secret 20)}" --arg ts "$(date '+%F %T')" \
      --arg keep "${KEEP_ENABLED:-reality,hy2,tuic,anytls}" \
      '{version:$ver, installed_at:$ts, ip:$ip, ipv4:$ipv4, ipv6:$ipv6, ip_mode:$ip_mode,
        isp:$isp, uuid:$uuid, cert_sha256:$csha,
        cfip:$cfip, cfport:$cfport,
        reality:{port:$b, sni:$sni, private_key:$rk, public_key:$rpub, short_id:$rsid},
        hy2:{port:($b+1), password:$hy, obfs:$hyobfs, obfs_password:$hyobfspw,
             hop_start:$hyhs, hop_end:$hyhe, hop_interval:$hyhi},
        tuic:{port:($b+2), password:$tp},
        anytls:{port:($b+3), password:$ap},
        trojan:{port:($b+4), password:$tr},
        ss2022:{port:($b+5), password:""},
        sub:{port:$subp, token:$tok},
        vmess:{port:($b+7), path:"/vmess-argo"},
        argo:{domain:"", auth:""},
        enabled:($keep|split(",")|map(select(.!="")))}' >"$META"
    chmod 600 "$META"

    write_config || die "服务端配置生成失败"
    [ "$INIT" = nohup ] && warn "无 systemd/openrc, 使用 nohup 方式托管进程(重启服务器后需 sb -r 手动拉起)"
    write_services
    svc sing-box enable
    sleep 1
    if [ "$(svc sing-box status)" != running ]; then
        err "sing-box 启动失败:"; tail -20 "${LOG_DIR}/sing-box.log" 2>/dev/null | sed 's/^/    /'
        journalctl -u sing-box -n 15 --no-pager 2>/dev/null | sed 's/^/    /'
        die "请根据日志排查"
    fi
    ok "sing-box 已启动"

    if proto_on hy2 && (( hy_hs > 0 && hy_he > hy_hs )); then
        if apply_hy2_hop "$hy_hs" "$hy_he" "$((base+1))"; then
            ok "Hysteria2 端口跳跃已启用: UDP ${hy_hs}-${hy_he} -> $((base+1)) (${HOP_BACKEND})"
        else
            warn "端口跳跃规则写入失败(可能缺少 CAP_NET_ADMIN 或内核不支持 NAT), 已自动回退为单端口模式"
            jq '.hy2.hop_start=0 | .hy2.hop_end=0' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
            hy_hs=0; hy_he=0
        fi
    else
        clear_hy2_hop
    fi

    local fw_ports=("$base/tcp" "$((base+1))/udp" "$((base+2))/udp" "$((base+3))/tcp" \
                    "$((base+4))/tcp" "$((base+5))/tcp" "$((base+6))/tcp" "$((base+7))/tcp")
    if proto_on hy2 && (( hy_hs > 0 && hy_he > hy_hs )); then
        fw_ports+=("${hy_hs}-${hy_he}/udp")
    fi
    open_firewall "${fw_ports[@]}"

    # 必须先落地 sb.sh / subsrv.py, 否则订阅服务(依赖 subsrv.py)起不来
    install_shortcut

    if [ "$subp" != "0" ]; then
        svc sb-sub enable
        sleep 1
        if [ "$(svc sb-sub status)" = running ]; then
            ok "订阅服务: $(sub_urls)"
            local u6; u6=$(sub_urls_v6)
            [ -n "$u6" ] && ok "订阅服务(IPv6): $u6"
        else
            warn "订阅服务未启动, 日志:"
            tail -5 "${LOG_DIR}/sb-sub.log" 2>/dev/null | sed 's/^/    /'
        fi
    fi

    if [ "${ENABLE_ARGO:-0}" = "1" ]; then
        add_proto vmess || warn "VMess-Argo 安装失败, 可稍后在菜单中重试"
    fi

    build_client_configs
    echo
    show_info
    echo
    check_ports_report "$base" "$subp"
    echo
    ok "安装完成, 输入 sb 管理"
}

do_uninstall() {
    local c s
    c=$(ask "确认卸载 sing-box? (y/N)" "N")
    [[ "$c" =~ ^[Yy]$ ]] || { info "已取消"; return 0; }
    clear_hy2_hop
    for s in sing-box sb-sub sb-argo; do svc "$s" disable >/dev/null 2>&1; done
    if [ "$INIT" = systemd ]; then
        rm -f /etc/systemd/system/sing-box.service /etc/systemd/system/sb-sub.service /etc/systemd/system/sb-argo.service
        systemctl daemon-reload >/dev/null 2>&1
    else
        rm -f /etc/init.d/sing-box /etc/init.d/sb-sub /etc/init.d/sb-argo
        for s in sing-box sb-sub sb-argo; do rc-update del "$s" default >/dev/null 2>&1; done
    fi
    rm -f /usr/local/bin/sb /usr/bin/sb
    [ -d "$WORK_DIR" ] && mv "$WORK_DIR" "${WORK_DIR}.bak.$(date +%s)"
    ok "已卸载 (配置备份于 ${WORK_DIR}.bak.*)"
}

update_core() {
    local old; old=$("$BIN" version 2>/dev/null | head -1 | awk '{print $3}')
    SB_VERSION=latest; detect_os; arch_detect; resolve_version
    install_binary || return 1
    jq --arg v "$VER" '.version=$v' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
    reload_service && build_client_configs
    ok "内核更新: ${old:-?} -> ${VER}"
}

show_log() {
    line; title " sing-box 日志 (最近 40 行)"; line
    if [ -s "${LOG_DIR}/sing-box.log" ]; then tail -40 "${LOG_DIR}/sing-box.log"
    else journalctl -u sing-box -n 40 --no-pager 2>/dev/null || tail -40 "${LOG_DIR}/openrc.log" 2>/dev/null; fi
    if [ -s "${LOG_DIR}/argo.log" ]; then line; title " argo 日志"; line; tail -15 "${LOG_DIR}/argo.log"; fi
}

# ------------------------------ 菜单 ------------------------------
menu_protocols() {
    local c t
    while true; do
        clear; title "========== 协议管理 =========="
        for t in reality hy2 tuic anytls trojan ss2022 vmess; do
            printf '  %-8s %s\n' "$t" "$(proto_on "$t" && printf '%s已启用%s' "$C_G" "$C_N" || printf '未启用')"
        done
        line
        cat <<'EOM'
  1) 添加 VLESS-Reality        2) 添加 Hysteria2
  3) 添加 TUIC v5              4) 添加 AnyTLS
  5) 添加 Shadowsocks-2022     6) 添加 Trojan
  7) 添加 VMess-WS-TLS(Argo)   8) 删除协议
  0) 返回
EOM
        line
        c=$(ask "选择" "")
        case "$c" in
            1) add_proto reality ;; 2) add_proto hy2 ;; 3) add_proto tuic ;;
            4) add_proto anytls ;;  5) add_proto ss2022 ;; 6) add_proto trojan ;;
            7) add_proto vmess ;;
            8) t=$(ask "协议名 (reality/hy2/tuic/anytls/trojan/ss2022/vmess)" "")
               [ -n "$t" ] && del_proto "$t" ;;
            0) return ;;
        esac
        ask "回车继续" "" >/dev/null
    done
}

menu_sub() {
    local c p u6
    clear; title "========== 订阅服务 =========="
    printf '  状态: %s\n  地址: %s\n' "$(svc sb-sub status)" "$(sub_urls)"
    u6=$(sub_urls_v6)
    [ -n "$u6" ] && printf '  IPv6: %s\n' "$u6"
    line
    cat <<'EOM'
  1) 重启订阅服务      2) 修改订阅端口
  3) 重置订阅路径      4) 停止/启动订阅服务
  0) 返回
EOM
    c=$(ask "选择" "")
    case "$c" in
        1) svc sb-sub restart; ok "已重启" ;;
        2) p=$(ask "新端口" "$(meta_get .sub.port)")
           if [[ "$p" =~ ^[0-9]+$ ]]; then
               jq --argjson p "$p" '.sub.port=$p' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
               write_services; svc sb-sub restart; ok "订阅端口: $p"
           fi ;;
        3) jq --arg t "$(gen_secret 20)" '.sub.token=$t' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
           find "$SUB_DIR" -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} + 2>/dev/null
           svc sb-sub restart; build_client_configs; ok "新订阅地址: $(sub_urls)" ;;
        4) if [ "$(svc sb-sub status)" = running ]; then svc sb-sub stop; ok "已停止"
           else svc sb-sub enable; ok "已启动"; fi ;;
        0) return ;;
    esac
    build_client_configs >/dev/null 2>&1
    ask "回车继续" "" >/dev/null
}

menu_argo() {
    local c
    clear; title "========== Argo 隧道 =========="
    printf '  状态: %s\n  域名: %s\n' "$(svc sb-argo status)" "$(argo_domain)"
    line
    printf '  1) 配置/更新隧道   2) 重启隧道   3) 移除 Argo 节点   0) 返回\n'
    c=$(ask "选择" "")
    case "$c" in
        1) enable_argo; build_client_configs ;;
        2) if [ "$INIT" = systemd ]; then systemctl restart sb-argo >/dev/null 2>&1; else rc-service sb-argo restart >/dev/null 2>&1; fi
           ok "已重启" ;;
        3) del_proto vmess
           if [ "$INIT" = systemd ]; then systemctl disable --now sb-argo >/dev/null 2>&1; else rc-service sb-argo stop >/dev/null 2>&1; fi ;;
        0) return ;;
    esac
    ask "回车继续" "" >/dev/null
}

menu_hy2() {
    local c obfs obpw hs he hi hp tp spec parsed ns ne be
    while true; do
        clear; title "========== Hysteria2 抗 QoS (端口跳跃 / 混淆) =========="
        hp=$(meta_get .hy2.port); tp=$(meta_get .tuic.port)
        obfs=$(meta_get .hy2.obfs); obpw=$(meta_get .hy2.obfs_password)
        hs=$(meta_get .hy2.hop_start); he=$(meta_get .hy2.hop_end); hi=$(meta_get .hy2.hop_interval)
        [[ "$hs" =~ ^[0-9]+$ ]] || hs=0
        [[ "$he" =~ ^[0-9]+$ ]] || he=0
        [[ "$hi" =~ ^[0-9]+$ ]] && (( hi >= 5 )) || hi=30
        printf '  Hy2 协议 : %s (主端口 %s/udp)\n' "$(proto_on hy2 && printf '%s已启用%s' "$C_G" "$C_N" || printf '未启用')" "${hp:-?}"
        if [ -n "$obfs" ] && [ -n "$obpw" ]; then
            printf '  流量混淆 : %s已开启%s (%s, 密码: %s)\n' "$C_G" "$C_N" "$obfs" "$obpw"
        else
            printf '  流量混淆 : 未开启\n'
        fi
        if (( hs > 0 && he > hs )); then
            if be=$(hy2_hop_active "$hp"); then
                printf '  端口跳跃 : %s已开启%s (UDP %s-%s -> %s, 间隔 %ss, 规则: %s)\n' "$C_G" "$C_N" "$hs" "$he" "$hp" "$hi" "$be"
            else
                printf '  端口跳跃 : %s已配置但内核规则未生效%s (UDP %s-%s -> %s, 间隔 %ss)\n' "$C_Y" "$C_N" "$hs" "$he" "$hp" "$hi"
            fi
        else
            printf '  端口跳跃 : 未开启\n'
        fi
        line
        cat <<'EOM'
  1) 开启 / 关闭 流量混淆 (Salamander)
  2) 修改 / 重置 混淆密码
  3) 开启 / 修改 端口跳跃范围
  4) 修改 跳跃时间间隔 (秒)
  5) 关闭 端口跳跃
  6) 重新应用内核跳跃规则
  0) 返回
EOM
        line
        c=$(ask "选择" "")
        case "$c" in
            1)
                if [ -n "$obfs" ]; then
                    jq '.hy2.obfs=""' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    write_config && reload_service && build_client_configs && ok "已关闭 Salamander 混淆 (请更新客户端订阅)"
                else
                    [ -n "$obpw" ] || obpw=$(gen_secret 24)
                    jq --arg pw "$obpw" '.hy2.obfs="salamander" | .hy2.obfs_password=$pw' \
                        "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    write_config && reload_service && build_client_configs && ok "已开启 Salamander 混淆 (请更新客户端订阅)"
                fi ;;
            2)
                obpw=$(ask "新混淆密码 (回车随机生成)" "")
                [ -n "$obpw" ] || obpw=$(gen_secret 24)
                jq --arg pw "$obpw" '.hy2.obfs="salamander" | .hy2.obfs_password=$pw' \
                    "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                write_config && reload_service && build_client_configs && ok "混淆密码已更新: $obpw (请更新客户端订阅)" ;;
            3)
                local def_range
                if (( hs > 0 && he > hs )); then def_range="${hs}-${he}"
                else read -r ns ne <<< "$(pick_hop_range "$(meta_get .reality.port)")"; def_range="${ns}-${ne}"; fi
                spec=$(ask "UDP 跳跃端口段 (如 20000-25000)" "$def_range")
                if parsed=$(parse_hop_range "$spec"); then
                    read -r ns ne <<< "$parsed"
                    local check_tp=0; proto_on tuic && check_tp=${tp:-0}
                    if validate_hop_range "$ns" "$ne" "$check_tp" "$hp"; then
                        if apply_hy2_hop "$ns" "$ne" "$hp"; then
                            jq --argjson s "$ns" --argjson e "$ne" --argjson i "$hi" \
                                '.hy2.hop_start=$s | .hy2.hop_end=$e | .hy2.hop_interval=$i' \
                                "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                            open_firewall "${ns}-${ne}/udp"
                            build_client_configs
                            ok "端口跳跃已更新: UDP ${ns}-${ne} -> ${hp} (${HOP_BACKEND})"
                            warn "请记得在云厂商安全组放行 UDP ${ns}-${ne}, 并在客户端重新导入订阅"
                        else
                            err "端口跳跃规则写入失败 (需 root / CAP_NET_ADMIN 且内核支持 nftables 或 iptables NAT)"
                        fi
                    fi
                else
                    err "端口段格式无效, 请输入如 20000-25000 (范围 1024-65535)"
                fi ;;
            4)
                local ni; ni=$(ask "跳跃时间间隔 (秒, 最小 5)" "$hi")
                if [[ "$ni" =~ ^[0-9]+$ ]] && (( ni >= 5 )); then
                    jq --argjson i "$ni" '.hy2.hop_interval=$i' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    build_client_configs
                    ok "跳跃间隔已更新为 ${ni}s (请更新客户端订阅)"
                else
                    err "间隔必须为 >= 5 的整数"
                fi ;;
            5)
                clear_hy2_hop
                jq '.hy2.hop_start=0 | .hy2.hop_end=0' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                build_client_configs
                ok "已关闭端口跳跃并清理 NAT 规则 (请更新客户端订阅)" ;;
            6)
                if (( hs > 0 && he > hs )); then
                    if sync_hy2_hop; then ok "跳跃规则已生效: UDP ${hs}-${he} -> ${hp} (${HOP_BACKEND})"
                    else err "规则应用失败"; fi
                else
                    warn "当前未开启端口跳跃"
                fi ;;
            0) return ;;
        esac
        ask "回车继续" "" >/dev/null
    done
}

menu_ip() {
    local c nv4 nv6 nip mode_desc
    while true; do
        clear; title "========== IPv4 / IPv6 双栈设置 =========="
        meta_ips
        case "$META_IP_MODE" in
            v4) mode_desc="仅 IPv4 (v4)" ;;
            v6) mode_desc="仅 IPv6 (v6)" ;;
            *)  mode_desc="双栈自动 (IPv4 + IPv6)" ;;
        esac
        printf '  IPv4 地址 : %s\n' "${META_V4:-未检测到}"
        printf '  IPv6 地址 : %s\n' "${META_V6:-未检测到}"
        printf '  当前模式  : %s\n' "$mode_desc"
        line
        cat <<'EOM'
  1) 双栈模式 (有双栈则同时生成 IPv4 + IPv6 节点)
  2) 仅 IPv4 节点
  3) 仅 IPv6 节点
  4) 重新自动检测公网 IPv4 / IPv6
  5) 手动设置 IPv4 / IPv6 地址
  0) 返回
EOM
        line
        c=$(ask "选择" "")
        case "$c" in
            1)
                nip=${META_V4:-${META_V6:-127.0.0.1}}
                jq --arg ip "$nip" '.ip_mode="dual" | .ip=$ip' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                build_client_configs && ok "已切换为双栈模式 (请更新客户端订阅)" ;;
            2)
                if [ -z "$META_V4" ]; then
                    err "当前未检测到 IPv4 地址, 可先选 4 重新检测或选 5 手动填写"
                else
                    jq --arg ip "$META_V4" '.ip_mode="v4" | .ip=$ip' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    build_client_configs && ok "已切换为仅 IPv4 模式 (请更新客户端订阅)"
                fi ;;
            3)
                if [ -z "$META_V6" ]; then
                    err "当前未检测到 IPv6 地址, 可先选 4 重新检测或选 5 手动填写"
                else
                    jq --arg ip "$META_V6" '.ip_mode="v6" | .ip=$ip' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    build_client_configs && ok "已切换为仅 IPv6 模式 (请更新客户端订阅)"
                fi ;;
            4)
                info "正在检测公网 IPv4 / IPv6 ..."
                nv4=$(get_public_ipv4 2>/dev/null || true)
                nv6=$(get_public_ipv6 2>/dev/null || true)
                if [ -z "$nv4" ] && [ -z "$nv6" ]; then
                    err "未检测到公网 IPv4 或 IPv6"
                else
                    if [ "$META_IP_MODE" = "v6" ] && [ -n "$nv6" ]; then nip=$nv6
                    elif [ -n "$nv4" ]; then nip=$nv4
                    else nip=$nv6; fi
                    jq --arg ip "$nip" --arg v4 "$nv4" --arg v6 "$nv6" \
                        '.ip=$ip | .ipv4=$v4 | .ipv6=$v6' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    build_client_configs
                    ok "检测完成: IPv4=${nv4:-无}  IPv6=${nv6:-无} (订阅已更新)"
                fi ;;
            5)
                nv4=$(ip_raw "$(ask "公网 IPv4 (输入 none 清空)" "${META_V4}")")
                [ "$nv4" = "none" ] && nv4=""
                nv6=$(ip_raw "$(ask "公网 IPv6 (输入 none 清空)" "${META_V6}")")
                [ "$nv6" = "none" ] && nv6=""
                if [ -z "$nv4" ] && [ -z "$nv6" ]; then
                    err "IPv4 和 IPv6 不能同时为空"
                else
                    if [ "$META_IP_MODE" = "v6" ] && [ -n "$nv6" ]; then nip=$nv6
                    elif [ -n "$nv4" ]; then nip=$nv4
                    else nip=$nv6; fi
                    jq --arg ip "$nip" --arg v4 "$nv4" --arg v6 "$nv6" \
                        '.ip=$ip | .ipv4=$v4 | .ipv6=$v6' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
                    build_client_configs
                    ok "地址已更新: IPv4=${nv4:-无}  IPv6=${nv6:-无} (请更新客户端订阅)"
                fi ;;
            0) return ;;
        esac
        ask "回车继续" "" >/dev/null
    done
}

menu() {
    local c a
    while true; do
        clear
        title "=============================================="
        title "   sing-box 管理   内核 $(meta_get .version)"
        title "=============================================="
        printf '  服务: %s   Argo: %s   订阅: %s\n' \
            "$(svc sing-box status)" "$(svc sb-argo status)" "$(svc sb-sub status)"
        line
        cat <<'EOM'
   1) 查看节点 / 订阅 / 二维码
   2) 服务管理 (start stop restart)
   3) 修改端口
   4) 重新生成凭证
   5) 协议管理
   6) Argo 隧道管理
   7) 订阅服务管理
   8) 更新 sing-box 内核
   9) 重新生成 TLS 证书
  10) 查看日志
  11) 端口自检 (排查连不上)
  12) Hysteria2 端口跳跃 / 混淆 (抗 UDP QoS)
  13) IPv4 / IPv6 双栈设置
  14) 卸载 sing-box
   0) 退出
EOM
        line
        c=$(ask "请选择" "")
        case "$c" in
            1) show_info ;;
            2) a=$(ask "start/stop/restart/status" "status")
               case "$a" in
                   start|stop|restart) svc sing-box "$a"; [ "$a" != stop ] && sync_hy2_hop >/dev/null 2>&1 || true; ok "已执行 $a" ;;
                   *) ok "状态: $(svc sing-box status)" ;;
               esac ;;
            3) set_ports ;;
            4) regen_credentials ;;
            5) menu_protocols; continue ;;
            6) menu_argo; continue ;;
            7) menu_sub; continue ;;
            8) update_core ;;
            9) make_cert www.bing.com
               jq --arg s "$CERT_SHA" '.cert_sha256=$s' "$META" >"${META}.tmp" && mv "${META}.tmp" "$META"
               reload_service && build_client_configs && ok "证书已更新" ;;
            10) show_log ;;
            11) check_ports_report "$(meta_get .reality.port)" "$(meta_get .sub.port)" ;;
            12) menu_hy2; continue ;;
            13) menu_ip; continue ;;
            14) do_uninstall; return ;;
            0) exit 0 ;;
            *) continue ;;
        esac
        ask "回车继续" "" >/dev/null
    done
}

usage() {
    cat <<EOF
sing-box 一键脚本

  sb                 交互菜单 (未安装则直接安装)
  sb -i              无交互安装
  sb -c              查看节点与订阅
  sb -p              端口自检 (装完连不上时先跑这个)
  sb -r              重启服务
  sb -v              内核版本
  sb -u              卸载
  sb -h              帮助

环境变量:
  PORT=起始端口        SNI=Reality伪装域名      UUID=指定UUID
  IP_MODE=auto|dual|v4|v6  IP模式: auto/dual=双栈同时输出 v4=仅IPv4 v6=仅IPv6
  IPV4=xx  IPV6=xx     手动指定公网 IPv4 / IPv6 地址
  ENABLE_ARGO=1        ARGO_DOMAIN=xx           ARGO_AUTH=token|json
  SUB_PORT=端口        DISABLE_SUB=1
  OPEN_PORTS=auto|1|0 防火墙放行: auto=有ufw/firewalld才动(默认) 1=强制 0=跳过
  HY2_OBFS=1|0         Hy2 Salamander 混淆 (默认 1 开启)
  HY2_OBFS_PASSWORD=xx 自定义 Hy2 混淆密码 (默认随机)
  HY2_HOP=auto|0|A-B   Hy2 UDP 端口跳跃 (默认 auto 自动选段, 0 关闭, 如 20000-25000)
  HY2_HOP_INTERVAL=30  Hy2 端口跳跃间隔秒数 (默认 30, 最小 5)
  CFIP / CFPORT        SB_VERSION=固定内核版本

示例:
  PORT=22000 bash <(curl -Ls ${SB_RAW_URL})
  PORT=22000 IP_MODE=v6 bash <(curl -Ls ${SB_RAW_URL})
  PORT=22000 HY2_HOP=30000-40000 bash <(curl -Ls ${SB_RAW_URL})
  PORT=22000 HY2_HOP=0 HY2_OBFS=0 bash <(curl -Ls ${SB_RAW_URL})
  PORT=22000 OPEN_PORTS=1 bash <(curl -Ls ${SB_RAW_URL})   # 无 ufw/firewalld 时也直插 iptables
  ENABLE_ARGO=1 PORT=22000 bash <(curl -Ls ${SB_RAW_URL})
EOF
}

main() {
    case "${1:-}" in
        -i|--install)   require_root; do_install ;;
        -c|--check)     detect_os; show_info ;;
        -p|--ports)     detect_os; check_ports_report "$(meta_get .reality.port)" "$(meta_get .sub.port)" ;;
        -r|--restart)   require_root; sync_hy2_hop >/dev/null 2>&1 || true; reload_service ;;
        -v|--version)   [ -x "$BIN" ] && "$BIN" version || err "未安装" ;;
        -u|--uninstall) require_root; detect_os; do_uninstall ;;
        --apply-hop)    [ -f "$META" ] && sync_hy2_hop >/dev/null 2>&1 || true ;;
        -h|--help)      usage ;;
        '')
            if [ -f "$META" ]; then require_root; detect_os; arch_detect; menu
            else require_root; do_install; fi ;;
        *) usage ;;
    esac
}

main "$@"
