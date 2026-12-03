#!/usr/bin/env bash
# vpsm - isolated functional tests; never modify host security or service state
# shellcheck disable=SC2329,SC2030,SC2031
set -o pipefail

PROJECT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if ! command -v jq >/dev/null 2>&1 && [[ -x "$PROJECT/tests/.jq-root/usr/bin/jq" ]]; then
    export PATH="$PROJECT/tests/.jq-root/usr/bin:$PATH"
    export LD_LIBRARY_PATH="$PROJECT/tests/.jq-root/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi
for dependency in jq python3; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        echo "Missing test dependency: $dependency. Run install.sh or install jq and Python 3 first." >&2
        exit 1
    fi
done
python3 -c 'import yaml' >/dev/null 2>&1 || {
    echo "Missing test dependency: PyYAML. Install python3-yaml or python3-pyyaml first." >&2
    exit 1
}
TMP=$(mktemp -d "$PROJECT/.test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

ok_test() { PASS=$((PASS + 1)); printf 'ok %d - %s\n' "$PASS" "$1"; }
fail_test() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$1" >&2; }
assert_eq() {
    local expected=$1 actual=$2 label=$3
    if [[ $actual == "$expected" ]]; then ok_test "$label"; else
        fail_test "$label (expected '$expected', got '$actual')"
    fi
}
assert_file_contains() {
    local file=$1 text=$2 label=$3
    if grep -qF -- "$text" "$file"; then ok_test "$label"; else fail_test "$label"; fi
}
assert_file_not_contains() {
    local file=$1 text=$2 label=$3
    if ! grep -qF -- "$text" "$file"; then ok_test "$label"; else fail_test "$label"; fi
}
assert_success() {
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then ok_test "$label"; else fail_test "$label"; fi
}
assert_failure() {
    local label=$1
    shift
    if "$@" >/dev/null 2>&1; then fail_test "$label"; else ok_test "$label"; fi
}

export VPSM_ROOT="$TMP/root"
export VPSM_NO_SERVICE=1
export VPSM_SSH_DIR="$TMP/ssh"
export VPSM_SYSTEMD_DIR="$TMP/systemd"
export VPSM_SWAP_FILE="$TMP/swap/swapfile"
export VPSM_FSTAB="$TMP/fstab"
export VPSM_SWAP_SYSCTL="$TMP/sysctl.d/99-vpsm-swap.conf"
export VPSM_FW_SYSCTL="$TMP/sysctl.d/99-vpsm-conntrack.conf"
export VPSM_FW_MODLOAD="$TMP/modules-load.d/vpsm-conntrack.conf"
export VPSM_BBR_SYSCTL="$TMP/sysctl.d/99-vpsm-bbr.conf"
mkdir -p "$VPSM_ROOT" "$VPSM_SSH_DIR/sshd_config.d" "$VPSM_SYSTEMD_DIR" "$TMP/stubs"
printf 'Port 22\nInclude %s/sshd_config.d/*.conf\n' "$VPSM_SSH_DIR" >"$VPSM_SSH_DIR/sshd_config"
printf '# test fstab\n' >"$VPSM_FSTAB"

# shellcheck disable=SC1091
. "$PROJECT/src/core.sh"
for lib in xray traffic extra_sub sub caddy user firewall security manage futures_view check; do
    # shellcheck disable=SC1090
    . "$PROJECT/src/$lib.sh"
done
: >"$CUSTOM_RULES"
db_init node.example.com 443 private public abcd1234 1 2099-12-31

assert_eq 1073741824 "$(parse_quota 1G)" "quota parser uses binary units"
assert_eq "1.50 GB" "$(fmt_size 1610612736)" "size formatter retains the value"
assert_failure "invalid quota is rejected" parse_quota invalid
assert_eq 2099-12-31 "$(parse_expire 2099-12-31)" "absolute expiry parser"
assert_eq "" "$(parse_expire 0)" "never-expire parser"

user_add alice 1G
user_add bob 2G
assert_eq 2 "$(db_get '.users | length')" "two local users are created"
assert_eq 1073741824 "$(user_get alice '.quota')" "first user has an individual quota"
assert_eq 2147483648 "$(user_get bob '.quota')" "second user has a different quota"
[[ $(user_get alice '.token') != "$(user_get bob '.token')" ]] &&
    ok_test "users have independent subscription tokens" || fail_test "users have independent subscription tokens"
[[ $(sub_url alice) != "$(sub_url bob)" ]] &&
    ok_test "users have independent subscription URLs" || fail_test "users have independent subscription URLs"
assert_eq "" "$(user_get alice '.expire // ""')" "per-user expiry is absent"
assert_eq 2099-12-31 "$(db_get '.settings.expire')" "global expiry is stored once"

raw='{"stat":[{"name":"user>>>alice>>>traffic>>>uplink","value":10},{"name":"user>>>alice>>>traffic>>>downlink","value":20}]}'
traffic_apply "$raw"
assert_eq 10 "$(user_get alice '.up')" "local upload counter is accumulated"
assert_eq 20 "$(user_get alice '.down')" "local download counter is accumulated"
assert_eq 0 "$(user_get bob '.up')" "traffic is isolated by user"

db_write '.settings.last_reset = "2000-01" | .settings.reset_day = 1'
traffic_evaluate
assert_eq 0 "$(user_get alice '.up')" "monthly reset clears upload counters"
assert_eq 0 "$(user_get bob '.down')" "monthly reset clears every user"
assert_eq "$(date +%Y-%m)" "$(db_get '.settings.last_reset')" "monthly reset marker is updated"

set_expire 2000-01-01
assert_eq expired "$(user_get alice '.disabled_reason')" "global expiry disables first user"
assert_eq expired "$(user_get bob '.disabled_reason')" "global expiry disables second user"
[[ ! -f "$SUB_DIR/$(user_get alice '.token').yaml" ]] &&
    ok_test "expired user cannot obtain subscription" || fail_test "expired user cannot obtain subscription"
[[ ! -f "$CADDY_USERS/alice.conf" ]] &&
    ok_test "expired user Caddy route is removed" || fail_test "expired user Caddy route is removed"
set_expire 2099-12-31
assert_eq "" "$(user_get alice '.disabled_reason')" "extending global expiry restores eligible users"

alice_yaml="$SUB_DIR/$(user_get alice '.token').yaml"
bob_yaml="$SUB_DIR/$(user_get bob '.token').yaml"
assert_file_contains "$alice_yaml" "name: \"node.example.com\"" "local VLESS node is rendered"
assert_file_contains "$alice_yaml" "- MATCH,Final" "original final Clash rule is retained"
assert_success "generated Clash YAML is valid" python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$alice_yaml"
assert_file_contains "$XRAY_CONF" '"queryStrategy": "UseIPv4"' "Xray DNS defaults to IPv4"
assert_file_contains "$XRAY_CONF" "https+local://1.1.1.1/dns-query" "Xray DNS includes DoH fallback"
assert_file_contains "$XRAY_CONF" '"network": "udp"' "Xray routing matches UDP network"
assert_file_contains "$XRAY_CONF" '"domainStrategy": "ForceIPv4"' "Xray outbound defaults to IPv4"
assert_file_contains "$alice_yaml" "ip-version: ipv4" "Clash node defaults to IPv4"
assert_file_contains "$alice_yaml" "AND,((DST-PORT,443),(NETWORK,UDP)),REJECT" "Clash rules reject QUIC"
assert_file_contains "$alice_yaml" "name: WebRTC" "Clash YAML includes WebRTC policy group"
assert_file_contains "$alice_yaml" "DST-PORT,19302-19309,WebRTC" "Clash rules route STUN traffic to WebRTC group"
assert_file_not_contains "$alice_yaml" "name: AI" "Clash YAML omits removed AI policy group"
assert_file_not_contains "$alice_yaml" "name: Google" "Clash YAML omits removed Google policy group"
assert_file_contains "$alice_yaml" "udp: true" "Clash node defaults to udp: true"

set_udp false
assert_file_contains "$alice_yaml" "udp: false" "set_udp false generates udp: false in Clash YAML"
assert_eq "false" "$(udp_enabled && echo true || echo false)" "udp_enabled reports false"

set_udp true
assert_file_contains "$alice_yaml" "udp: true" "set_udp true restores udp: true"
assert_eq "true" "$(udp_enabled && echo true || echo false)" "udp_enabled reports true"

db_write '.users |= map(if .name == "alice" then .up = 12345 else . end)'
sub_regen
assert_file_contains "$CADDY_USERS/alice.conf" "upload=12345" "subscription info refreshes without full regeneration"
db_write '.users |= map(if .name == "alice" then .up = 0 else . end)'
sub_regen

# The subscription-userinfo header moves on every traffic tick, so a
# userinfo-only change is throttled to SUB_INFO_REFRESH (15m) on scheduled ticks
# while still flushing after the window even without new traffic, or immediately
# on a manual sync (flush).
RELOAD_LOG="$TMP/reload.log"
# Called from src/sub.sh, which shellcheck cannot follow through the sourced libs.
# shellcheck disable=SC2329
caddy_reload() { printf 'x\n' >>"$RELOAD_LOG"; return 0; }
reload_count() { wc -l <"$RELOAD_LOG" | tr -d '[:space:]'; }
: >"$RELOAD_LOG"
touch "$SUB_STAMP"
rm -f "$SUB_INFO_STAMP" "$SUB_INFO_DIRTY" "$SUB_RELOAD_PENDING"
sub_regen >/dev/null 2>&1
: >"$RELOAD_LOG"

db_write '.users |= map(if .name == "alice" then .up = 4096 else . end)'
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "the first userinfo change is published with one reload"
assert_file_contains "$CADDY_USERS/alice.conf" "upload=4096" "the userinfo header reaches the route file"
[[ ! -e $SUB_INFO_DIRTY ]] &&
    ok_test "published userinfo change clears dirty marker" || fail_test "published userinfo change clears dirty marker"

db_write '.users |= map(if .name == "alice" then .up = 8192 else . end)'
sub_regen >/dev/null 2>&1
db_write '.users |= map(if .name == "alice" then .up = 12288 else . end)'
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "userinfo-only changes inside the window do not reload Caddy"
assert_file_contains "$CADDY_USERS/alice.conf" "upload=12288" "a throttled change still reaches the route file"
[[ -f $SUB_INFO_DIRTY ]] &&
    ok_test "throttled userinfo change sets dirty marker" || fail_test "throttled userinfo change sets dirty marker"

# Idle ticks inside the window keep the dirty marker without reloading
touch -d '10 minutes ago' "$SUB_INFO_STAMP"
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "idle ticks inside the 15m window do not reload Caddy"
[[ -f $SUB_INFO_DIRTY ]] &&
    ok_test "idle ticks inside the window preserve dirty marker" || fail_test "idle ticks inside the window preserve dirty marker"

# Once the 15m window expires, a deferred userinfo change flushes even with no new traffic
touch -d '16 minutes ago' "$SUB_INFO_STAMP"
sub_regen >/dev/null 2>&1
assert_eq 2 "$(reload_count)" "an aged dirty userinfo change reloads Caddy once without new traffic"
[[ ! -e $SUB_INFO_DIRTY ]] &&
    ok_test "aged dirty flush clears dirty marker" || fail_test "aged dirty flush clears dirty marker"

# Subsequent idle ticks after flushing must not reload again
touch -d '20 minutes ago' "$SUB_INFO_STAMP"
sub_regen >/dev/null 2>&1
assert_eq 2 "$(reload_count)" "subsequent idle ticks do not reload Caddy when clean"

# Manual sync (flush) reloads immediately inside the 15m window when dirty, and skips when clean
db_write '.users |= map(if .name == "alice" then .up = 16384 else . end)'
sub_regen >/dev/null 2>&1
assert_eq 3 "$(reload_count)" "new traffic after an aged stamp reloads Caddy once"
db_write '.users |= map(if .name == "alice" then .up = 20480 else . end)'
sub_regen >/dev/null 2>&1
assert_eq 3 "$(reload_count)" "userinfo change right after reload is throttled"
sub_regen "" flush >/dev/null 2>&1
assert_eq 4 "$(reload_count)" "manual flush reloads deferred userinfo immediately inside the window"
sub_regen "" flush >/dev/null 2>&1
assert_eq 4 "$(reload_count)" "manual flush skips Caddy reload when already clean"

# A throwaway user stands in for structural changes, so the real users keep their
# tokens and the yaml paths asserted above stay valid.
db_write --arg n zoe --arg u "$(gen_uuid)" --arg t "$(gen_hex 16)" \
    '.users += [{name:$n,uuid:$u,token:$t,quota:0,up:0,down:0,enabled:true,disabled_reason:""}]'
: >"$RELOAD_LOG"
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "a new route reloads Caddy"
[[ -f $CADDY_USERS/zoe.conf ]] && ok_test "the new route is published" || fail_test "the new route is published"

db_write --arg t "$(gen_hex 16)" '.users |= map(if .name == "zoe" then .token = $t else . end)'
: >"$RELOAD_LOG"
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "rotating a subscription token reloads Caddy"
leftover=$(cd "$CADDY_USERS" && printf '%s\n' .*.tmp)
assert_eq ".*.tmp" "$leftover" "no temporary route file survives a regeneration"

db_write '.users |= map(select(.name != "zoe"))'
: >"$RELOAD_LOG"
sub_regen >/dev/null 2>&1
assert_eq 1 "$(reload_count)" "a removed route reloads Caddy"
[[ ! -f $CADDY_USERS/zoe.conf ]] &&
    ok_test "the removed route file is deleted" || fail_test "the removed route file is deleted"
assert_eq 2 "$(db_get '.users | length')" "the user list is back to its original size"

db_write '.users |= map(if .name == "alice" then .up = 0 else . end)'
sub_regen >/dev/null 2>&1
rm -f "$SUB_INFO_STAMP"
unset -f caddy_reload reload_count
# shellcheck disable=SC1090
. "$PROJECT/src/caddy.sh"

db_write '.users |= map(if .name == "alice" then .up = 2147483648 else . end)'
traffic_evaluate
assert_eq quota "$(user_get alice '.disabled_reason')" "quota exceeded marks user quota-disabled"
sub_regen force
[[ -f "$alice_yaml" ]] &&
    ok_test "quota-exceeded user can still obtain subscription" || fail_test "quota-exceeded user can still obtain subscription"
db_write '.users |= map(if .name == "alice" then .up = 0 else . end)'
traffic_evaluate
sub_regen force

printf '[\n' >"$CUSTOM_RULES"
if sub_regen force >/dev/null 2>&1; then
    fail_test "invalid custom rules are rejected"
else
    ok_test "invalid custom rules are rejected"
fi
: >"$CUSTOM_RULES"
sub_regen force
assert_success "generated Clash YAML is valid after restoring rules" python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$alice_yaml"

mkdir -p "$BIN_DIR"
printf 'v26.7.28\n' >"$BIN_DIR/xray.version"
sub_regen force
assert_file_contains "$alice_yaml" "support-x25519mlkem768: false" "legacy Xray keeps ML-KEM out of the subscription"
if vless_share_url alice | grep -qF -- "support-x25519mlkem768"; then
    fail_test "legacy Xray keeps ML-KEM out of the share link"
else
    ok_test "legacy Xray keeps ML-KEM out of the share link"
fi
printf 'v26.9.9\n' >"$BIN_DIR/xray.version"
sub_regen force
assert_file_contains "$alice_yaml" "support-x25519mlkem768: true" "new Xray enables ML-KEM in the subscription"
if vless_share_url alice | grep -qF -- "support-x25519mlkem768=true"; then
    ok_test "new Xray enables ML-KEM in the share link"
else
    fail_test "new Xray enables ML-KEM in the share link"
fi
rm -f "$BIN_DIR/xray.version"
sub_regen force

assert_eq "v26.7.28" "$(normalize_tag 26.7.28)" "a bare version gets the v prefix"
assert_eq "v26.7.28" "$(normalize_tag V26.7.28)" "an upper-case prefix is normalized"
github_latest() { printf 'v9.9.9\n'; }
tag_exists() { [[ $2 == v9.9.9 ]]; }
assert_eq "v9.9.9" "$(update_target_tag XTLS/Xray-core "$BIN_DIR/xray.version" 9.9.9)" \
    "an existing tag is accepted and normalized"
if ( update_target_tag XTLS/Xray-core "$BIN_DIR/xray.version" v0.0.0 ) >/dev/null 2>&1; then
    fail_test "an unknown tag is rejected"
else
    ok_test "an unknown tag is rejected"
fi
printf 'v9.9.9\n' >"$BIN_DIR/xray.version"
assert_eq "" "$(update_target_tag XTLS/Xray-core "$BIN_DIR/xray.version")" \
    "an already installed release is not downloaded again"
rm -f "$BIN_DIR/xray.version"

cat >"$TMP/stubs/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_ARGS_LOG"
out=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        *) shift ;;
    esac
