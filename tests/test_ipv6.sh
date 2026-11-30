#!/usr/bin/env bash
# 单元测试: 验证 IPv6 / 双栈节点生成、格式规范化 (URI方括号 vs YAML/JSON裸IPv6)、旧配置兼容及 subsrv.py 双栈监听
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP_DIR=$(mktemp -d)
SRV_PID=""
cleanup() {
    [ -n "${SRV_PID:-}" ] && kill "$SRV_PID" >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

sed '$s/^main "\$@"$/# main disabled for test/' "${REPO_ROOT}/sb.sh" > "${TMP_DIR}/sb_lib.sh"

export WORK_DIR="${TMP_DIR}/work"
export BIN="${WORK_DIR}/sing-box"
export CONF="${WORK_DIR}/config.json"
export META="${WORK_DIR}/meta.json"
export SUB_DIR="${WORK_DIR}/sub"
export LOG_DIR="${WORK_DIR}/logs"
mkdir -p "$WORK_DIR" "$SUB_DIR" "$LOG_DIR"

# shellcheck disable=SC1090
source "${TMP_DIR}/sb_lib.sh"

pass=0; fail=0
assert_eq() {
    local desc=$1 got=$2 want=$3
    if [ "$got" = "$want" ]; then
        echo "  ok   $desc"
        pass=$((pass+1))
    else
        echo "  FAIL $desc (got='$got', want='$want')"
        fail=$((fail+1))
    fi
}

assert_ok() {
    local desc=$1; shift
    if "$@"; then
        echo "  ok   $desc"
        pass=$((pass+1))
    else
        echo "  FAIL $desc"
        fail=$((fail+1))
    fi
}

assert_fail() {
    local desc=$1; shift
    if "$@" >/dev/null 2>&1; then
        echo "  FAIL $desc (expected failure, got 0)"
        fail=$((fail+1))
    else
        echo "  ok   $desc"
        pass=$((pass+1))
    fi
}

echo "== 1. IP 格式化工具函数 =="
assert_ok   "is_ipv6 bare"      is_ipv6 "2001:db8::1"
assert_ok   "is_ipv6 bracketed" is_ipv6 "[2001:db8::1]"
assert_fail "is_ipv6 ipv4"      is_ipv6 "1.2.3.4"
assert_eq   "ip_raw strips brackets" "$(ip_raw '[2001:db8::1]')" "2001:db8::1"
assert_eq   "ip_raw keeps ipv4"      "$(ip_raw '1.2.3.4')" "1.2.3.4"
assert_eq   "ip_url wraps ipv6"      "$(ip_url '2001:db8::1')" "[2001:db8::1]"
assert_eq   "ip_url idempotent ipv6" "$(ip_url '[2001:db8::1]')" "[2001:db8::1]"
assert_eq   "ip_url keeps ipv4"      "$(ip_url '1.2.3.4')" "1.2.3.4"

write_ip_meta() {
    local ip=$1 v4=$2 v6=$3 mode=$4 legacy=${5:-0}
    if [ "$legacy" = "1" ]; then
        jq -n --arg ip "$ip" '{
          version:"1.14.4", ip:$ip, isp:"US-Test", uuid:"11111111-2222-3333-4444-555555555555",
          cert_sha256:"deadbeef", cfip:"cdns.doon.eu.org", cfport:"443",
          reality:{port:22000, sni:"www.iij.ad.jp", private_key:"priv", public_key:"pub", short_id:"abcd1234"},
          hy2:{port:22001, password:"hypw", obfs:"salamander", obfs_password:"obpw", hop_start:30000, hop_end:35000, hop_interval:30},
          tuic:{port:22002, password:"tupw"},
          anytls:{port:22003, password:"apw"},
          trojan:{port:22004, password:"trpw"},
          ss2022:{port:22005, password:"sspw"},
          sub:{port:22006, token:"tok123456"},
          vmess:{port:22007, path:"/vmess-argo"},
          argo:{domain:"", auth:""},
          enabled:["reality","hy2"]
        }' >"$META"
    else
        jq -n --arg ip "$ip" --arg v4 "$v4" --arg v6 "$v6" --arg mode "$mode" '{
          version:"1.14.4", ip:$ip, ipv4:$v4, ipv6:$v6, ip_mode:$mode,
          isp:"US-Test", uuid:"11111111-2222-3333-4444-555555555555",
          cert_sha256:"deadbeef", cfip:"cdns.doon.eu.org", cfport:"443",
          reality:{port:22000, sni:"www.iij.ad.jp", private_key:"priv", public_key:"pub", short_id:"abcd1234"},
          hy2:{port:22001, password:"hypw", obfs:"salamander", obfs_password:"obpw", hop_start:30000, hop_end:35000, hop_interval:30},
          tuic:{port:22002, password:"tupw"},
          anytls:{port:22003, password:"apw"},
          trojan:{port:22004, password:"trpw"},
          ss2022:{port:22005, password:"sspw"},
          sub:{port:22006, token:"tok123456"},
          vmess:{port:22007, path:"/vmess-argo"},
          argo:{domain:"", auth:""},
          enabled:["reality","hy2"]
        }' >"$META"
    fi
}

