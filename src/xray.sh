#!/usr/bin/env bash
# vpsm - Xray config generation and runtime user management

xray_version() {
    local v
    v=$("$XRAY_BIN" version 2>/dev/null | awk 'NR == 1 {print $2}')
    [[ -n $v ]] || v=$(cat "$BIN_DIR/xray.version" 2>/dev/null)
    printf '%s\n' "${v#v}"
}

# Xray v26.9.9+ (the check arrived in the withdrawn v26.9.8) treats a REALITY
# ClientHello without an X25519MLKEM768 key share as a probe and forwards it to
# the fallback target, which clients see as a timeout. Older releases break on
# the post-quantum share instead.
xray_mlkem_ok() {
    local v major minor patch
    v=$(xray_version)
    [[ $v =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]] || return 0
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    patch=${BASH_REMATCH[3]}
    ((major > 26)) && return 0
    ((major == 26 && minor > 9)) && return 0
    ((major == 26 && minor == 9 && patch >= 8)) && return 0
    return 1
}

filter_public_ips() {
    awk '
        /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
            split($0, o, ".")
            if (o[1] == 0 || o[1] == 10 || o[1] == 127 || (o[1] == 169 && o[2] == 254) ||
                (o[1] == 172 && o[2] >= 16 && o[2] <= 31) || (o[1] == 192 && o[2] == 168) ||
                (o[1] == 100 && o[2] >= 64 && o[2] <= 127) ||
                (o[1] == 198 && (o[2] == 18 || o[2] == 19))) next
            print
            next
        }
        /:/ {
            a = tolower($0)
            if (a == "::1" || a ~ /^::ffff:/ || a ~ /^fe[89ab]/ || a ~ /^f[cd]/) next
            print a
        }' | sort -u
}

self_ips() {
    { ip -o addr show scope global 2>/dev/null || true; } |
        awk '!/ (temporary|tentative|deprecated)/ {sub(/\/.*/, "", $4); print $4}' |
        filter_public_ips | jq -Rnc '[inputs]'
}

xray_gen_config() {
    local tmp errf strip_filter
    XRAY_CONF_CHANGED=""
    XRAY_NON_CLIENT_CHANGED=""
    tmp=$(mktemp "$ROOT/.cfg.XXXXXX.json") || err "Failed to create temporary file"
    if ! jq --argjson apiport "$API_PORT" --arg tag "$INBOUND_TAG" --arg dest "127.0.0.1:$CADDY_PORT" \
        --argjson selfips "$(self_ips)" '
        .settings as $s | {
          log: {loglevel: "warning", access: "none"},
          stats: {},
          api: {tag: "api", services: ["StatsService", "HandlerService"]},
          policy: {levels: {"0": {statsUserUplink: true, statsUserDownlink: true}}},
          inbounds: [
            {tag: "api", listen: "127.0.0.1", port: $apiport, protocol: "dokodemo-door",
             settings: {address: "127.0.0.1"}},
            {tag: $tag, port: $s.port, protocol: "vless",
             settings: {
               clients: [.users[] | select(.enabled)
                         | {id: .uuid, email: .name, flow: "xtls-rprx-vision", level: 0}],
               decryption: "none"},
             streamSettings: {
               network: "tcp", security: "reality",
               realitySettings: {
                 show: false, dest: $dest, xver: 0,
                 serverNames: [$s.domain], privateKey: $s.private_key, shortIds: $s.short_ids,
                 minClientVer: "1.8.2"}},
             sniffing: {enabled: true, destOverride: ["http", "tls"], routeOnly: true}}
          ],
          dns: {
            servers: [
              {address: "1.1.1.1", timeoutMs: 1500},
              {address: "8.8.8.8", timeoutMs: 1500},
              {address: "https+local://1.1.1.1/dns-query", timeoutMs: 2500},
              {address: "https+local://8.8.8.8/dns-query", timeoutMs: 2500},
              "localhost"
            ],
            queryStrategy: "UseIPv4"
          },
          outbounds: [
            {tag: "direct", protocol: "freedom",
             streamSettings: {sockopt: {domainStrategy: "ForceIPv4"}}},
            {tag: "block", protocol: "blackhole"}
          ],
          routing: {domainStrategy: "IPIfNonMatch", rules: [
            {type: "field", inboundTag: ["api"], outboundTag: "api"},
            {type: "field", inboundTag: [$tag], port: "\($apiport)", outboundTag: "block"},
            {type: "field", protocol: ["bittorrent"], outboundTag: "block"},
            {type: "field", port: "25", outboundTag: "block"},
            {type: "field", network: "udp", port: "443", outboundTag: "block"},
            {type: "field", ip: (["geoip:private", "geoip:cn"] + $selfips), outboundTag: "block"}
          ]}
        }' "$DB" >"$tmp"; then
        rm -f "$tmp"
        err "Failed to generate Xray config"
    fi
    if cmp -s "$tmp" "$XRAY_CONF"; then
        rm -f "$tmp"
        return 0
    fi
    if [[ -x $XRAY_BIN ]]; then
        errf="$tmp.err"
        if ! "$XRAY_BIN" run -test -config "$tmp" >"$errf" 2>&1; then
            cat "$errf" >&2
            rm -f "$tmp" "$errf"
            err "Xray config validation failed, not applied"
        fi
        rm -f "$errf"
    else
        warn "$XRAY_BIN not found, skipping config validation"
    fi
    strip_filter='(.inbounds[] | select(.tag == $tag) | .settings.clients) = []'
    if [[ ! -f $XRAY_CONF ]] || ! cmp -s \
        <(jq -S --arg tag "$INBOUND_TAG" "$strip_filter" "$XRAY_CONF" 2>/dev/null) \
        <(jq -S --arg tag "$INBOUND_TAG" "$strip_filter" "$tmp" 2>/dev/null); then
        XRAY_NON_CLIENT_CHANGED=1
    fi
    chmod 600 "$tmp"
    mv -f "$tmp" "$XRAY_CONF"
    XRAY_CONF_CHANGED=1
    fix_perms
}

xray_active() { svc_active "$XRAY_SVC"; }

xray_adu() {
    local name=$1 uuid f out rc=0
    uuid=$(user_get "$name" '.uuid')
    f=$(mktemp "$ROOT/.adu.XXXXXX.json") || return 1
    jq -n --arg tag "$INBOUND_TAG" --argjson port "$(db_get '.settings.port')" \
        --arg id "$uuid" --arg email "$name" \
        '{inbounds:[{tag:$tag,port:$port,protocol:"vless",
          settings:{clients:[{id:$id,email:$email,flow:"xtls-rprx-vision",level:0}],decryption:"none"}}]}' >"$f"
    out=$(timeout 15 "$XRAY_BIN" api adu -s "$API_ADDR" "$f" 2>&1) || rc=$?
    rm -f "$f"
    ((rc == 0)) && [[ $out == *"Added 1 user"* ]]
}

xray_rmu() {
    local name=$1 out rc=0
    out=$(timeout 15 "$XRAY_BIN" api rmu -s "$API_ADDR" -tag "$INBOUND_TAG" -- "$name" 2>&1) || rc=$?
    ((rc == 0)) && [[ $out == *"Removed 1 user"* ]]
}

xray_restart() {
    local force="" skip="" a
    for a in "$@"; do
        case $a in
            force) force=1 ;;
            skip) skip=1 ;;
        esac
    done
    if xray_active && [[ -z $skip ]]; then
        if ! traffic_pull && ! traffic_pull; then
            warn "Failed to persist Xray traffic counters"
            [[ -n $force ]] || return 1
        fi
    fi
    svc restart "$XRAY_SVC"
}