done
[[ ${CURL_STUB_FAIL:-0} == 1 ]] && exit 22
[[ -n $out && $out != /dev/null ]] && cp "$FIXTURE" "$out"
exit 0
EOF
chmod 755 "$TMP/stubs/curl"
export PATH="$TMP/stubs:$PATH"
export FIXTURE="$PROJECT/tests/fixtures/valid.yaml"
export CURL_ARGS_LOG="$TMP/curl.args"
: >"$CURL_ARGS_LOG"
set_node_name Tokyo >/dev/null 2>&1
if ( extra_sub_attach provider https://subscriptions.example/clash.yaml ) >/dev/null 2>&1; then
    fail_test "conflicting external proxy names are rejected before attaching"
else
    ok_test "conflicting external proxy names are rejected before attaching"
fi
assert_eq 0 "$(extra_sub_count)" "failed attach leaves the database unchanged"
[[ ! -e "$SUB_EXTRA/provider.proxies.yaml" ]] &&
    ok_test "failed attach removes the cached subscription" || fail_test "failed attach removes the cached subscription"
set_node_name 0 >/dev/null 2>&1
if ( extra_sub_attach ssrf http://127.0.0.1:10085/sub.yaml ) >/dev/null 2>&1; then
    fail_test "attaching loopback URL is rejected"
else
    ok_test "attaching loopback URL is rejected"
fi
if ( extra_sub_attach metadata http://169.254.169.254/latest/meta-data/ ) >/dev/null 2>&1; then
    fail_test "attaching cloud metadata URL is rejected"
else
    ok_test "attaching cloud metadata URL is rejected"
fi
extra_sub_attach provider https://subscriptions.example/clash.yaml ""
assert_file_contains "$CURL_ARGS_LOG" "-A clash-verge" "external fetch presents a Clash user agent"
assert_eq 1 "$(extra_sub_count)" "external subscription is stored once"
assert_eq 0 "$(db_get '.settings.extra_subs[0].filter | length')" "node filter defaults to empty"
assert_file_contains "$alice_yaml" "name: Tokyo" "external proxy keeps its original name"
assert_file_not_contains "$alice_yaml" "provider: Tokyo" "external proxy name is not prefixed with the alias"
assert_file_contains "$bob_yaml" "name: Tokyo" "external subscription is shared by every user"
assert_file_contains "$alice_yaml" "- MATCH,Final" "external rules are not imported"
assert_success "merged Clash YAML remains valid" python3 -c 'import sys,yaml; d=yaml.safe_load(open(sys.argv[1], encoding="utf-8")); assert len(d["proxies"]) == 3; assert d["rules"][-1] == "MATCH,Final"' "$alice_yaml"

export FIXTURE="$PROJECT/tests/fixtures/mixed.yaml"
extra_sub_attach osaka https://subscriptions.example/mixed.yaml '^Osaka$'
assert_eq 2 "$(extra_sub_count)" "a second shared subscription is attached with a filter"
assert_file_contains "$SUB_EXTRA/osaka.names.yaml" "Osaka" "filter keeps the matching node"
assert_file_not_contains "$SUB_EXTRA/osaka.names.yaml" "SkipMe" "filter drops the other nodes"
assert_file_contains "$bob_yaml" "name: Osaka" "filtered nodes reach every user"
export FIXTURE="$PROJECT/tests/fixtures/valid.yaml"
if ( extra_sub_attach dupe https://subscriptions.example/dupe.yaml ) >/dev/null 2>&1; then
    fail_test "duplicate node names across subscriptions are rejected"
else
    ok_test "duplicate node names across subscriptions are rejected"
fi
assert_eq 2 "$(extra_sub_count)" "failed duplicate attach keeps the shared list unchanged"
[[ ! -e "$SUB_EXTRA/dupe.names.yaml" ]] &&
    ok_test "failed duplicate attach removes its cache" || fail_test "failed duplicate attach removes its cache"

extra_sub_set_filter provider '^Tokyo$'
assert_eq '^Tokyo$' "$(db_get '.settings.extra_subs[] | select(.alias == "provider") | .filter')" "node filter is stored"
list_output=$(extra_sub_list)
[[ $list_output == *"provider"* && $list_output == *'^Tokyo$'* ]] &&
    ok_test "subscription list shows every alias with its filter" || fail_test "subscription list shows every alias with its filter"
assert_file_contains "$SUB_EXTRA/provider.names.yaml" "Tokyo" "refreshed filter keeps the matching node"
assert_file_not_contains "$SUB_EXTRA/provider.names.yaml" "Quote" "refreshed filter drops the other nodes"
before_filter=$(db_get '.settings.extra_subs[] | select(.alias == "provider") | .filter')
if ( extra_sub_set_filter provider '(' ) >/dev/null 2>&1; then
    fail_test "invalid filter regular expressions are rejected"
else
    ok_test "invalid filter regular expressions are rejected"
fi
assert_eq "$before_filter" "$(db_get '.settings.extra_subs[] | select(.alias == "provider") | .filter')" \
    "a rejected filter leaves the previous filter"
if ( extra_sub_set_filter provider '^Nope$' ) >/dev/null 2>&1; then
    fail_test "a filter without matches is rejected"
else
    ok_test "a filter without matches is rejected"
fi

extra_sub_set_filter provider '^Tokyo'
python3 -c '
import yaml
with open("'"$PROJECT/tests/fixtures/valid.yaml"'") as f:
    d = yaml.safe_load(f)
d["proxies"].append({"name": "Tokyo-New", "type": "ss", "server": "1.2.3.4", "port": 8388, "cipher": "aes-128-gcm", "password": "test"})
with open("'"$TMP/custom_sub.yaml"'", "w") as f:
    yaml.safe_dump(d, f)
'
export FIXTURE="$TMP/custom_sub.yaml"
sync_all >/dev/null 2>&1
assert_file_not_contains "$alice_yaml" "Tokyo-New" "sync_all does not perform timed refresh of external subscriptions"

extra_sub_async_refresh >/dev/null 2>&1
assert_file_contains "$alice_yaml" "Tokyo-New" "async refresh updates subscription for the next request"

cache="$SUB_EXTRA/provider.proxies.yaml"
before=$(sha256sum "$cache" | awk '{print $1}')
CURL_STUB_FAIL=1 extra_sub_async_refresh >/dev/null 2>&1
after=$(sha256sum "$cache" | awk '{print $1}')
assert_eq "$before" "$after" "failed async refresh keeps the last valid cache"

export FIXTURE="$PROJECT/tests/fixtures/valid.yaml"
extra_sub_set_filter provider '^Tokyo$'

cache="$SUB_EXTRA/provider.proxies.yaml"
before=$(sha256sum "$cache" | awk '{print $1}')
if CURL_STUB_FAIL=1 extra_sub_refresh all force >/dev/null 2>&1; then
    fail_test "failed external refresh reports an error"
else
    ok_test "failed external refresh reports an error"
fi
after=$(sha256sum "$cache" | awk '{print $1}')
assert_eq "$before" "$after" "failed refresh keeps the last valid cache"
db_write '.settings.extra_subs |= map(if .alias == "osaka" then .filter = "" else . end)'
if extra_sub_refresh all force >/dev/null 2>&1; then
    fail_test "refresh reports regeneration failures"
else
    ok_test "refresh reports regeneration failures"
fi
assert_file_contains "$SUB_EXTRA/osaka.names.yaml" "Tokyo" "the failed refresh still updates its cache"
assert_file_not_contains "$alice_yaml" "Quote" "a rejected regeneration leaves the subscriptions unchanged"
extra_sub_detach provider
extra_sub_detach osaka
assert_eq 0 "$(extra_sub_count)" "detaching removes every shared subscription"
assert_file_not_contains "$alice_yaml" "Tokyo" "detaching regenerates every user's subscription"
assert_file_not_contains "$bob_yaml" "Osaka" "detaching removes the shared nodes from other users"

db_write --arg u 'https://legacy.example/sub.yaml' \
    '.users |= map(if .name == "alice" then .extra_subs = [{alias:"legacy",url:$u}] else . end)'
db_write --arg u 'https://legacy.example/other.yaml' \
    '.users |= map(if .name == "bob" then .extra_subs = [{alias:"legacy",url:$u}] else . end)'
mkdir -p "$SUB_EXTRA/alice"
cp "$PROJECT/tests/fixtures/mixed.yaml" "$SUB_EXTRA/alice/legacy.proxies.yaml"
printf '      - Legacy\n' >"$SUB_EXTRA/alice/legacy.names.yaml"
: >"$SUB_EXTRA/alice/legacy.stamp"
migration_output=$(db_migrate 2>&1)
assert_eq 1 "$(extra_sub_count)" "legacy per-user subscriptions become shared"
[[ $migration_output == *"legacy"* ]] &&
    ok_test "migration warns about aliases shared by several users" || fail_test "migration warns about aliases shared by several users"
assert_eq https://legacy.example/sub.yaml "$(db_get '.settings.extra_subs[0].url')" "migrated subscription keeps its URL"
assert_eq 0 "$(db_get '(.users[] | select(.name == "alice") | .extra_subs // []) | length')" \
    "legacy per-user subscription fields are dropped"
[[ -f $SUB_EXTRA/legacy.names.yaml && ! -d $SUB_EXTRA/alice ]] &&
    ok_test "legacy per-user cache is moved to the shared layout" || fail_test "legacy per-user cache is moved to the shared layout"
db_write '.settings.extra_subs = []'
rm -f "$SUB_EXTRA/legacy".*.yaml "$SUB_EXTRA/legacy.stamp"
sub_regen force

assert_failure "malformed external YAML is rejected" python3 "$SH_DIR/src/extra_sub.py" normalize \
    "$PROJECT/tests/fixtures/invalid.yaml" "" "$TMP/bad.proxies" "$TMP/bad.names"
assert_failure "duplicate external names are rejected" python3 "$SH_DIR/src/extra_sub.py" normalize \
    "$PROJECT/tests/fixtures/duplicate.yaml" "" "$TMP/dup.proxies" "$TMP/dup.names"
assert_failure "invalid filter regular expressions are rejected by the parser" python3 "$SH_DIR/src/extra_sub.py" check-filter "("
assert_success "empty filters are accepted by the parser" python3 "$SH_DIR/src/extra_sub.py" check-filter ""
printf '      - node.example.com\n' >"$TMP/conflict.names"
assert_failure "local and external name conflicts are rejected" python3 "$SH_DIR/src/extra_sub.py" check-names \
    "$TMP/conflict.names" node.example.com

assert_eq 53/udp "$(fw_parse_spec 53/udp)" "firewall port parser supports UDP"
assert_eq 10000-20000/tcp "$(fw_parse_spec 10000-20000)" "firewall range parser applies TCP default"
fw_rules 4 >"$TMP/fw.rules"
assert_file_contains "$TMP/fw.rules" ":VPSM-IN" "firewall uses a dedicated input chain"
assert_file_contains "$TMP/fw.rules" "-p udp --sport 67 --dport 68 -j ACCEPT" "firewall allows IPv4 DHCP"
assert_file_contains "$TMP/fw.rules" "--dport 443" "firewall allows the Xray port"
assert_file_contains "$TMP/fw.rules" "RELATED,ESTABLISHED" "firewall preserves established connections"
fw_guard_rules >"$TMP/fw-guard.rules"
assert_file_contains "$TMP/fw-guard.rules" "--uid-owner 0" "Xray API guard is root-only"
assert_file_contains "$XRAY_CONF" '"port": "10085"' "Xray routing explicitly blocks proxy clients from API port"

cat >"$TMP/stubs/sshd" <<'EOF'
#!/usr/bin/env bash
exit "${SSHD_STUB_RC:-0}"
EOF
cat >"$TMP/stubs/systemctl" <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *" is-active "* | *" is-enabled "*) exit 1 ;;
    *" cat ssh.service "*) exit 0 ;;
    *" restart ssh.service "*)
        [[ ${SSH_STUB_LISTEN:-1} == 1 ]] && : >"$SSH_TEST_LISTEN"
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$TMP/stubs/sshd" "$TMP/stubs/systemctl"
export SSH_TEST_LISTEN="$TMP/ssh-listening"
port_in_use() { [[ -f $SSH_TEST_LISTEN ]]; }
if ( set_port 22 ) >/dev/null 2>&1; then
    fail_test "Xray port cannot equal the SSH port"
else
    ok_test "Xray port cannot equal the SSH port"
fi
unset VPSM_NO_SERVICE
ssh_change_port 2222 >/dev/null 2>&1
assert_file_contains "$SSH_DROPIN" "Port 2222" "SSH success writes the managed drop-in"
assert_eq "2222" "$(fw_sshd_ports)" "SSH change disables other configured ports"
assert_file_contains "$VPSM_SSH_DIR/sshd_config" "# vpsm-disabled: Port 22" "old sshd Port directive is disabled"
assert_eq false "$(db_get --arg s '2222/tcp' '(.settings.firewall.allow // []) | any(.[]; . == $s)')" \
    "temporary SSH firewall allowance is removed"
rm -f "$SSH_TEST_LISTEN"
if (export SSH_STUB_LISTEN=0; ssh_change_port 2233 >/dev/null 2>&1); then
    fail_test "failed SSH listener triggers an error"
else
    ok_test "failed SSH listener triggers an error"
fi
assert_file_contains "$SSH_DROPIN" "Port 2222" "SSH rollback restores the previous drop-in"
assert_eq "2222" "$(fw_sshd_ports)" "SSH rollback leaves only the previous port"
assert_file_contains "$VPSM_SSH_DIR/sshd_config" "# vpsm-disabled: Port 22" "SSH rollback keeps the previous Port state"
assert_file_not_contains "$VPSM_SSH_DIR/sshd_config" "Port 2233" "SSH rollback removes the failed Port"
assert_eq false "$(db_get --arg s '2233/tcp' '(.settings.firewall.allow // []) | any(.[]; . == $s)')" \
    "SSH rollback removes its temporary firewall allowance"
export VPSM_NO_SERVICE=1

cat >"$TMP/stubs/fallocate" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
    case $1 in
        -l) size=$2; shift 2 ;;
        *) file=$1; shift ;;
    esac