D="${SUB_DIR}/tok123456"

echo "== 2. 双栈模式 (auto: IPv4 + IPv6) =="
write_ip_meta "1.2.3.4" "1.2.3.4" "2001:db8::1" "auto"
assert_eq "dual sub_urls"    "$(sub_urls)"    "http://1.2.3.4:22006/tok123456/"
assert_eq "dual sub_urls_v6" "$(sub_urls_v6)" "http://[2001:db8::1]:22006/tok123456/"
build_client_configs
assert_eq "dual v2ray line count (2 protos x 2 stacks)" "$(wc -l < "${D}/v2ray")" "4"
assert_ok "dual v2ray has v4 reality" grep -q '@1\.2\.3\.4:22000.*#US-Test-reality$' "${D}/v2ray"
assert_ok "dual v2ray has v6 reality" grep -q '@\[2001:db8::1\]:22000.*#US-Test-v6-reality$' "${D}/v2ray"
assert_ok "dual v2ray has v6 hy2"     grep -q '@\[2001:db8::1\]:22001/.*mport=30000-35000#US-Test-v6-hy2$' "${D}/v2ray"
assert_eq "dual singbox tags" "$(jq -r '[.outbounds[].tag] | join(",")' "${D}/singbox.json")" "proxy-reality,proxy-hy2,proxy-v6-reality,proxy-v6-hy2,direct,block"
assert_eq "dual singbox v6 server bare" "$(jq -r '.outbounds[]|select(.tag=="proxy-v6-hy2")|.server' "${D}/singbox.json")" "2001:db8::1"
if python3 -c 'import yaml' >/dev/null 2>&1; then
    assert_eq "dual clash.yaml YAML parse & bare IPv6" "$(python3 -c '
import yaml, sys
d = yaml.safe_load(open(sys.argv[1]))
ps = [(p["name"], p["server"]) for p in d["proxies"]]
grp = d["proxy-groups"][0]["proxies"]
assert isinstance(ps[2][1], str), "IPv6 server must be string, not list"
assert "US-Test-v6-hy2" in grp
print(";".join(f"{n}={s}" for n, s in ps))
' "${D}/clash.yaml")" "US-Test-reality=1.2.3.4;US-Test-hy2=1.2.3.4;US-Test-v6-reality=2001:db8::1;US-Test-v6-hy2=2001:db8::1"
fi

echo "== 3. 纯 IPv6 机器 =="
write_ip_meta "2001:db8::2" "" "2001:db8::2" "auto"
assert_eq "v6-only sub_urls"    "$(sub_urls)"    "http://[2001:db8::2]:22006/tok123456/"
assert_eq "v6-only sub_urls_v6" "$(sub_urls_v6)" ""
build_client_configs
assert_eq "v6-only v2ray line count" "$(wc -l < "${D}/v2ray")" "2"
assert_ok "v6-only v2ray bracketed"  grep -q '@\[2001:db8::2\]:22000.*#US-Test-reality$' "${D}/v2ray"
assert_eq "v6-only singbox server bare" "$(jq -r '.outbounds[]|select(.tag=="proxy-reality")|.server' "${D}/singbox.json")" "2001:db8::2"
if python3 -c 'import yaml' >/dev/null 2>&1; then
    assert_eq "v6-only clash.yaml bare IPv6" "$(python3 -c '
import yaml, sys
d = yaml.safe_load(open(sys.argv[1]))
print(d["proxies"][0]["server"])
' "${D}/clash.yaml")" "2001:db8::2"
fi

echo "== 4. 双栈机器切仅 IPv6 / 仅 IPv4 模式 =="
write_ip_meta "2001:db8::1" "1.2.3.4" "2001:db8::1" "v6"
assert_eq "mode=v6 sub_urls" "$(sub_urls)" "http://[2001:db8::1]:22006/tok123456/"
build_client_configs
assert_eq "mode=v6 line count" "$(wc -l < "${D}/v2ray")" "2"
assert_ok "mode=v6 uses ipv6"  grep -q '@\[2001:db8::1\]:22000' "${D}/v2ray"

write_ip_meta "1.2.3.4" "1.2.3.4" "2001:db8::1" "v4"
build_client_configs
assert_eq "mode=v4 line count" "$(wc -l < "${D}/v2ray")" "2"
assert_ok "mode=v4 uses ipv4"  grep -q '@1\.2\.3\.4:22000' "${D}/v2ray"

