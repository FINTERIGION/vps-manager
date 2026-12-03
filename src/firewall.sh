#!/usr/bin/env bash
# vpsm - dedicated iptables inbound whitelist and Xray API guard

FW_CHAIN="VPSM-IN"
FW_DOCKER_CHAIN="VPSM-DOCKER"
FW_DOCKER_IN_CHAIN="VPSM-DOCKER-IN"
FW_OUT_CHAIN="VPSM-OUT"
FW_SVC="vpsm-firewall"
FW_STAMP="$ROOT/.fw_ports"
FW_SYSCTL_CONF=${VPSM_FW_SYSCTL:-/etc/sysctl.d/99-vpsm-conntrack.conf}
FW_MODLOAD_CONF=${VPSM_FW_MODLOAD:-/etc/modules-load.d/vpsm-conntrack.conf}

fw_enabled() { [[ $(db_get '.settings.firewall.enabled // false') == true ]]; }
fw_has_v6() { [[ -e /proc/net/if_inet6 ]]; }

fw_ensure_tools() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    cmd_exists iptables && cmd_exists iptables-restore && return 0
    msg "Installing iptables ..."
    if cmd_exists apt-get; then
        apt-get update -y >/dev/null 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get install -y iptables >/dev/null
    elif cmd_exists dnf; then
        dnf install -y iptables >/dev/null
    elif cmd_exists yum; then
        yum install -y iptables >/dev/null
    fi
    cmd_exists iptables && cmd_exists iptables-restore || err "iptables is not available, please install it manually"
}

