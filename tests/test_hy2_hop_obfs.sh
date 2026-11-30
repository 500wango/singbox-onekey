#!/usr/bin/env bash
# 单元测试: 验证 Hysteria2 端口跳跃 + Salamander 混淆的解析、冲突检测、服务端配置与三端订阅生成
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# 去掉末尾 main "$@" 后 source sb.sh，仅加载函数
sed '$s/^main "\$@"$/# main disabled for test/' "${REPO_ROOT}/sb.sh" > "${TMP_DIR}/sb_lib.sh"

export WORK_DIR="${TMP_DIR}/work"
export BIN="${WORK_DIR}/sing-box"
export CONF="${WORK_DIR}/config.json"
export META="${WORK_DIR}/meta.json"
export SUB_DIR="${WORK_DIR}/sub"
export LOG_DIR="${WORK_DIR}/logs"
mkdir -p "$WORK_DIR" "$SUB_DIR" "$LOG_DIR"

# 构造一个最小 mock sing-box (仅用于 check)
cat >"$BIN" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "check" ] && [ "${2:-}" = "-c" ] && [ -f "${3:-}" ]; then
    jq -e . "$3" >/dev/null
    exit $?
fi
exit 0
EOF
chmod +x "$BIN"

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

echo "== 1. parse_hop_range =="
assert_eq "hyphen format" "$(parse_hop_range '20000-25000')" "20000 25000"
assert_eq "colon format"  "$(parse_hop_range '30000:40000')" "30000 40000"
assert_fail "reversed range" parse_hop_range "30000-20000"
assert_fail "port < 1024"    parse_hop_range "80-20000"
assert_fail "port > 65535"   parse_hop_range "20000-70000"
assert_fail "invalid text"   parse_hop_range "abc-def"

echo "== 2. pick_hop_range & validate_hop_range =="
read -r hs he <<< "$(pick_hop_range 22000)"
assert_ok "pick_hop_range avoids base=22000 block" bash -c "(( $he < 22000 || $hs > 22007 ))"
read -r hs he <<< "$(pick_hop_range 30000)"
assert_ok "pick_hop_range avoids base=30000 block" bash -c "(( $he < 30000 || $hs > 30007 ))"
assert_fail "validate_hop_range rejects TUIC overlap" validate_hop_range 20000 25000 22002 22001
assert_ok   "validate_hop_range accepts clean range"  validate_hop_range 30000 35000 22002 22001

write_meta_case() {
    local obfs=$1 obpw=$2 hs=$3 he=$4 hi=$5 legacy=${6:-0}
    if [ "$legacy" = "1" ]; then
        cat >"$META" <<'EOF'
{
  "version": "1.14.4", "ip": "1.2.3.4", "isp": "US-Test", "uuid": "11111111-2222-3333-4444-555555555555",
  "cert_sha256": "deadbeef", "cfip": "cdns.doon.eu.org", "cfport": "443",
  "reality": {"port": 22000, "sni": "www.iij.ad.jp", "private_key": "priv", "public_key": "pub", "short_id": "abcd1234"},
  "hy2": {"port": 22001, "password": "hypw"},
  "tuic": {"port": 22002, "password": "tupw"},
  "anytls": {"port": 22003, "password": "apw"},
  "trojan": {"port": 22004, "password": "trpw"},
  "ss2022": {"port": 22005, "password": "sspw"},
  "sub": {"port": 22006, "token": "tok123456"},
  "vmess": {"port": 22007, "path": "/vmess-argo"},
  "argo": {"domain": "", "auth": ""},
  "enabled": ["reality", "hy2", "tuic"]
}
EOF
    else
        jq -n --arg obfs "$obfs" --arg obpw "$obpw" \
           --argjson hs "$hs" --argjson he "$he" --argjson hi "$hi" '{
          version:"1.14.4", ip:"1.2.3.4", isp:"US-Test", uuid:"11111111-2222-3333-4444-555555555555",
          cert_sha256:"deadbeef", cfip:"cdns.doon.eu.org", cfport:"443",
          reality:{port:22000, sni:"www.iij.ad.jp", private_key:"priv", public_key:"pub", short_id:"abcd1234"},
          hy2:{port:22001, password:"hypw", obfs:$obfs, obfs_password:$obpw, hop_start:$hs, hop_end:$he, hop_interval:$hi},
          tuic:{port:22002, password:"tupw"},
          anytls:{port:22003, password:"apw"},
          trojan:{port:22004, password:"trpw"},
          ss2022:{port:22005, password:"sspw"},
          sub:{port:22006, token:"tok123456"},
          vmess:{port:22007, path:"/vmess-argo"},
          argo:{domain:"", auth:""},
          enabled:["reality","hy2","tuic"]
        }' >"$META"
    fi
}

D="${SUB_DIR}/tok123456"