done
: >"$file"
EOF
for tool in mkswap swapon swapoff; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/stubs/$tool"
    chmod 755 "$TMP/stubs/$tool"
done
chmod 755 "$TMP/stubs/fallocate"
unset VPSM_NO_SERVICE
swap_set 1M >/dev/null 2>&1
[[ -f $SWAP_FILE ]] && ok_test "swap creation uses the dedicated file" || fail_test "swap creation uses the dedicated file"
assert_file_contains "$FSTAB" "$SWAP_FILE none swap sw 0 0" "swap creation persists fstab"
swap_set 2M >/dev/null 2>&1
assert_eq 1 "$(awk -v file="$SWAP_FILE" '$1 == file {n++} END {print n+0}' "$FSTAB")" "swap resize keeps one fstab entry"
swap_off >/dev/null 2>&1
[[ ! -e $SWAP_FILE ]] && ok_test "swap off removes only the managed file" || fail_test "swap off removes only the managed file"
assert_eq 0 "$(awk -v file="$SWAP_FILE" '$1 == file {n++} END {print n+0}' "$FSTAB")" "swap off removes its fstab entry"
export VPSM_NO_SERVICE=1

# apply_state must force a restart when the Xray API is unavailable
mkdir -p "$BIN_DIR"
cat >"$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "run -test") exit 0 ;;
    *) exit 1 ;;
esac
EOF
chmod 755 "$XRAY_BIN"
cat >"$TMP/stubs/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$SYSTEMCTL_LOG"
exit 0
EOF
chmod 755 "$TMP/stubs/systemctl"
export SYSTEMCTL_LOG="$TMP/systemctl.log"
: >"$SYSTEMCTL_LOG"
unset VPSM_NO_SERVICE
xray_active() { return 0; }
traffic_pull() { return 1; }
xray_adu() { return 1; }
user_add carol 0 >/dev/null 2>&1
assert_file_contains "$XRAY_CONF" '"email": "carol"' "force restart writes the new user into the config"
if grep -q 'restart vpsm-xray' "$SYSTEMCTL_LOG"; then
    ok_test "API failure still forces an Xray restart"
else
    fail_test "API failure still forces an Xray restart"
fi
before_restarts=$(grep -c 'restart vpsm-xray' "$SYSTEMCTL_LOG")
svc_restart xray >/dev/null 2>&1
after_restarts=$(grep -c 'restart vpsm-xray' "$SYSTEMCTL_LOG")
assert_eq "$((before_restarts + 1))" "$after_restarts" "manual restart forces Xray when the API is unavailable"
export VPSM_NO_SERVICE=1

apply_state() { return 1; }
if ( user_add dave 0 ) >/dev/null 2>&1; then
    fail_test "failed user add is rolled back"
else
    ok_test "failed user add is rolled back"
fi
assert_eq 0 "$(db_get '.users | map(select(.name == "dave")) | length')" "failed user add leaves the database unchanged"

gen_x25519() { printf 'newpriv\nnewpub\n'; }
xray_gen_config() { return 1; }
old_key=$(db_get '.settings.private_key')
if ( set_key anykey ) >/dev/null 2>&1; then
    fail_test "failed key rotation is rolled back"
else
    ok_test "failed key rotation is rolled back"
fi
assert_eq "$old_key" "$(db_get '.settings.private_key')" "failed key rotation keeps the previous key"

for _lib in xray traffic extra_sub sub caddy user firewall security manage futures_view check; do
    # shellcheck disable=SC1090
    . "$PROJECT/src/$_lib.sh"
done
unset _lib

# FuturesView functionality tests
assert_eq "false" "$(fv_enabled && echo true || echo false)" "FuturesView is disabled by default"
assert_file_contains "$CADDYFILE" "$CADDY_SUB_LOG" "Caddyfile configures subscription access log"
assert_file_contains "$CADDYFILE" 'request>uri replace "/sub/[REDACTED]"' "Caddyfile redacts subscription token in logs"
assert_file_contains "$CADDYFILE" "log_skip @not_sub" "Caddyfile skips non-subscription logs"
assert_file_not_contains "$CADDYFILE" "handle /api/*" "Caddyfile has no FuturesView API proxy by default"
assert_file_contains "$CADDYFILE" "try_files {path} /index.html" "Caddyfile has SPA fallback"