fw_parse_spec() {
    local s=${1,,} a b="" proto
    [[ $s =~ ^([0-9]{1,5})(-([0-9]{1,5}))?(/(tcp|udp))?$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]}))
    [[ -n ${BASH_REMATCH[3]} ]] && b=$((10#${BASH_REMATCH[3]}))
    proto=${BASH_REMATCH[5]:-tcp}
    valid_port "$a" || return 1
    if [[ -n $b ]]; then
        valid_port "$b" && ((a < b)) || return 1
        echo "$a-$b/$proto"
    else
        echo "$a/$proto"
    fi
}

fw_sshd_ports() {
    local ports ssh_root=${VPSM_SSH_DIR:-/etc/ssh}
    if cmd_exists sshd; then
        ports=$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}')
    fi
    if [[ -z $ports ]]; then
        ports=$(cat "$ssh_root/sshd_config" "$ssh_root"/sshd_config.d/*.conf 2>/dev/null |
            awk 'tolower($1) == "port" && $2 ~ /^[0-9]+$/ {print $2}')
    fi
    echo "${ports:-22}" | sort -un
}

fw_ssh_live_ports() {
    local u sock_ports="" main_pid="" pid
    {
        [[ -n ${SSH_CONNECTION:-} ]] && awk '{print $4}' <<<"$SSH_CONNECTION"
        if [[ -z ${VPSM_NO_SERVICE:-} ]]; then
            for u in ssh.socket sshd.socket; do
                if systemctl is-active --quiet "$u" 2>/dev/null; then
                    sock_ports+=$(systemctl show -p Listen --value "$u" 2>/dev/null | sed -nE 's/.*:([0-9]+) \(Stream\).*/\1/p')$'\n'
                fi
            done
            if [[ -n ${sock_ports//$'\n'/} ]]; then
                printf '%s' "$sock_ports"
            elif cmd_exists ss; then
                for u in ssh.service sshd.service; do
                    if systemctl is-active --quiet "$u" 2>/dev/null; then
                        pid=$(systemctl show -p MainPID --value "$u" 2>/dev/null || true)
                        if is_uint "$pid" && ((pid > 1)); then
                            main_pid=$pid
                            break
                        fi
                    fi
                done
                ss -ltnpH 2>/dev/null | awk -v mpid="$main_pid" '
                    $4 ~ /^(127\.|\[::1\]:|::1:)/ { next }
                    mpid != "" {
                        if (index($0, "pid=" mpid ",") > 0 || index($0, "pid=" mpid ")") > 0) {
                            n = split($4, a, ":"); print a[n]
                        }
                        next
                    }
                    /users:\(\("sshd"/ { n = split($4, a, ":"); print a[n] }
                '
            fi
        fi
    } | awk '/^[0-9]+$/' | sort -un
}

fw_ssh_ports() {
    {
        fw_sshd_ports
        fw_ssh_live_ports
    } | sort -un
}

fw_allowed() {
    local p
    {
        for p in $(fw_ssh_ports); do printf '%s/tcp\tSSH\n' "$p"; done
        printf '80/tcp\tCaddy certificate issuance (ACME HTTP-01)\n'
        printf '%s/tcp\tXray (VLESS Reality) / subscriptions\n' "$(db_get '.settings.port')"
        db_get '.settings.firewall.allow // [] | .[] | "\(.)\tcustom"'
    } | awk -F'\t' '!seen[$1]++'
}

fw_rules() {
    local v=$1 spec
    echo "*filter"
    echo ":$FW_CHAIN - [0:0]"
    if [[ $v == 4 ]]; then
        echo "-A $FW_CHAIN -i lo -d 127.0.0.0/8 -j ACCEPT"
    else
        echo "-A $FW_CHAIN -i lo -d ::1/128 -j ACCEPT"
    fi
    if [[ $v == 4 ]]; then
        echo "-A $FW_CHAIN -p icmp -j ACCEPT"
    else
        echo "-A $FW_CHAIN -p ipv6-icmp -j ACCEPT"
    fi
    echo "-A $FW_CHAIN -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    echo "-A $FW_CHAIN -m conntrack --ctstate INVALID -j DROP"
    [[ $v == 4 ]] && echo "-A $FW_CHAIN -p udp --sport 67 --dport 68 -j ACCEPT"
    [[ $v == 6 ]] && echo "-A $FW_CHAIN -s fe80::/10 -p udp --sport 547 --dport 546 -j ACCEPT"
    while read -r spec; do
        echo "-A $FW_CHAIN -p ${spec#*/} --dport $(tr - : <<<"${spec%/*}") -j ACCEPT"
    done < <(fw_allowed | cut -f1)
    echo "-A $FW_CHAIN -p tcp -j REJECT --reject-with tcp-reset"
    if [[ $v == 4 ]]; then
        echo "-A $FW_CHAIN -p udp -j REJECT --reject-with icmp-port-unreachable"
        echo "-A $FW_CHAIN -j REJECT --reject-with icmp-proto-unreachable"
    else
        echo "-A $FW_CHAIN -p udp -j REJECT --reject-with icmp6-port-unreachable"
        echo "-A $FW_CHAIN -j REJECT --reject-with icmp6-adm-prohibited"
    fi
    echo "COMMIT"
}

fw_docker_rules() {
    local spec proto dport
    echo "*filter"
    echo ":$FW_DOCKER_CHAIN - [0:0]"
    echo ":$FW_DOCKER_IN_CHAIN - [0:0]"
    echo "-A $FW_DOCKER_CHAIN -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
    echo "-A $FW_DOCKER_CHAIN -m conntrack --ctstate INVALID -j DROP"
    echo "-A $FW_DOCKER_CHAIN -i docker0 -j RETURN"
    echo "-A $FW_DOCKER_CHAIN -i br-+ -j RETURN"
    echo "-A $FW_DOCKER_CHAIN -o docker0 -j $FW_DOCKER_IN_CHAIN"
    echo "-A $FW_DOCKER_CHAIN -o br-+ -j $FW_DOCKER_IN_CHAIN"
    while read -r spec; do
        proto=${spec#*/}
        dport=$(tr - : <<<"${spec%/*}")
        echo "-A $FW_DOCKER_IN_CHAIN -p $proto -m conntrack --ctorigdstport $dport -j RETURN"
    done < <(fw_allowed | cut -f1)
    echo "-A $FW_DOCKER_IN_CHAIN -j DROP"
    echo "COMMIT"
}

fw_guard_rules() {
    echo "*filter"
    echo ":$FW_OUT_CHAIN - [0:0]"
    echo "-A $FW_OUT_CHAIN -o lo -p tcp --dport $API_PORT -m owner ! --uid-owner 0 -j REJECT --reject-with tcp-reset"
    echo "COMMIT"
}

fw_load() {
    local ipt=$1 chain=$2 hook=$3
    "$ipt-restore" --noflush || return 1
    "$ipt" -w -C "$hook" -j "$chain" 2>/dev/null || "$ipt" -w -I "$hook" 1 -j "$chain"
    return 0
}
fw_delete_chain() {
    local ipt=$1 chain=$2
    cmd_exists "$ipt" || return 0
    "$ipt" -w -F "$chain" 2>/dev/null || true
    "$ipt" -w -X "$chain" 2>/dev/null || true
    return 0
}
fw_unload() {
    local ipt=$1 chain=$2 hook=$3
    cmd_exists "$ipt" || return 0
    while "$ipt" -w -D "$hook" -j "$chain" 2>/dev/null; do :; done
    fw_delete_chain "$ipt" "$chain"
    return 0
}
fw_loaded() { cmd_exists "$1" && "$1" -w -C "${3:-INPUT}" -j "${2:-$FW_CHAIN}" 2>/dev/null; }

fw_apply_docker() {
    local ipt=$1
    cmd_exists "$ipt" || return 0
    # Migrate away from the legacy hook that placed VPSM-IN in DOCKER-USER.
    if "$ipt" -w -L DOCKER-USER >/dev/null 2>&1; then
        while "$ipt" -w -D DOCKER-USER -j "$FW_CHAIN" 2>/dev/null; do :; done
        fw_docker_rules | fw_load "$ipt" "$FW_DOCKER_CHAIN" DOCKER-USER || return 1
    else
        fw_delete_chain "$ipt" "$FW_DOCKER_CHAIN"
        fw_delete_chain "$ipt" "$FW_DOCKER_IN_CHAIN"
    fi
    return 0
}

fw_tune_conntrack() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    local mem target cur hashsize tmp dir
    mem=$(host_mem_mib)
    if ((mem < 900)); then
        target=65536
    elif ((mem < 1900)); then
        target=131072
    else
        target=262144
    fi
    cur=$(sysctl -n net.netfilter.nf_conntrack_max 2>/dev/null || echo 0)
    if is_uint "$cur" && ((cur > target)); then
        target=$cur
    fi
    hashsize=$((target / 4))
    dir=${FW_SYSCTL_CONF%/*}
    mkdir -p "$dir" 2>/dev/null || true
    if [[ -d $dir ]]; then
        tmp=$(mktemp "$dir/.vpsm-conntrack.XXXXXX" 2>/dev/null) || tmp=""
        if [[ -n $tmp ]]; then
            cat >"$tmp" <<EOF
# Managed by vpsm firewall - prevent conntrack table exhaustion under proxy load
net.netfilter.nf_conntrack_max = $target
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_close_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait = 30
net.netfilter.nf_conntrack_tcp_timeout_syn_recv = 30
net.netfilter.nf_conntrack_udp_timeout = 30
net.netfilter.nf_conntrack_udp_timeout_stream = 120
EOF
            if cmp -s "$tmp" "$FW_SYSCTL_CONF" 2>/dev/null; then
                rm -f "$tmp"
            else
                chmod 644 "$tmp"
                mv -f "$tmp" "$FW_SYSCTL_CONF" 2>/dev/null || rm -f "$tmp"
            fi
        fi
    fi
    dir=${FW_MODLOAD_CONF%/*}
    mkdir -p "$dir" 2>/dev/null || true
    if [[ -d $dir ]]; then
        tmp=$(mktemp "$dir/.vpsm-conntrack.XXXXXX" 2>/dev/null) || tmp=""
        if [[ -n $tmp ]]; then
            printf 'nf_conntrack\n' >"$tmp"
            if cmp -s "$tmp" "$FW_MODLOAD_CONF" 2>/dev/null; then
                rm -f "$tmp"
            else
                chmod 644 "$tmp"
                mv -f "$tmp" "$FW_MODLOAD_CONF" 2>/dev/null || rm -f "$tmp"
            fi
        fi
    fi
    if [[ -w /sys/module/nf_conntrack/parameters/hashsize ]]; then
        cur=$(cat /sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || echo 0)
        if ! is_uint "$cur" || ((cur < hashsize)); then
            printf '%s\n' "$hashsize" >/sys/module/nf_conntrack/parameters/hashsize 2>/dev/null || true
        fi
    fi
    [[ -f $FW_SYSCTL_CONF ]] && sysctl -p "$FW_SYSCTL_CONF" >/dev/null 2>&1 || true
    return 0
}

fw_untune_conntrack() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    rm -f "$FW_SYSCTL_CONF" "$FW_MODLOAD_CONF" 2>/dev/null || true
    return 0
}

fw_apply() {
    if [[ -n ${VPSM_NO_SERVICE:-} ]]; then
        msg "(dry run, skipped) iptables-restore --noflush:"
        fw_rules 4
        fw_docker_rules
        fw_has_v6 && {
            msg "(dry run, skipped) ip6tables-restore --noflush:"
            fw_rules 6
            fw_docker_rules
        }
        return 0
    fi
    fw_rules 4 | fw_load iptables "$FW_CHAIN" INPUT || return 1
    fw_apply_docker iptables || { fw_flush_input; return 1; }
    if fw_has_v6; then
        if ! cmd_exists ip6tables; then
            warn "ip6tables not found; IPv4 rules are loaded, but IPv6 inbound traffic is NOT filtered"
        elif ! fw_rules 6 | fw_load ip6tables "$FW_CHAIN" INPUT || ! fw_apply_docker ip6tables; then
            warn "Failed to load IPv6 firewall rules, IPv6 inbound traffic is NOT filtered"
            fw_flush_input
            return 1
        fi
    fi
    fw_allowed | cut -f1 >"$FW_STAMP"
    fw_tune_conntrack
}

fw_guard_apply() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    cmd_exists iptables-restore || return 1
    fw_guard_rules | fw_load iptables "$FW_OUT_CHAIN" OUTPUT
}
fw_guard_ensure() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    if ! cmd_exists iptables; then
        warn "iptables is not installed; Xray API port $API_PORT is not guarded against local non-root users"
        return 0
    fi
    if ! fw_loaded iptables "$FW_OUT_CHAIN" OUTPUT; then
        fw_guard_apply >/dev/null 2>&1 || warn "Failed to load the Xray API guard rule on port $API_PORT"
    fi
    systemctl is-enabled --quiet "$FW_SVC" 2>/dev/null || systemctl enable --quiet "$FW_SVC" 2>/dev/null
    return 0
}
fw_docker_needs_sync() {
    local ipt=$1
    cmd_exists "$ipt" || return 1
    "$ipt" -w -L DOCKER-USER >/dev/null 2>&1 || return 1
    "$ipt" -w -C DOCKER-USER -j "$FW_CHAIN" 2>/dev/null && return 0
    "$ipt" -w -C DOCKER-USER -j "$FW_DOCKER_CHAIN" 2>/dev/null || return 0
    return 1
}
fw_ports_ensure() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    fw_enabled && fw_loaded iptables || return 0
    local cur docker_sync=""
    cur=$(fw_allowed | cut -f1)
    if fw_docker_needs_sync iptables || { fw_has_v6 && fw_docker_needs_sync ip6tables; }; then
        docker_sync=1
    fi
    [[ -z $docker_sync && $cur == "$(cat "$FW_STAMP" 2>/dev/null)" ]] && return 0
    msg "Allowed inbound ports or Docker rules changed (${cur//$'\n'/ }), reloading firewall rules"
    fw_apply || warn "Failed to reload firewall rules, run: vpsm firewall reload"
}

fw_guard_text() {
    if [[ -n ${VPSM_NO_SERVICE:-} ]]; then
        echo "unknown (dry run)"
    elif fw_loaded iptables "$FW_OUT_CHAIN" OUTPUT; then
        echo "active"
    else
        echo "NOT active (run vpsm firewall reload)"
    fi
}
fw_flush_input() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && { msg "(dry run, skipped) remove $FW_CHAIN and $FW_DOCKER_CHAIN rules"; return 0; }
    local ipt
    for ipt in iptables ip6tables; do
        cmd_exists "$ipt" || continue
        "$ipt" -w -L DOCKER-USER >/dev/null 2>&1 &&
            while "$ipt" -w -D DOCKER-USER -j "$FW_CHAIN" 2>/dev/null; do :; done
        fw_unload "$ipt" "$FW_DOCKER_CHAIN" DOCKER-USER
        fw_delete_chain "$ipt" "$FW_DOCKER_IN_CHAIN"
        fw_unload "$ipt" "$FW_CHAIN" INPUT
    done
}
fw_flush_all() {
    fw_flush_input
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    fw_unload iptables "$FW_OUT_CHAIN" OUTPUT
}
fw_refresh() {
    if fw_enabled; then
        fw_apply || return 1
    fi
    return 0
}
fw_list() {
    local spec desc
    while IFS=$'\t' read -r spec desc; do
        printf '  %-16s %s\n' "$spec" "$desc"
    done < <(fw_allowed)
}
fw_state_text() {
    if ! fw_enabled; then
        echo "disabled"
    elif fw_loaded iptables; then
        echo "enabled"
    else
        echo "enabled, but rules are NOT loaded (run vpsm firewall reload)"
    fi
}
fw_status() {
    echo "Firewall: $(fw_state_text)"
    echo "Xray API guard (always on): $(fw_guard_text)"
    echo "Allowed inbound ports (everything else is rejected when enabled, ping stays allowed):"
    fw_list
}

fw_enable() {
    local p conf ans s
    fw_ensure_tools
    conf=$(fw_sshd_ports)
    for p in $(fw_ssh_live_ports); do
        grep -qx "$p" <<<"$conf" && continue
        db_write --arg s "$p/tcp" '.settings.firewall.allow = ((.settings.firewall.allow // []) + [$s] | unique)'
        msg "SSH is listening on port $p, which is not in sshd_config; added it to the allow list"
    done
    msg "Only these inbound ports will be allowed, everything else will be rejected (ping stays allowed):"
    fw_list
    confirm_or_yes "Make sure your SSH port is listed above. Enable the firewall?" "${1:-}" || return 0
    if [[ -z ${VPSM_NO_SERVICE:-} ]]; then
        for s in ufw firewalld; do
            systemctl is-active --quiet "$s" && warn "$s is running; its rules also apply and may block ports allowed here"
        done
        systemctl is-active --quiet docker 2>/dev/null &&
            msg "Docker detected: container egress is allowed and inbound published ports are filtered via DOCKER-USER"
    fi
    if ! fw_apply; then
        fw_flush_input
        err "Failed to load firewall rules (IPv4 and IPv6 must both apply when IPv6 is present)"
    fi
    fw_guard_apply || warn "Failed to load the Xray API guard rule"
    db_write '.settings.firewall.enabled = true'
    svc enable "$FW_SVC" >/dev/null 2>&1 || warn "Failed to enable $FW_SVC"
    ok "Firewall enabled (rules are restored automatically on boot)"
    msg "Also allow these ports in your VPS provider's security group, if it has one"
}

fw_disable() {
    db_write '.settings.firewall.enabled = false'
    fw_flush_input
    fw_untune_conntrack
    ok "Firewall disabled, inbound whitelist removed (the Xray API guard stays active)"
}
fw_allow() {
    local spec
    spec=$(fw_parse_spec "${1:-}") || err "Usage: vpsm firewall allow <port|from-to>[/tcp|/udp]"
    fw_allowed | cut -f1 | grep -qx "$spec" && { msg "$spec is already allowed"; return 0; }
    db_write --arg s "$spec" '.settings.firewall.allow = ((.settings.firewall.allow // []) + [$s] | unique)'
    fw_refresh || warn "Firewall rules were not reloaded, run: vpsm firewall reload"
    ok "Allowed inbound $spec$(fw_enabled || echo ' (takes effect once the firewall is enabled)')"
}
fw_deny() {
    local spec
    spec=$(fw_parse_spec "${1:-}") || err "Usage: vpsm firewall deny <port|from-to>[/tcp|/udp]"
    if [[ $(db_get --arg s "$spec" '(.settings.firewall.allow // []) | any(.[]; . == $s)') != true ]]; then
        fw_allowed | cut -f1 | grep -qx "$spec" &&
            err "$spec is required by SSH/Caddy/Xray and cannot be removed"
        err "$spec is not in the custom allow list"
    fi
    db_write --arg s "$spec" '.settings.firewall.allow -= [$s]'
    fw_refresh || warn "Firewall rules were not reloaded, run: vpsm firewall reload"
    ok "Removed $spec from the allow list"
}
fw_reload() {
    fw_enabled && fw_ensure_tools
    fw_guard_apply || warn "Failed to load the Xray API guard rule"
    if fw_enabled; then
        fw_apply || err "Failed to load firewall rules (IPv4 and IPv6 must both apply)"
        ok "Firewall rules loaded"
    else
        fw_flush_input
    fi
}
firewall_cmd() {
    local sub=${1:-status}
    [[ $# -gt 0 ]] && shift
    case $sub in
        status | s) fw_status ;;
        on | enable) fw_enable "$@" ;;
        off | disable) fw_disable ;;
        allow | add) fw_allow "$@" ;;
        deny | del | rm) fw_deny "$@" ;;
        reload | apply) fw_reload ;;
        flush) fw_flush_input; ok "Inbound firewall flushed (Xray API guard remains active)" ;;
        *) err "Usage: vpsm firewall [status|on|off|allow <port>[/proto]|deny <port>[/proto]|reload]" ;;
    esac
}