echo "== 3. Case A: obfs ON + hop ON =="
write_meta_case "salamander" "ObfsPass123" 30000 35000 25
assert_ok "port_reserved blocks port inside hop range" port_reserved 32000
assert_fail "port_reserved allows port outside hop range" port_reserved 36000
assert_ok "write_config succeeds" write_config
assert_eq "server hy2 obfs type" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|.obfs.type' "$CONF")" "salamander"
assert_eq "server hy2 obfs password" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|.obfs.password' "$CONF")" "ObfsPass123"
assert_eq "server hy2 listen_port" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|.listen_port' "$CONF")" "22001"
build_client_configs
hy2_uri=$(grep '^hysteria2://' "${D}/v2ray")
assert_ok "v2ray URI has obfs" grep -q 'obfs=salamander&obfs-password=ObfsPass123' <<<"$hy2_uri"
assert_ok "v2ray URI has mport" grep -q 'mport=30000-35000' <<<"$hy2_uri"
assert_ok "clash.yaml has ports" grep -q 'ports: "30000-35000"' "${D}/clash.yaml"
assert_ok "clash.yaml has hop-interval" grep -q 'hop-interval: 25' "${D}/clash.yaml"
assert_ok "clash.yaml has obfs" grep -q 'obfs: salamander' "${D}/clash.yaml"
assert_ok "clash.yaml has obfs-password" grep -q 'obfs-password: "ObfsPass123"' "${D}/clash.yaml"
if python3 -c 'import yaml' >/dev/null 2>&1; then
    assert_eq "clash.yaml YAML parse (Case A)" "$(python3 -c '
import yaml, sys
d = yaml.safe_load(open(sys.argv[1]))
hy = [p for p in d["proxies"] if p["type"]=="hysteria2"][0]
print("|".join(str(hy[k]) for k in ("port", "ports", "hop-interval", "obfs", "obfs-password")))
' "${D}/clash.yaml")" "22001|30000-35000|25|salamander|ObfsPass123"
fi
assert_eq "singbox server_ports" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.server_ports[0]' "${D}/singbox.json")" "30000:35000"
assert_eq "singbox hop_interval" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.hop_interval' "${D}/singbox.json")" "25s"
assert_eq "singbox omits server_port when hopping" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|has("server_port")' "${D}/singbox.json")" "false"
assert_eq "singbox obfs password" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.obfs.password' "${D}/singbox.json")" "ObfsPass123"

echo "== 4. Case B: obfs ON (special chars) + hop OFF =="
write_meta_case "salamander" 'a&b=c#d"e' 0 0 30
assert_ok "write_config succeeds" write_config
assert_eq "server obfs special password" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|.obfs.password' "$CONF")" 'a&b=c#d"e'
build_client_configs
hy2_uri=$(grep '^hysteria2://' "${D}/v2ray")
assert_ok "v2ray URI encodes special chars" grep -q 'obfs-password=a%26b%3Dc%23d%22e' <<<"$hy2_uri"
assert_fail "v2ray URI omits mport" grep -q 'mport=' <<<"$hy2_uri"
assert_fail "clash.yaml omits ports" grep -q 'ports:' "${D}/clash.yaml"
if python3 -c 'import yaml' >/dev/null 2>&1; then
    assert_eq "clash.yaml YAML parse special obfs-password (Case B)" "$(python3 -c '
import yaml, sys
d = yaml.safe_load(open(sys.argv[1]))
hy = [p for p in d["proxies"] if p["type"]=="hysteria2"][0]
print(hy["obfs-password"])
' "${D}/clash.yaml")" 'a&b=c#d"e'
fi
assert_eq "singbox uses server_port" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.server_port' "${D}/singbox.json")" "22001"
assert_eq "singbox omits server_ports" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|has("server_ports")' "${D}/singbox.json")" "false"
assert_eq "singbox obfs special password" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.obfs.password' "${D}/singbox.json")" 'a&b=c#d"e'

echo "== 5. Case C: obfs OFF + hop ON =="
write_meta_case "" "" 40000 45000 30
assert_ok "write_config succeeds" write_config
assert_eq "server omits obfs" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|has("obfs")' "$CONF")" "false"
build_client_configs
hy2_uri=$(grep '^hysteria2://' "${D}/v2ray")
assert_fail "v2ray URI omits obfs" grep -q 'obfs=' <<<"$hy2_uri"
assert_ok "v2ray URI has mport" grep -q 'mport=40000-45000' <<<"$hy2_uri"
assert_fail "clash.yaml omits obfs" grep -q 'obfs:' "${D}/clash.yaml"
assert_ok "clash.yaml has ports" grep -q 'ports: "40000-45000"' "${D}/clash.yaml"
assert_eq "singbox omits obfs" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|has("obfs")' "${D}/singbox.json")" "false"
assert_eq "singbox server_ports" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.server_ports[0]' "${D}/singbox.json")" "40000:45000"

echo "== 6. Case D: Legacy meta.json (backward compatibility) =="
write_meta_case "" "" 0 0 30 1
assert_ok "write_config succeeds on legacy meta" write_config
assert_eq "server omits obfs on legacy meta" "$(jq -r '.inbounds[]|select(.type=="hysteria2")|has("obfs")' "$CONF")" "false"
build_client_configs
hy2_uri=$(grep '^hysteria2://' "${D}/v2ray")
assert_fail "legacy v2ray omits obfs" grep -q 'obfs=' <<<"$hy2_uri"
assert_fail "legacy v2ray omits mport" grep -q 'mport=' <<<"$hy2_uri"
assert_eq "legacy singbox uses server_port" "$(jq -r '.outbounds[]|select(.tag=="proxy-hy2")|.server_port' "${D}/singbox.json")" "22001"

echo "----"
echo "通过 $pass / 失败 $fail"
[ "$fail" -eq 0 ]