fv_test_pass=$(fv_gen_password)
[[ ${#fv_test_pass} -ge 16 && ${#fv_test_pass} -le 32 ]] &&
    ok_test "fv_gen_password produces valid high-strength password" || fail_test "fv_gen_password produces valid high-strength password"
[[ $fv_test_pass =~ ^[A-Za-z0-9]+$ ]] &&
    ok_test "fv_gen_password stays inside an unambiguous alphabet" ||
    fail_test "fv_gen_password stays inside an unambiguous alphabet"
[[ $fv_test_pass != Fv* ]] &&
    ok_test "fv_gen_password has no enumerable timestamp fallback" ||
    fail_test "fv_gen_password has no enumerable timestamp fallback"

# The favicon is written only when absent, so a panel's own icon is never replaced
rm -f "$WWW_DIR/favicon.ico"
caddy_gen >/dev/null 2>&1
[[ -s $WWW_DIR/favicon.ico ]] &&
    ok_test "caddy_gen creates a favicon when the site has none" ||
    fail_test "caddy_gen creates a favicon when the site has none"
printf 'custom-icon' >"$WWW_DIR/favicon.ico"
caddy_gen >/dev/null 2>&1
assert_eq "custom-icon" "$(cat "$WWW_DIR/favicon.ico")" "an existing favicon is never overwritten"
assert_success "the inlined favicon decodes to a well-formed 16x16 ICO" \
    python3 -c 'import base64,struct,sys; d=base64.b64decode(sys.argv[1]); assert struct.unpack_from("<HHH", d, 0) == (0, 1, 1), "bad ICONDIR"; assert d[6] == 16 and d[7] == 16, "not 16x16"; size, off = struct.unpack_from("<II", d, 14); assert len(d) == off + size, "truncated payload"; assert d[off:off + 8] == b"\x89PNG\r\n\x1a\n", "no PNG payload"' \
    "$CADDY_FAVICON_B64"

# A fallback that silently degraded to the generated placeholder is a strong tell
printf '<!doctype html><html><body><div id="root"></div></body></html>\n' >"$TMP/real-index.html"
assert_failure "a real single-page app is not mistaken for a placeholder" \
    caddy_index_is_placeholder "$TMP/real-index.html"
caddy_gen_index >"$TMP/gen-index.html"
assert_success "a generated fallback page is recognised as a placeholder" \
    caddy_index_is_placeholder "$TMP/gen-index.html"
printf '%s\n' "$CADDY_OLD_INDEX" >"$TMP/old-index.html"
assert_success "the legacy under-construction page is recognised as a placeholder" \
    caddy_index_is_placeholder "$TMP/old-index.html"
assert_failure "an absent index.html is not reported as a placeholder" \
    caddy_index_is_placeholder "$TMP/absent-index.html"

db_write '.settings.futures_view.enabled = true'
printf '%s\n' "$CADDY_OLD_INDEX" >"$WWW_DIR/index.html"
stale_warn=$(caddy_gen 2>&1 >/dev/null)
[[ $stale_warn == *"placeholder"* ]] &&
    ok_test "an enabled panel behind a placeholder fallback warns at deploy time" ||
    fail_test "an enabled panel behind a placeholder fallback warns at deploy time"
caddy_gen
assert_file_contains "$CADDYFILE" "handle /api/*" "Caddyfile includes /api/* handle when FuturesView enabled"
assert_file_contains "$CADDYFILE" "reverse_proxy 127.0.0.1:8888" "Caddyfile proxies /api/* to FV_PORT"

fv_status_out=$(fv_status)
[[ $fv_status_out == *"FuturesView Panel Status"* && $fv_status_out == *"127.0.0.1:8888"* ]] &&
    ok_test "fv_status displays status and port" || fail_test "fv_status displays status and port"

assert_eq 60 "$(fv_cpu_limit)" "FuturesView CPU limit defaults to 60%"
fv_rendered=$(fv_render_unit)
[[ $fv_rendered == *"CPUQuota=60%"* ]] &&
    ok_test "FuturesView unit includes default 60% CPUQuota" || fail_test "FuturesView unit includes default 60% CPUQuota"
[[ $fv_rendered == *"Nice=15"* ]] &&
    ok_test "FuturesView unit includes low Nice priority" || fail_test "FuturesView unit includes low Nice priority"

fv_set_cpu_limit_cmd 75 >/dev/null 2>&1
assert_eq 75 "$(fv_cpu_limit)" "fv_set_cpu_limit_cmd updates CPU limit to 75%"
fv_rendered=$(fv_render_unit)
[[ $fv_rendered == *"CPUQuota=75%"* ]] &&
    ok_test "FuturesView unit renders updated 75% CPUQuota" || fail_test "FuturesView unit renders updated 75% CPUQuota"

fv_set_cpu_limit_cmd off >/dev/null 2>&1
assert_eq 0 "$(fv_cpu_limit)" "fv_set_cpu_limit_cmd off disables CPU limit"
fv_rendered=$(fv_render_unit)
[[ $fv_rendered != *"CPUQuota="* ]] &&
    ok_test "disabled CPU limit removes CPUQuota from unit" || fail_test "disabled CPU limit removes CPUQuota from unit"
[[ $fv_rendered != *"@FV_CPU_OPTS@"* && $fv_rendered != *"@FV_ENV_OPTS@"* ]] &&
    ok_test "rendered unit leaves no leftover template placeholders" || fail_test "rendered unit leaves no leftover template placeholders"

fv_status_off=$(fv_status)
[[ $fv_status_off == *"CPU limit:     Disabled (unlimited)"* ]] &&
    ok_test "fv_status displays disabled CPU limit" || fail_test "fv_status displays disabled CPU limit"

fv_set_cpu_limit_cmd 60 >/dev/null 2>&1
fv_status_on=$(fv_status)
[[ $fv_status_on == *"CPU limit:     60% (Nice=15, low priority)"* ]] &&
    ok_test "fv_status displays active CPU limit" || fail_test "fv_status displays active CPU limit"

assert_eq "" "$(fv_get_dce_api_key)" "FuturesView DCE API key is empty by default"
assert_eq "" "$(fv_get_dce_secret)" "FuturesView DCE secret is empty by default"
fv_status_dce_none=$(fv_status)
[[ $fv_status_dce_none == *"DCE Credentials: Not set"* ]] &&
    ok_test "fv_status displays DCE credentials not set" || fail_test "fv_status displays DCE credentials not set"

fv_set_dce_credentials_cmd "test-dce-key-abc12345" "test-dce-secret-xyz67890" >/dev/null 2>&1
assert_eq "test-dce-key-abc12345" "$(fv_get_dce_api_key)" "fv_set_dce_credentials_cmd updates DCE API key"
assert_eq "test-dce-secret-xyz67890" "$(fv_get_dce_secret)" "fv_set_dce_credentials_cmd updates DCE secret"
fv_rendered=$(fv_render_unit)
[[ $fv_rendered != *"DCE_API_KEY"* && $fv_rendered != *"DCE_SECRET"* ]] &&
    ok_test "FuturesView unit does not leak plaintext DCE credentials" ||
    fail_test "FuturesView unit does not leak plaintext DCE credentials"
assert_file_contains "$FV_ENV_FILE" 'DCE_API_KEY="test-dce-key-abc12345"' "DCE API key is written to protected futures-view.env file"
assert_file_contains "$FV_ENV_FILE" 'DCE_SECRET="test-dce-secret-xyz67890"' "DCE secret is written to protected futures-view.env file"
assert_eq "600" "$(stat -c %a "$FV_ENV_FILE")" "FuturesView env file has 0600 permissions"
[[ ! -e "$FV_DIR/.env" ]] &&
    ok_test "FuturesView env file is stored outside vpsm-fv-writable FV_DIR" ||
    fail_test "FuturesView env file is stored outside vpsm-fv-writable FV_DIR"

fv_status_dce_set=$(fv_status)
[[ $fv_status_dce_set == *"DCE Credentials: Configured (Key: test****2345, Secret: test****7890)"* ]] &&
    ok_test "fv_status displays masked DCE credentials" || fail_test "fv_status displays masked DCE credentials"

fv_set_dce_credentials_cmd clear >/dev/null 2>&1
assert_eq "" "$(fv_get_dce_api_key)" "fv_set_dce_credentials_cmd clear resets DCE API key"
assert_eq "" "$(fv_get_dce_secret)" "fv_set_dce_credentials_cmd clear resets DCE secret"
[[ ! -f "$FV_ENV_FILE" ]] &&
    ok_test "cleared DCE credentials removes futures-view.env when empty" ||
    fail_test "cleared DCE credentials removes futures-view.env when empty"

db_write '.settings.futures_view.enabled = false'
caddy_gen
assert_file_not_contains "$CADDYFILE" "handle /api/*" "disabling FuturesView removes API proxy from Caddyfile"

# Disguise health check: read-only, and it must never abort its caller
if cert_out=$(cert_summary); then
    ok_test "cert_summary never fails, whatever the probe finds"
else
    fail_test "cert_summary never fails, whatever the probe finds"
fi
[[ $cert_out == *"unavailable"* ]] &&
    ok_test "cert_summary reports an unreachable fallback site as unavailable" ||
    fail_test "cert_summary reports an unreachable fallback site as unavailable (got '$cert_out')"
if node_check >"$TMP/check.out" 2>&1; then
    fail_test "node_check fails while the node services are down"
else
    ok_test "node_check fails while the node services are down"
fi
assert_file_contains "$TMP/check.out" "failed" "node_check prints a pass/warn/fail tally"
assert_file_contains "$TMP/check.out" "Reality dest" "node_check verifies the Reality dest"
assert_file_contains "$TMP/check.out" "placeholder" "node_check reports the degraded fallback page"

if grep -R -E -n 'cluster_cmd|cluster_is|menu_cluster|cluster_(init|join|report|fetch)' \
    "$PROJECT/src" "$PROJECT/systemd" "$PROJECT/vpsm.sh" "$PROJECT/install.sh" >/dev/null; then
    fail_test "production code contains no cluster runtime calls"
else
    ok_test "production code contains no cluster runtime calls"
fi
help_output=$(bash "$PROJECT/vpsm.sh" help)
[[ $help_output == *"single-node multi-user"* ]] && ok_test "English CLI help is available" || fail_test "English CLI help is available"
menu_output=$(printf '0\n' | bash "$PROJECT/vpsm.sh" 2>/dev/null)
if [[ $menu_output == *"1) Change SSH port"* && $menu_output == *"11) Check disguise health"* &&
    $menu_output == *"17) Manage FuturesView panel"* && $menu_output == *"18) Uninstall vpsm"* ]]; then
    ok_test "interactive CLI renders the complete numeric panel"
else
    fail_test "interactive CLI renders the complete numeric panel"
fi
if [[ $menu_output == *" Security "* && $menu_output == *" Node "* && $menu_output == *" System "* ]]; then
    ok_test "fixed menu renders every category"
else
    fail_test "fixed menu renders every category"
fi
menu_section=$(printf '%s\n' "$menu_output" | grep -m1 ' Security ')
menu_left=${menu_section%% Security*}
menu_right=${menu_section##* Security }
assert_eq "${#menu_left}" "${#menu_right}" "category titles are centered"
menu_first=$(printf '%s\n' "$menu_output" | head -n 1)
[[ $menu_first == *"vpsm $VPSM_VERSION"* ]] && ok_test "menu banner shows the script version" || fail_test "menu banner shows the script version"
menu_panel_width=$(printf '%s\n' "$menu_output" | awk '{ if (length($0) > w) w = length($0) } END { print w }')
assert_eq "$menu_panel_width" "${#menu_first}" "menu rules are as wide as the longest line"
menu_bad_rules=$(printf '%s\n' "$menu_output" | awk -v w="$menu_panel_width" 'substr($0, 1, 3) == "===" { if (length($0) != w) c++ } END { print c + 0 }')
assert_eq 0 "$menu_bad_rules" "every category rule spans the panel width"
assert_file_contains "$PROJECT/README.md" "## Disclaimer" "README retains the disclaimer heading"
assert_file_contains "$PROJECT/README.md" "The authors accept no liability for any misuse" "README retains the full disclaimer"

# Security hardening regression tests
if timeout 2 bash "$PROJECT/vpsm.sh" </dev/null >/dev/null 2>&1; then
    ok_test "menu exits cleanly on stdin EOF without spinning"
else
    fail_test "menu exits cleanly on stdin EOF without spinning"
fi
if ( do_uninstall </dev/null ) >/dev/null 2>&1; then
    fail_test "non-interactive uninstall without -y is refused"
else
    ok_test "non-interactive uninstall without -y is refused"
fi
[[ -f $DB ]] && ok_test "refused uninstall preserves database" || fail_test "refused uninstall preserves database"
if ( fw_enable </dev/null ) >/dev/null 2>&1; then
    fail_test "non-interactive fw_enable without -y is refused"
else
    ok_test "non-interactive fw_enable without -y is refused"
fi

printf 'DOMAIN-SUFFIX,good.example.com,Proxy\n' >"$CUSTOM_RULES"
sub_regen force >/dev/null 2>&1
bad_editor="$TMP/bad-editor.sh"
printf '#!/usr/bin/env bash\nprintf "[\n" >"$1"\n' >"$bad_editor"
chmod 755 "$bad_editor"
if ( EDITOR="$bad_editor" edit_rules ) >/dev/null 2>&1; then
    fail_test "edit_rules rejects invalid YAML rules"
else
    ok_test "edit_rules rejects invalid YAML rules"
fi
assert_file_contains "$CUSTOM_RULES" "good.example.com" "edit_rules restores previous valid rules on failure"
: >"$CUSTOM_RULES"
sub_regen force >/dev/null 2>&1

# Regression tests for security, concurrency, and runtime hardening fixes
# 1. SSRF redirect protection in extra_sub_fetch
cat >"$TMP/stubs/curl-redir" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_REDIR_LOG"
out="" hdr=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        -D) hdr=$2; shift 2 ;;
        *) shift ;;
    esac
done
if [[ -n $hdr ]]; then
    printf 'HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:10085/secret\r\n\r\n' >"$hdr"
fi
: >"$out"
printf '302\thttp://127.0.0.1:10085/secret'
EOF
chmod 755 "$TMP/stubs/curl-redir"
export CURL_REDIR_LOG="$TMP/curl-redir.log"
: >"$CURL_REDIR_LOG"
mkdir -p "$TMP/redir-bin"
cp "$TMP/stubs/curl-redir" "$TMP/redir-bin/curl"
if ( PATH="$TMP/redir-bin:$PATH" extra_sub_fetch redir https://subscriptions.example/start.yaml ) >/dev/null 2>&1; then
    fail_test "extra_sub_fetch rejects 302 redirect to loopback SSRF target"
else
    ok_test "extra_sub_fetch rejects 302 redirect to loopback SSRF target"
fi
assert_file_not_contains "$CURL_REDIR_LOG" "127.0.0.1:10085" "curl never requests forbidden redirect destination"

# 2. Failed async external refresh backs off briefly without extending success cooldown
rm -f "$EXTRA_REFRESH_STAMP" "$EXTRA_ATTEMPT_STAMP"
db_write '.settings.extra_subs = [{alias:"retrytest",url:"https://subscriptions.example/clash.yaml",filter:""}]'
CURL_STUB_FAIL=1 extra_sub_async_refresh >/dev/null 2>&1
[[ ! -e $EXTRA_REFRESH_STAMP && -f $EXTRA_ATTEMPT_STAMP ]] &&
    ok_test "failed async external refresh writes failure backoff stamp without success cooldown" ||
    fail_test "failed async external refresh writes failure backoff stamp without success cooldown"
: >"$CURL_ARGS_LOG"
extra_sub_async_refresh >/dev/null 2>&1
[[ ! -s $CURL_ARGS_LOG && ! -e $SUB_EXTRA/retrytest.proxies.yaml ]] &&
    ok_test "async external refresh skips repeated retries inside failure backoff window" ||
    fail_test "async external refresh skips repeated retries inside failure backoff window"
touch -d '10 minutes ago' "$EXTRA_ATTEMPT_STAMP"
extra_sub_async_refresh >/dev/null 2>&1
[[ -f $EXTRA_REFRESH_STAMP && -f $SUB_EXTRA/retrytest.proxies.yaml ]] &&
    ok_test "async external refresh recovers on next attempt after backoff window expires" ||
    fail_test "async external refresh recovers on next attempt after backoff window expires"
db_write '.settings.extra_subs = []'
rm -f "$SUB_EXTRA/retrytest".* "$EXTRA_REFRESH_STAMP" "$EXTRA_ATTEMPT_STAMP"
sub_regen force >/dev/null 2>&1

# 3. FuturesView non-root hardening, non-443 Host/Origin allowlist, and static cleanup
fv_rendered=$(fv_render_unit)
[[ $fv_rendered == *"User=vpsm-fv"* && $fv_rendered == *"Group=vpsm-fv"* &&
    $fv_rendered == *"ProtectSystem=strict"* && $fv_rendered == *"ReadWritePaths="* ]] &&
    ok_test "FuturesView unit runs unprivileged with strict filesystem isolation" ||
    fail_test "FuturesView unit runs unprivileged with strict filesystem isolation"
db_write '.settings.port = 8444'
fv_rendered=$(fv_render_unit)
[[ $fv_rendered == *"FT_WEB_ALLOWED_HOSTS=127.0.0.1,localhost,node.example.com,node.example.com:8444"* &&
    $fv_rendered == *"FT_WEB_ALLOWED_ORIGINS=https://node.example.com:8444,http://node.example.com:8444,"* ]] &&
    ok_test "FuturesView unit includes non-443 port in allowed hosts and origins" ||
    fail_test "FuturesView unit includes non-443 port in allowed hosts and origins"
db_write '.settings.port = 443'
mkdir -p "$FV_DIR/web/static" "$WWW_DIR"
printf 'new\n' >"$FV_DIR/web/static/index.html"
printf 'stale\n' >"$WWW_DIR/old-chunk.js"
fv_sync_static_assets
[[ ! -e $WWW_DIR/old-chunk.js && -f $WWW_DIR/index.html ]] &&
    ok_test "fv_sync_static_assets removes stale frontend build artifacts" ||
    fail_test "fv_sync_static_assets removes stale frontend build artifacts"
rm -rf "$FV_DIR"

# 4. update_cmd all continues after a subshell failure
if (
    update_core() { err "core failed"; }
    update_caddy() { : >"$TMP/caddy-updated"; }
    update_sh() { : >"$TMP/sh-updated"; }
    update_cmd all
) >/dev/null 2>&1; then
    fail_test "update_cmd all exits non-zero when one component fails"
else
    ok_test "update_cmd all exits non-zero when one component fails"
fi
[[ -f $TMP/caddy-updated && -f $TMP/sh-updated ]] &&
    ok_test "update_cmd all continues updating remaining components after failure" ||
    fail_test "update_cmd all continues updating remaining components after failure"

# 5. edit_rules validates YAML even when zero active users exist
user_disable alice >/dev/null 2>&1
user_disable bob >/dev/null 2>&1
printf 'DOMAIN-SUFFIX,good-zero.example.com,Proxy\n' >"$CUSTOM_RULES"
if ( EDITOR="$bad_editor" edit_rules ) >/dev/null 2>&1; then
    fail_test "edit_rules rejects invalid YAML even when all users are disabled"
else
    ok_test "edit_rules rejects invalid YAML even when all users are disabled"
fi
assert_file_contains "$CUSTOM_RULES" "good-zero.example.com" "edit_rules preserves valid rules when zero users are active"
: >"$CUSTOM_RULES"
user_enable alice >/dev/null 2>&1
user_enable bob >/dev/null 2>&1
sub_regen force >/dev/null 2>&1

# 6. ssh_change_port rejects internal vpsm ports and Xray port
for bad_ssh_port in 443 8443 10085 8888; do
    if ( ssh_change_port "$bad_ssh_port" ) >/dev/null 2>&1; then
        fail_test "ssh_change_port rejects reserved/Xray port $bad_ssh_port"
    else
        ok_test "ssh_change_port rejects reserved/Xray port $bad_ssh_port"
    fi
done

# 7. subscription_menu rejects non-existent usernames cleanly
sub_menu_out=$(printf '8\nno_such_user\n\n0\n' | bash "$PROJECT/vpsm.sh" 2>&1)
[[ $sub_menu_out == *"does not exist"* && $sub_menu_out != *"Clash subscription:"* ]] &&
    ok_test "subscription_menu rejects missing user without printing empty URLs" ||
    fail_test "subscription_menu rejects missing user without printing empty URLs"

# 8. set_port rolls back database and configs cleanly on generation failure
old_port=$(db_get '.settings.port')
if (
    xray_gen_config() { return 1; }
    set_port 8445
) >/dev/null 2>&1; then
    fail_test "set_port fails when xray_gen_config fails"
else
    ok_test "set_port fails when xray_gen_config fails"
fi
assert_eq "$old_port" "$(db_get '.settings.port')" "failed set_port preserves previous port in database"
if (
    caddy_gen() { return 1; }
    set_port 8445
) >/dev/null 2>&1; then
    fail_test "set_port fails when caddy_gen fails"
else
    ok_test "set_port fails when caddy_gen fails"
fi
assert_eq "$old_port" "$(db_get '.settings.port')" "set_port restores port when caddy_gen fails"
assert_file_contains "$XRAY_CONF" "\"port\": $old_port" "set_port restores Xray config port on rollback"

# 9. Docker firewall protection filters ingress without blocking container egress
fw_apply_out=$(fw_apply)
[[ $fw_apply_out == *":VPSM-DOCKER "* &&
    $fw_apply_out == *":VPSM-DOCKER-IN "* &&
    $fw_apply_out == *"-A VPSM-DOCKER -i docker0 -j RETURN"* &&
    $fw_apply_out == *"-A VPSM-DOCKER -i br-+ -j RETURN"* &&
    $fw_apply_out == *"-A VPSM-DOCKER -o docker0 -j VPSM-DOCKER-IN"* &&
    $fw_apply_out == *"-p tcp -m conntrack --ctorigdstport 443 -j RETURN"* &&
    $fw_apply_out == *"-A VPSM-DOCKER-IN -j DROP"* ]] &&
    ok_test "fw_apply generates dedicated VPSM-DOCKER rules allowing egress and filtering ingress" ||
    fail_test "fw_apply generates dedicated VPSM-DOCKER rules allowing egress and filtering ingress"
[[ $fw_apply_out != *"DOCKER-USER -j VPSM-IN"* ]] &&
    ok_test "fw_apply does not attach VPSM-IN directly to DOCKER-USER" ||
    fail_test "fw_apply does not attach VPSM-IN directly to DOCKER-USER"

mkdir -p "$TMP/fw-bin"
cat >"$TMP/fw-bin/iptables" <<'EOF'
#!/usr/bin/env bash
printf 'iptables %s\n' "$*" >>"$FW_STUB_LOG"
case " $* " in
    *" -L DOCKER-USER "*) exit 0 ;;
    *" -C INPUT -j VPSM-IN "*) exit 0 ;;
    *" -C DOCKER-USER -j VPSM-IN "*) [[ -f $FW_LEGACY_HOOK ]] && exit 0 || exit 1 ;;
    *" -D DOCKER-USER -j VPSM-IN "*)
        if [[ -f $FW_LEGACY_HOOK ]]; then
            rm -f "$FW_LEGACY_HOOK"
            exit 0
        fi
        exit 1
        ;;
    *" -C DOCKER-USER -j VPSM-DOCKER "*) [[ -f $FW_DOCKER_HOOK ]] && exit 0 || exit 1 ;;
    *" -I DOCKER-USER 1 -j VPSM-DOCKER "*) : >"$FW_DOCKER_HOOK"; exit 0 ;;
    *" -D "*) exit 1 ;;
    *) exit 0 ;;