echo "== 5. 兼容旧版 meta.json (带方括号的 .ip, 无 ipv4/ipv6 字段) =="
write_ip_meta "[2001:db8::99]" "" "" "" 1
assert_eq "legacy v6 sub_urls" "$(sub_urls)" "http://[2001:db8::99]:22006/tok123456/"
build_client_configs
assert_ok "legacy v6 URI" grep -q '@\[2001:db8::99\]:22000' "${D}/v2ray"
assert_eq "legacy v6 singbox server bare" "$(jq -r '.outbounds[]|select(.tag=="proxy-reality")|.server' "${D}/singbox.json")" "2001:db8::99"

echo "== 6. 聚合分享链接与紧凑二维码校验 =="
write_ip_meta "1.2.3.4" "1.2.3.4" "2001:db8::1" "auto"
build_client_configs
hy2_full=$(grep '^hysteria2://' "${D}/v2ray" | head -1)
hy2_compact=$(qr_compact_uri "$hy2_full")
assert_ok "qr_compact_uri shortens hy2 scheme" grep -q '^hy2://' <<<"$hy2_compact"
assert_fail "qr_compact_uri removes pinSHA256" grep -q 'pinSHA256=' <<<"$hy2_compact"
assert_ok "qr_compact_uri keeps obfs & mport" grep -q 'obfs=salamander&obfs-password=obpw&mport=30000-35000' <<<"$hy2_compact"
assert_ok "qr_compact_uri significantly shorter" bash -c "[ ${#hy2_compact} -lt $(( ${#hy2_full} - 10 )) ]"
info_out=$(show_info)
assert_ok "show_info prints aggregated /auto link" grep -q 'http://1\.2\.3\.4:22006/tok123456/auto' <<<"$info_out"
assert_ok "show_info prints aggregated /sub link"  grep -q 'http://1\.2\.3\.4:22006/tok123456/sub' <<<"$info_out"
assert_ok "show_info prints aggregated /clash.yaml" grep -q 'http://1\.2\.3\.4:22006/tok123456/clash\.yaml' <<<"$info_out"
assert_ok "show_info prints aggregated /singbox.json" grep -q 'http://1\.2\.3\.4:22006/tok123456/singbox\.json' <<<"$info_out"
assert_ok "show_info prints IPv6 aggregated /auto" grep -q 'http://\[2001:db8::1\]:22006/tok123456/auto' <<<"$info_out"
assert_ok "show_info preserves full node label"    grep -q '\[1\] US-Test-reality' <<<"$info_out"
assert_ok "index.html has auto link"               grep -q 'href="auto"' "${D}/index.html"

echo "== 7. subsrv.py 双栈监听实测 (IPv4 + IPv6 + QR PNG) =="
PORT_TEST=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
python3 "${REPO_ROOT}/subsrv.py" tok123456 "$PORT_TEST" "::" "$SUB_DIR" >"${TMP_DIR}/subsrv.log" 2>&1 &
SRV_PID=$!
sleep 1
code4=$(curl -4 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT_TEST}/tok123456/sub" || echo 000)
assert_eq "subsrv IPv4 GET /sub -> 200" "$code4" "200"
code_auto=$(curl -4 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT_TEST}/tok123456/auto" || echo 000)
assert_eq "subsrv IPv4 GET /auto -> 200" "$code_auto" "200"
if need qrencode; then
    png_ct=$(curl -4 -s -o /dev/null -w '%{http_code}|%{content_type}' "http://127.0.0.1:${PORT_TEST}/tok123456/qr/sub.png" || echo "000|")
    assert_eq "subsrv serves qr/sub.png as image/png" "$png_ct" "200|image/png"
    assert_ok "index.html embeds qr/sub.png" grep -q 'qr/sub\.png' "${D}/index.html"
fi
if python3 -c 'import socket; s=socket.socket(socket.AF_INET6, socket.SOCK_STREAM); s.close()' 2>/dev/null && \
   ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; then
    code6=$(curl -6 -g -s -o /dev/null -w '%{http_code}' "http://[::1]:${PORT_TEST}/tok123456/sub" || echo 000)
    assert_eq "subsrv IPv6 GET /sub -> 200" "$code6" "200"
    code6_bad=$(curl -6 -g -s -o /dev/null -w '%{http_code}' "http://[::1]:${PORT_TEST}/badtok/sub" || echo 000)
    assert_eq "subsrv IPv6 bad token -> 404" "$code6_bad" "404"
else
    echo "  skip IPv6 loopback not available in test environment"
fi

echo "----"
echo "通过 $pass / 失败 $fail"
[ "$fail" -eq 0 ]