esac
EOF
cat >"$TMP/fw-bin/iptables-restore" <<'EOF'
#!/usr/bin/env bash
printf 'iptables-restore %s\n' "$*" >>"$FW_STUB_LOG"
cat >>"$FW_RESTORE_LOG"
EOF
cat >"$TMP/fw-bin/ip6tables" <<'EOF'
#!/usr/bin/env bash
printf 'ip6tables %s\n' "$*" >>"$FW_STUB_LOG"
case " $* " in
    *" -L DOCKER-USER "*) exit 1 ;;
    *" -D "*) exit 1 ;;
    *) exit 0 ;;
esac
EOF
cat >"$TMP/fw-bin/ip6tables-restore" <<'EOF'
#!/usr/bin/env bash
printf 'ip6tables-restore %s\n' "$*" >>"$FW_STUB_LOG"
cat >/dev/null
EOF
chmod 755 "$TMP/fw-bin/"*
export FW_STUB_LOG="$TMP/fw-stub.log"
export FW_RESTORE_LOG="$TMP/fw-restore.log"
export FW_LEGACY_HOOK="$TMP/fw-legacy-hook"
export FW_DOCKER_HOOK="$TMP/fw-docker-hook"
: >"$FW_STUB_LOG"
: >"$FW_RESTORE_LOG"
: >"$FW_LEGACY_HOOK"
fw_allowed | cut -f1 >"$FW_STAMP"
db_write '.settings.firewall.enabled = true'
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/fw-bin:$PATH" fw_ports_ensure >/dev/null 2>&1
)
db_write '.settings.firewall.enabled = false'
assert_file_contains "$FW_STUB_LOG" "-D DOCKER-USER -j VPSM-IN" "fw_ports_ensure migrates away from legacy DOCKER-USER VPSM-IN hook"
assert_file_contains "$FW_STUB_LOG" "-I DOCKER-USER 1 -j VPSM-DOCKER" "fw_ports_ensure installs dedicated VPSM-DOCKER hook"
assert_file_contains "$FW_RESTORE_LOG" ":VPSM-DOCKER - [0:0]" "fw_ports_ensure loads VPSM-DOCKER chains"

# 10. vpsm-extra-sub.path omits TriggerLimit and async refresh detects config race
assert_file_not_contains "$PROJECT/systemd/vpsm-extra-sub.path" "TriggerLimit" \
    "vpsm-extra-sub.path omits TriggerLimit to avoid permanent failure"
mkdir -p "$TMP/race-bin"
cat >"$TMP/race-bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        *) shift ;;
    esac
done
cp "$FIXTURE" "$out"
# Simulate an administrator changing the filter while async fetch is in flight
tmpdb=$(mktemp "$DB.race.XXXXXX")
jq '.settings.extra_subs |= map(if .alias == "racetest" then .filter = "^Quote$" else . end)' "$DB" >"$tmpdb" && mv -f "$tmpdb" "$DB"
EOF
chmod 755 "$TMP/race-bin/curl"
rm -f "$EXTRA_REFRESH_STAMP" "$EXTRA_ATTEMPT_STAMP" "$SUB_EXTRA/racetest".*
db_write '.settings.extra_subs = [{alias:"racetest",url:"https://subscriptions.example/clash.yaml",filter:"^Tokyo$"}]'
(
    PATH="$TMP/race-bin:$PATH" extra_sub_async_refresh force >/dev/null 2>&1
)
[[ ! -e $SUB_EXTRA/racetest.proxies.yaml ]] &&
    ok_test "async refresh discards stale cache when filter changes mid-flight" ||
    fail_test "async refresh discards stale cache when filter changes mid-flight"
db_write '.settings.extra_subs = []'
rm -f "$SUB_EXTRA/racetest".* "$EXTRA_REFRESH_STAMP" "$EXTRA_ATTEMPT_STAMP"
sub_regen force >/dev/null 2>&1

# 11. update_sh restores database snapshot when post-update regen fails
mkdir -p "$TMP/upd-root/sh" "$TMP/upd-pkg/vpsm-new/src" "$TMP/upd-pkg/vpsm-new/templates" "$TMP/upd-pkg/vpsm-new/systemd"
cp "$PROJECT/vpsm.sh" "$TMP/upd-root/sh/"
cp -r "$PROJECT/src" "$PROJECT/templates" "$PROJECT/systemd" "$TMP/upd-root/sh/"
printf 'owner/repo main\n' >"$TMP/upd-root/repo"
jq -n '{settings:{domain:"upd.example.com",port:443,private_key:"priv",public_key:"pub",short_ids:["abcd1234"],reset_day:1,last_reset:"2026-01",expire:"",extra_subs:[],sentinel:"keep-me"},users:[]}' >"$TMP/upd-root/users.json"
cat >"$TMP/upd-pkg/vpsm-new/vpsm.sh" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == regen ]]; then
    db="${VPSM_ROOT}/users.json"
    tmp=$(mktemp "${db}.XXXXXX")
    jq '.settings.sentinel = "mutated"' "$db" >"$tmp" && mv -f "$tmp" "$db"
    exit 1
fi
exit 0
EOF
printf '#!/usr/bin/env bash\n# stub\n' >"$TMP/upd-pkg/vpsm-new/install.sh"
printf '#!/usr/bin/env bash\n# stub\n' >"$TMP/upd-pkg/vpsm-new/src/core.sh"
chmod 755 "$TMP/upd-pkg/vpsm-new/vpsm.sh"
tar -czf "$TMP/upd.tgz" -C "$TMP/upd-pkg" vpsm-new
if (
    export VPSM_ROOT="$TMP/upd-root"
    # shellcheck disable=SC1091
    . "$TMP/upd-root/sh/src/core.sh"
    for _l in xray traffic extra_sub sub caddy user firewall security manage futures_view check; do
        # shellcheck disable=SC1090
        . "$SH_DIR/src/$_l.sh"
    done
    dl() { cp "$TMP/upd.tgz" "$2"; }
    update_sh
) >/dev/null 2>&1; then
    fail_test "update_sh returns failure when post-update regen fails"
else
    ok_test "update_sh returns failure when post-update regen fails"
fi
assert_eq "keep-me" "$(jq -r '.settings.sentinel' "$TMP/upd-root/users.json")" \
    "update_sh restores database snapshot when rolling back failed update"
assert_file_contains "$TMP/upd-root/sh/vpsm.sh" "node_cmd" \
    "update_sh restores previous scripts on rollback"

# 12. vpsm node rejects unknown subcommands instead of silently renaming node
node_bad_out=$(bash "$PROJECT/vpsm.sh" node prot 8443 2>&1) && rc=0 || rc=$?
((rc != 0)) && [[ $node_bad_out == *"Usage: vpsm node"* ]] &&
    ok_test "vpsm node rejects unknown subcommands with usage error" ||
    fail_test "vpsm node rejects unknown subcommands with usage error"
assert_eq "node.example.com" "$(node_name)" "rejected vpsm node typo leaves node name unchanged"

# 13. FuturesView privilege drop, symlink protection, and secret handling
mkdir -p "$FV_DIR/web/static" "$WWW_DIR"
printf 'ok\n' >"$FV_DIR/web/static/index.html"
ln -sf "$DB" "$FV_DIR/web/static/leak.json"
fv_sync_static_assets
[[ -f $WWW_DIR/index.html && ! -e $WWW_DIR/leak.json ]] &&
    ok_test "fv_sync_static_assets ignores symlinks into sensitive files" ||
    fail_test "fv_sync_static_assets ignores symlinks into sensitive files"
rm -rf "$FV_DIR"

mkdir -p "$FV_DIR/.venv/bin" "$TMP/fv-bin"
cat >"$TMP/fv-bin/runuser" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FV_RUNUSER_LOG"
while [[ $# -gt 0 && $1 != "--" ]]; do shift; done
[[ $1 == "--" ]] && shift
if [[ $1 == env ]]; then
    shift
    while [[ $# -gt 0 && ($1 == -* || $1 == *=*) ]]; do shift; done
fi
"$@"
EOF
cat >"$TMP/fv-bin/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$TMP/fv-bin/getent" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$FV_DIR/.venv/bin/python" <<'EOF'
#!/usr/bin/env bash
cat >"$FV_PY_STDIN"
EOF
chmod 755 "$TMP/fv-bin/"* "$FV_DIR/.venv/bin/python"
export FV_RUNUSER_LOG="$TMP/fv-runuser.log"
export FV_PY_STDIN="$TMP/fv-py-stdin.txt"
: >"$FV_RUNUSER_LOG"
: >"$FV_PY_STDIN"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/fv-bin:$PATH" fv_apply_password "SuperSecretPass99"
) >/dev/null 2>&1
assert_file_contains "$FV_RUNUSER_LOG" "-u vpsm-fv -- env -i" "fv_apply_password runs Python unprivileged via runuser"
assert_file_not_contains "$FV_RUNUSER_LOG" "SuperSecretPass99" "fv_apply_password never passes password in command arguments"
assert_eq "SuperSecretPass99" "$(cat "$FV_PY_STDIN")" "fv_apply_password delivers password over stdin"
assert_eq "SuperSecretPass99" "$(fv_get_password)" "fv_apply_password updates database on success"
rm -rf "$FV_DIR" "$FV_HOME"

dce_warn_out=$(fv_set_dce_credentials_cmd "arg-key-123456" "arg-secret-123456" 2>&1 >/dev/null)
[[ $dce_warn_out == *"process lists and shell history"* ]] &&
    ok_test "fv_set_dce_credentials_cmd warns when credentials are passed as CLI args" ||
    fail_test "fv_set_dce_credentials_cmd warns when credentials are passed as CLI args"
dce_stdin_warn=$(printf 'stdin-key-123456\nstdin-sec-123456\n' | fv_set_dce_credentials_cmd - 2>&1 >/dev/null)
[[ $dce_stdin_warn != *"process lists and shell history"* ]] &&
    ok_test "fv_set_dce_credentials_cmd reads credentials cleanly via '-' stdin" ||
    fail_test "fv_set_dce_credentials_cmd reads credentials cleanly via '-' stdin"
assert_eq "stdin-key-123456" "$(fv_get_dce_api_key)" "fv_set_dce_credentials_cmd '-' stores API key"
assert_eq "stdin-sec-123456" "$(fv_get_dce_secret)" "fv_set_dce_credentials_cmd '-' stores secret"
fv_set_dce_credentials_cmd clear >/dev/null 2>&1

pwd_stdin_warn=$(printf 'PassViaStdin123\n' | fv_set_password_cmd - 2>&1 >/dev/null)
[[ $pwd_stdin_warn != *"process lists and shell history"* ]] &&
    ok_test "fv_set_password_cmd reads password cleanly via '-' stdin" ||
    fail_test "fv_set_password_cmd reads password cleanly via '-' stdin"
assert_eq "PassViaStdin123" "$(fv_get_password)" "fv_set_password_cmd '-' stores password"
db_write '.settings.futures_view.password = ""'

# 14. Regression tests for unit rendering, upgrade isolation, symlink/TOCTOU, secret argv, and stream cap
# 14a. Caddy /api/* skips sub.log and vpsm-extra-sub.service disables start-limit-hit
db_write '.settings.futures_view.enabled = true'
caddy_gen
assert_file_contains "$CADDYFILE" "log_skip" "Caddyfile includes log_skip directives"
awk '/handle \/api\/\*/,/}/' "$CADDYFILE" | grep -qF "log_skip" &&
    ok_test "Caddyfile /api/* handle explicitly skips subscription log" ||
    fail_test "Caddyfile /api/* handle explicitly skips subscription log"
assert_file_contains "$PROJECT/systemd/vpsm-extra-sub.service" "StartLimitIntervalSec=0" \
    "vpsm-extra-sub.service sets StartLimitIntervalSec=0 to prevent burst start-limit-hit"
db_write '.settings.futures_view.enabled = false'
caddy_gen

# 14b. fv_render_unit includes HOME and root-owned EnvironmentFile, leaving no placeholders
fv_rendered=$(fv_render_unit)
[[ $fv_rendered == *"EnvironmentFile=-$FV_ENV_FILE"* &&
    $fv_rendered == *"Environment=HOME=$FV_HOME"* &&
    $fv_rendered == *"ReadWritePaths=$FV_DIR -$FV_HOME"* &&
    $fv_rendered != *"@"* ]] &&
    ok_test "fv_render_unit renders HOME, root-owned EnvironmentFile, and zero placeholders" ||
    fail_test "fv_render_unit renders HOME, root-owned EnvironmentFile, and zero placeholders"

# 14c. install_units rejects empty or placeholder-leaking unit output without clobbering existing file
mkdir -p "$TMP/unit-bin" "$TMP/unit-dir"
cat >"$TMP/unit-bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$UNIT_SYSCTL_LOG"
case ${1:-} in
    is-active)
        printf '%s\n' "${UNIT_SVC_STATE:-inactive}"
        [[ ${UNIT_SVC_STATE:-inactive} == active ]] && exit 0 || exit 3
        ;;
    *) exit 0 ;;
esac
EOF
cat >"$TMP/unit-bin/groupadd" <<'EOF'
#!/usr/bin/env bash
printf 'groupadd %s\n' "$*" >>"$UNIT_USER_LOG"
exit 0
EOF
cat >"$TMP/unit-bin/useradd" <<'EOF'
#!/usr/bin/env bash
printf 'useradd %s\n' "$*" >>"$UNIT_USER_LOG"
exit 0
EOF
cat >"$TMP/unit-bin/getent" <<'EOF'
#!/usr/bin/env bash
[[ ${UNIT_GETENT_MISSING:-0} == 1 ]] && exit 2
exit 0
EOF
cat >"$TMP/unit-bin/chown" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 755 "$TMP/unit-bin/"*
export UNIT_SYSCTL_LOG="$TMP/unit-sysctl.log"
export UNIT_USER_LOG="$TMP/unit-user.log"
: >"$UNIT_SYSCTL_LOG"
: >"$UNIT_USER_LOG"
printf 'KEEP-VALID-UNIT\n' >"$TMP/unit-dir/vpsm-futures-view.service"
if (
    unset VPSM_NO_SERVICE
    export VPSM_SYSTEMD_DIR="$TMP/unit-dir"
    PATH="$TMP/unit-bin:$PATH"
    fv_render_unit() { printf 'User=@FV_USER@\n'; }
    install_units
) >/dev/null 2>&1; then
    fail_test "install_units rejects rendered unit containing unexpanded @FV_USER@"
else
    ok_test "install_units rejects rendered unit containing unexpanded @FV_USER@"
fi
assert_eq "KEEP-VALID-UNIT" "$(cat "$TMP/unit-dir/vpsm-futures-view.service")" \
    "rejected unit render preserves existing unit file"
if (
    unset VPSM_NO_SERVICE
    export VPSM_SYSTEMD_DIR="$TMP/unit-dir"
    PATH="$TMP/unit-bin:$PATH"
    fv_render_unit() { return 1; }
    install_units
) >/dev/null 2>&1; then
    fail_test "install_units rejects failed/empty fv_render_unit"
else
    ok_test "install_units rejects failed/empty fv_render_unit"
fi
assert_eq "KEEP-VALID-UNIT" "$(cat "$TMP/unit-dir/vpsm-futures-view.service")" \
    "failed fv_render_unit never writes an empty unit file"

# 14d. fv_ensure_user creates both system group and user explicitly
: >"$UNIT_USER_LOG"
(
    unset VPSM_NO_SERVICE
    UNIT_GETENT_MISSING=1 PATH="$TMP/unit-bin:$PATH" fv_ensure_user
) >/dev/null 2>&1
assert_file_contains "$UNIT_USER_LOG" "groupadd --system vpsm-fv" "fv_ensure_user creates system group vpsm-fv"
assert_file_contains "$UNIT_USER_LOG" "useradd --system --gid vpsm-fv" "fv_ensure_user creates user with explicit primary group"

# 14e. restart_changed_units restarts activating/failed services but skips inactive ones
db_write '.settings.futures_view.enabled = true'
: >"$UNIT_SYSCTL_LOG"
(
    unset VPSM_NO_SERVICE
    UNITS_CHANGED=" vpsm-futures-view.service"
    UNIT_SVC_STATE=activating PATH="$TMP/unit-bin:$PATH" restart_changed_units
) >/dev/null 2>&1
assert_file_contains "$UNIT_SYSCTL_LOG" "restart vpsm-futures-view" \
    "restart_changed_units restarts crash-looping (activating) FuturesView service"
: >"$UNIT_SYSCTL_LOG"
(
    unset VPSM_NO_SERVICE
    UNITS_CHANGED=" vpsm-futures-view.service"
    UNIT_SVC_STATE=failed PATH="$TMP/unit-bin:$PATH" restart_changed_units
) >/dev/null 2>&1
assert_file_contains "$UNIT_SYSCTL_LOG" "restart vpsm-futures-view" \
    "restart_changed_units restarts failed FuturesView service"
: >"$UNIT_SYSCTL_LOG"
(
    unset VPSM_NO_SERVICE
    UNITS_CHANGED=" vpsm-futures-view.service"
    UNIT_SVC_STATE=inactive PATH="$TMP/unit-bin:$PATH" restart_changed_units
) >/dev/null 2>&1
assert_file_not_contains "$UNIT_SYSCTL_LOG" "restart vpsm-futures-view" \
    "restart_changed_units does not start intentionally stopped (inactive) service"
db_write '.settings.futures_view.enabled = false'

# 14f. update_sh uses newly installed scripts for unit rendering (not stale in-memory fv_render_unit)
mkdir -p "$TMP/upd2-root/sh" "$TMP/upd2-pkg/vpsm-new" "$TMP/upd2-systemd"
cp "$PROJECT/vpsm.sh" "$TMP/upd2-root/sh/"
cp -r "$PROJECT/src" "$PROJECT/templates" "$PROJECT/systemd" "$TMP/upd2-root/sh/"
cp "$PROJECT/vpsm.sh" "$PROJECT/install.sh" "$TMP/upd2-pkg/vpsm-new/"
cp -r "$PROJECT/src" "$PROJECT/templates" "$PROJECT/systemd" "$TMP/upd2-pkg/vpsm-new/"
printf 'owner/repo main\n' >"$TMP/upd2-root/repo"
jq -n '{settings:{domain:"upd2.example.com",port:443,private_key:"priv",public_key:"pub",short_ids:["abcd1234"],reset_day:1,last_reset:"2026-01",expire:"",extra_subs:[],futures_view:{enabled:true,port:8888,cpu_limit:60,password:"",dce_api_key:"",dce_secret:""}},users:[]}' >"$TMP/upd2-root/users.json"
tar -czf "$TMP/upd2.tgz" -C "$TMP/upd2-pkg" vpsm-new
: >"$UNIT_SYSCTL_LOG"
(
    unset VPSM_NO_SERVICE
    export VPSM_ROOT="$TMP/upd2-root"
    export VPSM_SYSTEMD_DIR="$TMP/upd2-systemd"
    export PATH="$TMP/unit-bin:$PATH"
    # shellcheck disable=SC1091
    . "$TMP/upd2-root/sh/src/core.sh"
    for _l in xray traffic extra_sub sub caddy user firewall security manage futures_view check; do
        # shellcheck disable=SC1090
        . "$SH_DIR/src/$_l.sh"
    done
    # Simulate an older in-memory fv_render_unit that does NOT know about @FV_USER@
    fv_render_unit() { sed -e "s#@ROOT@#$ROOT#g" -e "s#@PORT@#8888#g" "$SH_DIR/systemd/vpsm-futures-view.service"; }
    dl() { cp "$TMP/upd2.tgz" "$2"; }
    UNIT_SVC_STATE=activating update_sh
) >/dev/null 2>&1
assert_file_contains "$TMP/upd2-systemd/vpsm-futures-view.service" "User=vpsm-fv" \
    "update_sh renders vpsm-futures-view.service using new scripts instead of stale in-memory functions"
assert_file_not_contains "$TMP/upd2-systemd/vpsm-futures-view.service" "@FV_USER@" \
    "update_sh leaves no unexpanded @FV_USER@ placeholder in installed unit"
assert_file_contains "$UNIT_SYSCTL_LOG" "restart vpsm-futures-view" \
    "update_sh restarts updated FuturesView unit even from activating state"

# 14g. fv_sync_static_assets blocks parent symlink traversal and runs reader as vpsm-fv
mkdir -p "$TMP/evil-target/static" "$FV_DIR" "$WWW_DIR"
printf 'top-secret\n' >"$TMP/evil-target/static/secret.txt"
printf 'keep-me\n' >"$WWW_DIR/index.html"
ln -s "$TMP/evil-target" "$FV_DIR/web"
fv_sync_static_assets >/dev/null 2>&1
[[ ! -e $WWW_DIR/secret.txt && $(cat "$WWW_DIR/index.html") == "keep-me" ]] &&
    ok_test "fv_sync_static_assets rejects symlinked parent FV_DIR/web without leaking or wiping WWW_DIR" ||
    fail_test "fv_sync_static_assets rejects symlinked parent FV_DIR/web without leaking or wiping WWW_DIR"
rm -rf "$FV_DIR"
mkdir -p "$FV_DIR/web/static/assets"
printf '<!doctype html>\n' >"$FV_DIR/web/static/index.html"
printf 'console.log(1);\n' >"$FV_DIR/web/static/assets/app.js"
ln -sf "$DB" "$FV_DIR/web/static/assets/leak.json"
: >"$FV_RUNUSER_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/fv-bin:$PATH" fv_sync_static_assets
) >/dev/null 2>&1
assert_file_contains "$FV_RUNUSER_LOG" "-u vpsm-fv -- env -i" \
    "fv_sync_static_assets reads static assets unprivileged via runuser"
[[ -f $WWW_DIR/index.html && -f $WWW_DIR/assets/app.js && ! -e $WWW_DIR/assets/leak.json ]] &&
    ok_test "fv_sync_static_assets copies nested regular files and drops nested symlinks" ||
    fail_test "fv_sync_static_assets copies nested regular files and drops nested symlinks"
rm -rf "$FV_DIR" "$FV_HOME"

# 14h. Legacy FV_DIR/.env migrates cleanly to root-owned FV_ENV_FILE
mkdir -p "$FV_DIR"
rm -f "$FV_ENV_FILE"
printf 'CUSTOM_OPT=hello\nDCE_API_KEY="old-key"\n' >"$FV_DIR/.env"
fv_set_dce_credentials_cmd "migrated-key-1234" "migrated-sec-5678" >/dev/null 2>&1
assert_file_contains "$FV_ENV_FILE" "CUSTOM_OPT=hello" "legacy FV_DIR/.env custom variables migrate to FV_ENV_FILE"
assert_file_contains "$FV_ENV_FILE" 'DCE_API_KEY="migrated-key-1234"' "migrated FV_ENV_FILE updates DCE credentials"
[[ ! -e $FV_DIR/.env ]] &&
    ok_test "legacy FV_DIR/.env is removed after migrating to FV_ENV_FILE" ||
    fail_test "legacy FV_DIR/.env is removed after migrating to FV_ENV_FILE"
fv_set_dce_credentials_cmd clear >/dev/null 2>&1
rm -f "$FV_ENV_FILE"
rm -rf "$FV_DIR"

# 14i. Sensitive secrets are passed to jq via env rather than CLI arguments
mkdir -p "$TMP/jq-spy-bin"
REAL_JQ=$(command -v jq)
cat >"$TMP/jq-spy-bin/jq" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"\$JQ_SPY_LOG"
exec "$REAL_JQ" "\$@"
EOF
chmod 755 "$TMP/jq-spy-bin/jq"
export JQ_SPY_LOG="$TMP/jq-spy.log"
: >"$JQ_SPY_LOG"
(
    PATH="$TMP/jq-spy-bin:$PATH"
    printf 'EnvOnlyKey9999\nEnvOnlySec8888\n' | fv_set_dce_credentials_cmd - >/dev/null 2>&1
    printf 'EnvOnlyPwd7777\n' | fv_set_password_cmd - >/dev/null 2>&1
)
assert_file_not_contains "$JQ_SPY_LOG" "EnvOnlyKey9999" "DCE API key is not exposed in jq CLI arguments"
assert_file_not_contains "$JQ_SPY_LOG" "EnvOnlySec8888" "DCE secret is not exposed in jq CLI arguments"
assert_file_not_contains "$JQ_SPY_LOG" "EnvOnlyPwd7777" "FuturesView password is not exposed in jq CLI arguments"
fv_set_dce_credentials_cmd clear >/dev/null 2>&1
db_write '.settings.futures_view.password = ""'

# 14j. extra_sub_fetch enforces kernel RLIMIT_FSIZE cap even when curl ignores --max-filesize
mkdir -p "$TMP/big-bin"
cat >"$TMP/big-bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do
    case $1 in
        -o) out=$2; shift 2 ;;
        *) shift ;;
    esac
done
head -c 16384 /dev/zero >"$out"
printf '200\t'
EOF
chmod 755 "$TMP/big-bin/curl"
if (
    EXTRA_MAX_BYTES=4096
    PATH="$TMP/big-bin:$PATH" extra_sub_fetch bigtest https://subscriptions.example/big.yaml
) >/dev/null 2>&1; then
    fail_test "extra_sub_fetch aborts oversized stream via RLIMIT_FSIZE"
else
    ok_test "extra_sub_fetch aborts oversized stream via RLIMIT_FSIZE"
fi

# 15. Performance hardening regression tests
# 15a. self_ips excludes Docker/VPN/private/temporary/tentative/deprecated addresses
mkdir -p "$TMP/ip-bin"
cat >"$TMP/ip-bin/ip" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
2: eth0    inet 203.0.113.10/24 brd 203.0.113.255 scope global eth0\       valid_lft forever preferred_lft forever
2: eth0    inet6 2001:db8::10/64 scope global dynamic mngtmpaddr \       valid_lft 86395sec preferred_lft 14395sec
2: eth0    inet6 2001:db8::99/64 scope global temporary dynamic \       valid_lft 86395sec preferred_lft 14395sec
2: eth0    inet6 2001:db8::98/64 scope global deprecated dynamic \       valid_lft 86395sec preferred_lft 0sec
2: eth0    inet6 2001:db8::97/64 scope global tentative dynamic \       valid_lft 86395sec preferred_lft 14395sec
3: docker0 inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\       valid_lft forever preferred_lft forever
4: br-abc1 inet 172.18.0.1/16 brd 172.18.255.255 scope global br-abc1\       valid_lft forever preferred_lft forever
5: tailscale0 inet 100.64.1.2/32 scope global tailscale0\       valid_lft forever preferred_lft forever
6: wg0     inet 10.20.0.1/24 scope global wg0\       valid_lft forever preferred_lft forever
6: wg0     inet6 fd00::1/64 scope global wg0\       valid_lft forever preferred_lft forever
7: clash0  inet 198.18.0.1/16 scope global clash0\       valid_lft forever preferred_lft forever
OUT
[[ -n ${IP_STUB_EXTRA_DOCKER:-} ]] &&
    echo '8: br-def2 inet 172.22.0.1/16 brd 172.22.255.255 scope global br-def2\       valid_lft forever preferred_lft forever'
[[ -n ${IP_STUB_EXTRA_PUBLIC:-} ]] &&
    echo '2: eth0    inet 198.51.100.20/24 brd 198.51.100.255 scope global eth0\       valid_lft forever preferred_lft forever'
exit 0
EOF
chmod 755 "$TMP/ip-bin/ip"
pub_ips=$(PATH="$TMP/ip-bin:$PATH" self_ips)
assert_eq '["2001:db8::10","203.0.113.10"]' "$(jq -c '.' <<<"$pub_ips")" \
    "self_ips keeps only stable public IPs and filters Docker/VPN/private/temporary addresses"
(
    PATH="$TMP/ip-bin:$PATH"
    xray_gen_config >/dev/null 2>&1
    IP_STUB_EXTRA_DOCKER=1 xray_gen_config >/dev/null 2>&1
    [[ -z $XRAY_CONF_CHANGED ]]
) && ok_test "Docker bridge IP churn does not alter Xray config" ||
    fail_test "Docker bridge IP churn does not alter Xray config"

# 15b. Xray DNS uses UDP-first + DoH fallback with explicit timeoutMs
assert_eq "1.1.1.1" "$(jq -r '.dns.servers[0].address' "$XRAY_CONF")" "Xray DNS prioritizes UDP 1.1.1.1"
assert_eq "1500" "$(jq -r '.dns.servers[0].timeoutMs' "$XRAY_CONF")" "Xray UDP DNS sets 1500ms timeout"
assert_eq "https+local://1.1.1.1/dns-query" "$(jq -r '.dns.servers[2].address' "$XRAY_CONF")" \
    "Xray DNS retains Cloudflare DoH fallback"
assert_eq "2500" "$(jq -r '.dns.servers[2].timeoutMs' "$XRAY_CONF")" "Xray DoH fallback sets 2500ms timeout"
assert_eq "localhost" "$(jq -r '.dns.servers[4]' "$XRAY_CONF")" "Xray DNS keeps localhost as final fallback"

# 15c. Hot user removal (xray api rmu) avoids Xray restart, falls back on API error or non-client diff
mkdir -p "$BIN_DIR" "$TMP/hot-bin"
cat >"$XRAY_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$XRAY_API_LOG"
case "$1 $2" in
    "run -test") exit 0 ;;
    "api adu")
        [[ ${XRAY_ADU_FAIL:-0} == 1 ]] && exit 1
        echo "Added 1 user"
        exit 0
        ;;
    "api rmu")
        [[ ${XRAY_RMU_FAIL:-0} == 1 ]] && exit 1
        echo "Removed 1 user"
        exit 0
        ;;
    "api statsquery")
        echo '{"stat":[]}'
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$XRAY_BIN"
cat >"$TMP/hot-bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$HOT_SYSTEMCTL_LOG"
case ${1:-} in
    is-active) exit 0 ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$TMP/hot-bin/systemctl"
export XRAY_API_LOG="$TMP/xray-api.log"
export HOT_SYSTEMCTL_LOG="$TMP/hot-systemctl.log"
: >"$XRAY_API_LOG"
: >"$HOT_SYSTEMCTL_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/ip-bin:$TMP/hot-bin:$PATH"
    caddy_reload() { return 0; }
    xray_gen_config >/dev/null 2>&1
    : >"$XRAY_API_LOG"
    : >"$HOT_SYSTEMCTL_LOG"
    user_disable bob >/dev/null 2>&1
)
assert_file_contains "$XRAY_API_LOG" "api rmu -s 127.0.0.1:10085 -tag vless-reality -- bob" \
    "disabling a user invokes xray api rmu for hot removal"
assert_file_not_contains "$HOT_SYSTEMCTL_LOG" "restart vpsm-xray" \
    "hot user removal does not restart Xray or drop other users"
assert_file_not_contains "$XRAY_CONF" '"email": "bob"' "hot user removal updates config.json on disk"

: >"$XRAY_API_LOG"
: >"$HOT_SYSTEMCTL_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/ip-bin:$TMP/hot-bin:$PATH"
    caddy_reload() { return 0; }
    user_enable bob >/dev/null 2>&1
)
assert_file_contains "$XRAY_API_LOG" "api adu -s 127.0.0.1:10085" \
    "re-enabling a user invokes xray api adu"
assert_file_not_contains "$HOT_SYSTEMCTL_LOG" "restart vpsm-xray" \
    "re-enabling a user via api adu does not restart Xray"

: >"$HOT_SYSTEMCTL_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/ip-bin:$TMP/hot-bin:$PATH"
    caddy_reload() { return 0; }
    XRAY_RMU_FAIL=1 user_disable bob >/dev/null 2>&1
)
assert_file_contains "$HOT_SYSTEMCTL_LOG" "restart vpsm-xray" \
    "failed xray api rmu falls back to restarting Xray"

: >"$HOT_SYSTEMCTL_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/ip-bin:$TMP/hot-bin:$PATH"
    caddy_reload() { return 0; }
    IP_STUB_EXTRA_PUBLIC=1 user_enable bob >/dev/null 2>&1
)
assert_file_contains "$HOT_SYSTEMCTL_LOG" "restart vpsm-xray" \
    "simultaneous non-client config change and user add forces Xray restart"
rm -f "$XRAY_BIN"
xray_gen_config >/dev/null 2>&1

# 15d. fw_tune_conntrack scales by RAM and fw_ssh_live_ports ignores ssh -R / X11 ports
mkdir -p "$TMP/sysctl-bin"
cat >"$TMP/sysctl-bin/sysctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SYSCTL_STUB_LOG"
case "${1:-} ${2:-}" in
    "-n net.netfilter.nf_conntrack_max") echo 32768; exit 0 ;;
    "-n net.ipv4.tcp_congestion_control") printf '%s\n' "${STUB_TCP_CC:-cubic}"; exit 0 ;;
    "-n net.ipv4.tcp_available_congestion_control") printf '%s\n' "${STUB_TCP_AVAIL:-cubic reno bbr}"; exit 0 ;;
    "-p "*) exit "${STUB_SYSCTL_P_RC:-0}" ;;
    *) exit 0 ;;
esac
EOF
cat >"$TMP/sysctl-bin/modprobe" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 755 "$TMP/sysctl-bin/"*
export SYSCTL_STUB_LOG="$TMP/sysctl-stub.log"
: >"$SYSCTL_STUB_LOG"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/sysctl-bin:$PATH" VPSM_MEM_MIB=512 fw_tune_conntrack
)
assert_file_contains "$VPSM_FW_SYSCTL" "net.netfilter.nf_conntrack_max = 65536" \
    "fw_tune_conntrack sets 65536 max entries on 512 MiB VPS"
assert_file_contains "$VPSM_FW_SYSCTL" "net.netfilter.nf_conntrack_tcp_timeout_established = 7200" \
    "fw_tune_conntrack shortens established timeout from 5d to 2h"
assert_file_contains "$VPSM_FW_MODLOAD" "nf_conntrack" \
    "fw_tune_conntrack persists nf_conntrack module autoload for boot"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/sysctl-bin:$PATH" VPSM_MEM_MIB=2048 fw_tune_conntrack
)
assert_file_contains "$VPSM_FW_SYSCTL" "net.netfilter.nf_conntrack_max = 262144" \
    "fw_tune_conntrack scales max entries to 262144 on 2 GiB+ VPS"
(
    unset VPSM_NO_SERVICE
    fw_untune_conntrack
)
[[ ! -e $VPSM_FW_SYSCTL && ! -e $VPSM_FW_MODLOAD ]] &&
    ok_test "fw_untune_conntrack removes conntrack sysctl and modules-load files" ||
    fail_test "fw_untune_conntrack removes conntrack sysctl and modules-load files"

mkdir -p "$TMP/ssh-live-bin"
cat >"$TMP/ssh-live-bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    "is-active --quiet ssh.socket" | "is-active --quiet sshd.socket")
        [[ ${STUB_SSH_SOCKET:-0} == 1 && $3 == ssh.socket ]] && exit 0 || exit 3 ;;
    "show -p Listen --value ssh.socket")
        echo "[::]:2222 (Stream)" ;;
    "is-active --quiet ssh.service")
        [[ ${STUB_SSH_SOCKET:-0} == 1 ]] && exit 3 || exit 0 ;;
    "show -p MainPID --value ssh.service")
        echo "512" ;;
    *) exit 3 ;;
esac
EOF
cat >"$TMP/ssh-live-bin/ss" <<'EOF'
#!/usr/bin/env bash
cat <<'OUT'
LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=512,fd=3))
LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=512,fd=4))
LISTEN 0 128 127.0.0.1:6010 0.0.0.0:* users:(("sshd",pid=9001,fd=9))
LISTEN 0 128 [::1]:6010 [::]:* users:(("sshd",pid=9001,fd=10))
LISTEN 0 128 127.0.0.1:9000 0.0.0.0:* users:(("sshd",pid=9001,fd=11))
LISTEN 0 128 0.0.0.0:9001 0.0.0.0:* users:(("sshd",pid=9001,fd=12))
OUT
EOF
chmod 755 "$TMP/ssh-live-bin/"*
live_svc_ports=$(unset VPSM_NO_SERVICE; unset SSH_CONNECTION; PATH="$TMP/ssh-live-bin:$PATH" fw_ssh_live_ports | tr '\n' ' ')
assert_eq "2222 " "$live_svc_ports" \
    "fw_ssh_live_ports keeps MainPID SSH port and ignores X11/ssh -R forwarding ports"
live_sock_ports=$(unset VPSM_NO_SERVICE; unset SSH_CONNECTION; STUB_SSH_SOCKET=1 PATH="$TMP/ssh-live-bin:$PATH" fw_ssh_live_ports | tr '\n' ' ')
assert_eq "2222 " "$live_sock_ports" \
    "fw_ssh_live_ports reads only socket ports when ssh.socket is active"

# 15e. enable_bbr tunes TCP buffers even when BBR is already active and supports --best-effort
rm -f "$VPSM_BBR_SYSCTL"
(
    unset VPSM_NO_SERVICE
    STUB_TCP_CC=bbr VPSM_MEM_MIB=512 PATH="$TMP/sysctl-bin:$PATH" enable_bbr >/dev/null 2>&1
)
assert_file_contains "$VPSM_BBR_SYSCTL" "net.core.default_qdisc = fq" \
    "enable_bbr writes fq qdisc even when bbr is already active"
assert_file_contains "$VPSM_BBR_SYSCTL" "net.ipv4.tcp_slow_start_after_idle = 0" \
    "enable_bbr disables tcp_slow_start_after_idle"
assert_file_contains "$VPSM_BBR_SYSCTL" "net.core.rmem_max = 8388608" \
    "enable_bbr uses 8 MiB TCP buffer cap on 512 MiB VPS"
(
    unset VPSM_NO_SERVICE
    STUB_TCP_CC=cubic VPSM_MEM_MIB=2048 PATH="$TMP/sysctl-bin:$PATH" enable_bbr >/dev/null 2>&1
)
assert_file_contains "$VPSM_BBR_SYSCTL" "net.core.rmem_max = 16777216" \
    "enable_bbr uses 16 MiB TCP buffer cap on >=1 GiB VPS"
if (
    unset VPSM_NO_SERVICE
    STUB_TCP_CC=cubic STUB_TCP_AVAIL="cubic reno" PATH="$TMP/sysctl-bin:$PATH" enable_bbr --best-effort >/dev/null 2>&1
); then
    fail_test "enable_bbr --best-effort returns non-zero when kernel lacks BBR"
else
    ok_test "enable_bbr --best-effort returns non-zero when kernel lacks BBR"
fi

# 15f. Adaptive GOMEMLIMIT, OOMScoreAdjust, FuturesView memory limits, and swap swappiness
assert_eq "128MiB" "$(VPSM_MEM_MIB=480 xray_mem_limit)" "xray_mem_limit floors at 128MiB on 512MB VPS"
assert_eq "256MiB" "$(VPSM_MEM_MIB=970 xray_mem_limit)" "xray_mem_limit renders 256MiB on real 1GB VPS"
assert_eq "512MiB" "$(VPSM_MEM_MIB=1960 xray_mem_limit)" "xray_mem_limit renders 512MiB on real 2GB VPS"
assert_eq "1024MiB" "$(VPSM_MEM_MIB=8192 xray_mem_limit)" "xray_mem_limit caps at 1024MiB on large VPS"

mkdir -p "$TMP/mem-unit-dir"
(
    unset VPSM_NO_SERVICE
    export VPSM_SYSTEMD_DIR="$TMP/mem-unit-dir"
    export VPSM_MEM_MIB=1024
    PATH="$TMP/unit-bin:$PATH" install_units
) >/dev/null 2>&1
assert_file_contains "$TMP/mem-unit-dir/vpsm-xray.service" "Environment=GOMEMLIMIT=256MiB" \
    "install_units expands @XRAY_MEM_LIMIT@ dynamically in vpsm-xray.service"
assert_file_contains "$TMP/mem-unit-dir/vpsm-xray.service" "OOMScoreAdjust=-500" \
    "vpsm-xray.service protects Xray from OOM killer"
assert_file_not_contains "$TMP/mem-unit-dir/vpsm-xray.service" "@" \
    "vpsm-xray.service leaves no unexpanded placeholders"
assert_file_contains "$TMP/mem-unit-dir/vpsm-caddy.service" "OOMScoreAdjust=-200" \
    "vpsm-caddy.service sets OOM protection"
assert_file_contains "$TMP/mem-unit-dir/vpsm-extra-sub.service" "ConditionPathExists=$ROOT/.has_extra_subs" \
    "vpsm-extra-sub.service gates execution on .has_extra_subs marker"
assert_file_contains "$TMP/mem-unit-dir/vpsm-extra-sub.service" "CPUQuota=25%" \
    "vpsm-extra-sub.service caps CPU usage"

fv_set_cpu_limit_cmd off >/dev/null 2>&1
fv_rendered_off=$(VPSM_MEM_MIB=512 fv_render_unit)
[[ $fv_rendered_off != *"CPUQuota="* && $fv_rendered_off == *"Nice=15"* &&
    $fv_rendered_off == *"OOMScoreAdjust=500"* &&
    $fv_rendered_off == *"MemoryHigh=192M"* && $fv_rendered_off == *"MemoryMax=256M"* &&
    $fv_rendered_off != *"@"* ]] &&
    ok_test "FuturesView keeps Nice=15, OOMScoreAdjust=500, and 512MB MemoryHigh/Max even when CPUQuota is off" ||
    fail_test "FuturesView keeps Nice=15, OOMScoreAdjust=500, and 512MB MemoryHigh/Max even when CPUQuota is off"
fv_rendered_2g=$(VPSM_MEM_MIB=2048 fv_render_unit)
[[ $fv_rendered_2g == *"MemoryHigh=512M"* && $fv_rendered_2g == *"MemoryMax=768M"* ]] &&
    ok_test "FuturesView scales MemoryHigh/Max on 2GB+ VPS" ||
    fail_test "FuturesView scales MemoryHigh/Max on 2GB+ VPS"
fv_set_cpu_limit_cmd 60 >/dev/null 2>&1

(
    unset VPSM_NO_SERVICE
    PATH="$TMP/sysctl-bin:$PATH" swap_set 1M >/dev/null 2>&1
)
assert_file_contains "$VPSM_SWAP_SYSCTL" "vm.swappiness = 10" \
    "swap_set configures vm.swappiness = 10"
(
    unset VPSM_NO_SERVICE
    PATH="$TMP/sysctl-bin:$PATH" swap_off >/dev/null 2>&1
)
[[ ! -e $VPSM_SWAP_SYSCTL ]] &&
    ok_test "swap_off removes managed swappiness sysctl config" ||
    fail_test "swap_off removes managed swappiness sysctl config"

# 15g. External subscription marker lifecycle and vpsm.sh extra-refresh fast-path
[[ ! -e $EXTRA_HAS_MARKER ]] &&
    ok_test ".has_extra_subs marker is absent when no external subscriptions exist" ||
    fail_test ".has_extra_subs marker is absent when no external subscriptions exist"
export FIXTURE="$PROJECT/tests/fixtures/valid.yaml"
extra_sub_attach markerdemo https://subscriptions.example/clash.yaml '^Tokyo$' >/dev/null 2>&1
[[ -f $EXTRA_HAS_MARKER ]] &&
    ok_test "extra_sub_attach creates .has_extra_subs marker" ||
    fail_test "extra_sub_attach creates .has_extra_subs marker"
touch "$EXTRA_REFRESH_STAMP"
: >"$JQ_SPY_LOG"
PATH="$TMP/jq-spy-bin:$PATH" bash "$PROJECT/vpsm.sh" extra-refresh >/dev/null 2>&1
[[ ! -s $JQ_SPY_LOG ]] &&
    ok_test "vpsm.sh extra-refresh exits via fast-path during cooldown without invoking jq" ||
    fail_test "vpsm.sh extra-refresh exits via fast-path during cooldown without invoking jq"
extra_sub_detach markerdemo >/dev/null 2>&1
[[ ! -e $EXTRA_HAS_MARKER ]] &&
    ok_test "extra_sub_detach removes .has_extra_subs marker when last subscription is removed" ||
    fail_test "extra_sub_detach removes .has_extra_subs marker when last subscription is removed"

printf '\n%d tests passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
