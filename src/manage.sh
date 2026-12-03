#!/usr/bin/env bash
# vpsm - services, updates, kernel upgrades, BBR, uninstall and help

xray_mem_limit() {
    local mem target
    mem=$(host_mem_mib)
    target=$(( ((mem / 4 + 32) / 64) * 64 ))
    ((target < 128)) && target=128
    ((target > 1024)) && target=1024
    printf '%sMiB\n' "$target"
}

install_units() {
    UNITS_CHANGED=""
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    local unit_dir=${VPSM_SYSTEMD_DIR:-/etc/systemd/system}
    local units=(vpsm-xray.service vpsm-caddy.service vpsm-traffic.service vpsm-traffic.timer vpsm-firewall.service vpsm-futures-view.service vpsm-extra-sub.service vpsm-extra-sub.path)
    local u dst tmp new f base domain port xray_mem
    mkdir -p "$unit_dir"
    domain=$(db_get '.settings.domain // ""' 2>/dev/null || echo "")
    port=$(fv_port 2>/dev/null || echo "8888")
    xray_mem=$(xray_mem_limit)
    if declare -F extra_sub_sync_marker >/dev/null; then
        extra_sub_sync_marker
    fi
    for u in "${units[@]}"; do
        dst=$unit_dir/$u
        [[ -f $SH_DIR/systemd/$u ]] || continue
        if [[ $u == "vpsm-futures-view.service" ]] && declare -F fv_render_unit >/dev/null; then
            if fv_enabled || [[ -d $FV_DIR ]]; then
                fv_ensure_user
                fv_fix_perms
            fi
            new=$(fv_render_unit) || err "Failed to render $u"
        else
            new=$(sed -e "s#@ROOT@#$ROOT#g" -e "s#@DOMAIN@#$domain#g" -e "s#@PORT@#$port#g" \
                -e "s#@XRAY_MEM_LIMIT@#$xray_mem#g" "$SH_DIR/systemd/$u") ||
                err "Failed to render $u"
        fi
        [[ -n $new ]] || err "Rendered unit $u is empty"
        if [[ $new =~ @(ROOT|DOMAIN|PORT|XRAY_MEM_LIMIT|FV_USER|FV_HOME|FV_ENV_FILE|FV_ALLOWED_HOSTS|FV_ALLOWED_ORIGINS|FV_CPU_OPTS|FV_MEM_OPTS|FV_ENV_OPTS)@ ]]; then
            err "Rendered unit $u still contains unexpanded placeholder: ${BASH_REMATCH[0]}"
        fi
        [[ -f $dst && $(<"$dst") == "$new" ]] && continue
        tmp=$(mktemp "$unit_dir/.$u.XXXXXX") || err "Failed to create temporary unit file for $u"
        if ! printf '%s\n' "$new" >"$tmp"; then
            rm -f "$tmp"
            err "Failed to write $dst"
        fi
        chmod 644 "$tmp"
        mv -f "$tmp" "$dst" || { rm -f "$tmp"; err "Failed to install $dst"; }
        UNITS_CHANGED+=" $u"
    done
    for f in "$unit_dir"/vpsm-*.service "$unit_dir"/vpsm-*.timer "$unit_dir"/vpsm-*.path; do
        [[ -e $f ]] || continue
        base=${f##*/}
        [[ " ${units[*]} " == *" $base "* ]] && continue
        [[ $base == vpsm-nanobot.service ]] || grep -qF 'vpsm.sh' "$f" 2>/dev/null || continue
        systemctl disable --now "$base" >/dev/null 2>&1 || true
        rm -f "$f"
        UNITS_CHANGED+=" $base"
    done
    systemctl daemon-reload
}

restart_changed_units() {
    local u
    for u in $UNITS_CHANGED; do
        case $u in
            vpsm-xray.service) svc_should_restart "$XRAY_SVC" && xray_restart force && ok "Restarted $XRAY_SVC (unit updated)" ;;
            vpsm-caddy.service) svc_should_restart "$CADDY_SVC" && svc restart "$CADDY_SVC" && ok "Restarted $CADDY_SVC (unit updated)" ;;
            vpsm-futures-view.service) fv_enabled && svc_should_restart "$FV_SVC" && svc restart "$FV_SVC" && ok "Restarted $FV_SVC (unit updated)" ;;
            vpsm-traffic.timer) svc try-restart vpsm-traffic.timer ;;
            vpsm-firewall.service) svc try-restart "$FW_SVC" ;;
            vpsm-extra-sub.path) svc try-restart vpsm-extra-sub.path ;;
        esac
    done
    return 0
}

run_installed_units() {
    [[ -n ${VPSM_NO_SERVICE:-} ]] && return 0
    VPSM_ROOT="$ROOT" VPSM_LOCK_HELD=1 bash -c '
        set -o pipefail
        sh_dir=$1
        . "$sh_dir/src/core.sh"
        for _lib in xray traffic extra_sub sub caddy user firewall security manage futures_view check; do
            [[ -f $sh_dir/src/$_lib.sh ]] && . "$sh_dir/src/$_lib.sh"
        done
        install_units && restart_changed_units
    ' _ "$ROOT/sh"
}

svc_targets() {
    case ${1:-all} in
        xray) echo "$XRAY_SVC" ;;
        caddy) echo "$CADDY_SVC" ;;
        fv | futures-view) echo "$FV_SVC" ;;
        all | "") echo "$XRAY_SVC $CADDY_SVC$(fv_enabled && echo " $FV_SVC")" ;;
        *) err "Unknown target: $1 (choose xray | caddy | fv | all)" ;;
    esac
}
svc_start() {
    local s list
    list=$(svc_targets "${1:-}") || return 1
    for s in $list; do svc start "$s" && ok "Started $s"; done
}
svc_stop() {
    local s list
    list=$(svc_targets "${1:-}") || return 1
    if [[ ${1:-all} == xray || ${1:-all} == all ]] && xray_active; then
        traffic_pull || traffic_pull || err "Failed to persist Xray traffic, not stopping"
    fi
    for s in $list; do svc stop "$s" && ok "Stopped $s"; done
}
svc_restart() {
    local t=${1:-all}
    svc_targets "$t" >/dev/null || return 1
    if [[ $t == xray || $t == all || $t == "" ]]; then
        xray_gen_config
        xray_restart force || err "Failed to restart Xray, check: journalctl -u $XRAY_SVC -n 50"
        svc_settled "$XRAY_SVC" || err "Xray failed to stay up after restart, check: journalctl -u $XRAY_SVC -n 50"
        ok "Restarted $XRAY_SVC"
    fi
    if [[ $t == caddy || $t == all || $t == "" ]]; then
        caddy_gen
        svc restart "$CADDY_SVC"
        svc_settled "$CADDY_SVC" || err "Caddy failed to stay up after restart, check: journalctl -u $CADDY_SVC -n 50"
        ok "Restarted $CADDY_SVC"
    fi
    if [[ $t == fv || $t == futures-view || ($t == all && $(fv_enabled && echo 1 || echo 0) == 1) ]]; then
        if svc_active "$FV_SVC" || fv_enabled; then
            svc restart "$FV_SVC"
            svc_settled "$FV_SVC" || err "FuturesView failed to stay up after restart, check: journalctl -u $FV_SVC -n 50"
            ok "Restarted $FV_SVC"
        fi
    fi
}

show_node_info() {
    local expire
    expire=$(db_get '.settings.expire // ""')
    echo "Node name:       $(node_name)"
    echo "Profile name:    $(sub_name)"
    echo "Domain/port:     $(db_get '.settings.domain'):$(db_get '.settings.port')"
    echo "Reality:         configured (public key and shortId are available in client links)"
    echo "UDP forwarding:  $(udp_enabled && echo Enabled || echo 'Disabled (pure TCP)')"
    echo "Users:           $(db_get '.users | length') ($(db_get '[.users[] | select(.enabled)] | length') enabled)"
    echo "Global expiry:   ${expire:-never}"
    echo "Next reset:      $(next_reset_date)"
    echo "Xray service:    $(systemctl is-active "$XRAY_SVC" 2>/dev/null || echo unknown)"
    echo "Caddy service:   $(systemctl is-active "$CADDY_SVC" 2>/dev/null || echo unknown)"
}

show_status() {
    local s state pid rss ver expire
    local svcs=("$XRAY_SVC" "$CADDY_SVC")
    if fv_enabled || [[ -d $FV_DIR ]]; then
        svcs+=("$FV_SVC")
    fi
    for s in "${svcs[@]}"; do
        state=$(systemctl is-active "$s" 2>/dev/null || echo "inactive")
        rss="-"
        if [[ $state == active ]]; then
            pid=$(systemctl show -p MainPID --value "$s" 2>/dev/null)
            [[ $pid =~ ^[0-9]+$ && $pid -gt 0 ]] &&
                rss="$(($(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ') / 1024)) MB"
        fi
        printf '%-14s %-10s memory: %s\n' "$s" "$state" "$rss"
    done
    ver=$(cat "$BIN_DIR/xray.version" 2>/dev/null)
    expire=$(db_get '.settings.expire // ""')
    echo "Xray version:  ${ver:-unknown}"
    echo "Caddy version: $(cat "$BIN_DIR/caddy.version" 2>/dev/null || echo unknown)"
    echo "FuturesView:   $([[ -d $FV_DIR/.git ]] && echo "installed ($(fv_enabled && echo "enabled" || echo "disabled"))" || echo "not installed")"
    echo "TLS cert:      $(cert_summary)"
    echo "Domain/port:   $(db_get '.settings.domain'):$(db_get '.settings.port')"
    echo "Node name:     $(node_name)"
    echo "Users:         $(db_get '.users | length') ($(db_get '[.users[] | select(.enabled)] | length') enabled)"
    echo "Global expiry: ${expire:-never}"
    echo "Reset day:     day $(db_get '.settings.reset_day') of each month (next: $(next_reset_date))"
    echo "Sync timer:    $(systemctl is-active vpsm-traffic.timer 2>/dev/null)"
    echo "Firewall:      $(fw_state_text)"
    echo "API guard:     $(fw_guard_text)"
    swap_status
}

show_log() {
    case ${1:-xray} in
        xray) journalctl -u "$XRAY_SVC" -n 100 --no-pager -f ;;
        caddy) journalctl -u "$CADDY_SVC" -n 100 --no-pager -f ;;
        fv | futures-view) journalctl -u "$FV_SVC" -n 100 --no-pager -f ;;
        sync | traffic) journalctl -u vpsm-traffic.service -n 100 --no-pager ;;
        *) err "Usage: vpsm log [xray|caddy|fv|sync]" ;;
    esac
}

normalize_tag() {
    local tag=${1#[Vv]}
    printf 'v%s\n' "$tag"
}

tag_exists() {
    curl -fsSLI --connect-timeout 10 --max-time 20 -o /dev/null \
        "https://github.com/$1/releases/tag/$2" >/dev/null 2>&1
}

update_target_tag() {
    local repo=$1 file=$2 tag=${3:-} latest
    if [[ -n $tag ]]; then
        tag=$(normalize_tag "$tag")
        if ! tag_exists "$repo" "$tag"; then
            latest=$(github_latest "$repo")
            err "Version $tag does not exist in $repo${latest:+ (latest: $latest)}"
        fi
        printf '%s\n' "$tag"
        return 0
    fi
    tag=$(github_latest "$repo")
    [[ -n $tag ]] || err "Failed to get the latest version of $repo"
    [[ $tag == "$(cat "$file" 2>/dev/null)" ]] || printf '%s\n' "$tag"
}

update_core() {
    local files=(xray geoip.dat xray.version) tag new
    tag=$(update_target_tag XTLS/Xray-core "$BIN_DIR/xray.version" "${1:-}") || return 1
    [[ -n $tag ]] || { ok "Xray is already the latest version ($(cat "$BIN_DIR/xray.version"))"; return 0; }
    if xray_active; then
        traffic_pull || traffic_pull || err "Failed to persist traffic, Xray not updated"
    fi
    install_xray "$tag"
    new=$(cat "$BIN_DIR/xray.version")
    if (xray_gen_config) && xray_restart force && svc_settled "$XRAY_SVC"; then
        bin_drop_backup "${files[@]}"
        # REALITY ML-KEM support follows the installed Xray version, so refresh
        # subscriptions right away instead of waiting for the periodic rebuild.
        sub_regen force || warn "Subscriptions were not regenerated, run: vpsm regen"
        ok "Xray updated to $new"
        return 0
    fi
    bin_restore "${files[@]}" || err "Xray $new failed to start and there is no previous version to roll back to"
    xray_restart force
    warn "Xray $new failed to start, rolled back to $(cat "$BIN_DIR/xray.version")"
    return 1
}

update_caddy() {
    local files=(caddy caddy.version) tag new
    tag=$(update_target_tag caddyserver/caddy "$BIN_DIR/caddy.version" "${1:-}") || return 1
    [[ -n $tag ]] || { ok "Caddy is already the latest version ($(cat "$BIN_DIR/caddy.version"))"; return 0; }
    install_caddy "$tag"
    new=$(cat "$BIN_DIR/caddy.version")
    if svc restart "$CADDY_SVC" && svc_settled "$CADDY_SVC"; then
        bin_drop_backup "${files[@]}"
        ok "Caddy updated to $new"
        return 0
    fi
    bin_restore "${files[@]}" || err "Caddy $new failed to start and there is no previous version to roll back to"
    svc restart "$CADDY_SVC"
    warn "Caddy $new failed to start, rolled back to $(cat "$BIN_DIR/caddy.version")"
    return 1
}

update_sh() {
    local arg=${1:-} repo ref url label tmp new ver
    read -r repo ref <"$ROOT/repo" 2>/dev/null
    [[ -n $repo ]] || err "Script repository not recorded ($ROOT/repo), please re-run install.sh"
    [[ -n $arg ]] && ref=$arg
    ref=${ref:-main}
    [[ $ref == latest ]] && ref=main
    [[ $repo =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || err "Invalid repository name: $repo"
    [[ $ref =~ ^[A-Za-z0-9._/-]+$ && $ref != *..* ]] || err "Invalid git ref: $ref"
    url="https://github.com/$repo/archive/$ref.tar.gz"
    label="$repo@$ref"
    tmp=$(mktemp -d)
    msg "Downloading scripts $label ..."
    if ! dl "$url" "$tmp/s.tgz" || ! tar -xzf "$tmp/s.tgz" -C "$tmp" --strip-components=1; then
        rm -rf "$tmp"
        err "Failed to download scripts"
    fi
    [[ -f $tmp/vpsm.sh && -d $tmp/src && -d $tmp/templates && -d $tmp/systemd ]] ||
        { rm -rf "$tmp"; err "Downloaded content is incomplete"; }
    local _f
    for _f in "$tmp"/vpsm.sh "$tmp"/install.sh "$tmp"/src/*.sh; do
        [[ -f $_f ]] || continue
        bash -n "$_f" 2>/dev/null || { rm -rf "$tmp"; err "Downloaded script ${_f##*/} has syntax errors, update aborted"; }
    done
    for _f in "$tmp"/src/*.py; do
        [[ -f $_f ]] || continue
        python3 -m py_compile "$_f" 2>/dev/null || { rm -rf "$tmp"; err "Downloaded Python script ${_f##*/} has syntax errors, update aborted"; }
    done
    new="$ROOT/sh.new"
    rm -rf "$new"
    mkdir -p "$new"
    cp -r "$tmp/vpsm.sh" "$tmp/src" "$tmp/templates" "$tmp/systemd" "$new/" ||
        { rm -rf "$new" "$tmp"; err "Failed to stage new scripts"; }
    chmod 755 "$new/vpsm.sh"
    find "$new" -type f -exec chmod 644 {} + 2>/dev/null || true
    chmod 755 "$new/vpsm.sh" "$new"/src/*.sh 2>/dev/null || true
    chmod 755 "$new"/src/*.py 2>/dev/null || true
    local db_snap=""
    if [[ -f $DB ]]; then
        db_snap=$(db_snapshot) || { rm -rf "$new"; err "Failed to back up the database"; }
    fi
    rm -rf "$tmp" "$ROOT/sh.old"
    mv "$ROOT/sh" "$ROOT/sh.old" || { rm -f "$db_snap"; rm -rf "$new"; err "Failed to replace scripts"; }
    if ! mv "$new" "$ROOT/sh"; then
        mv "$ROOT/sh.old" "$ROOT/sh"
        rm -f "$db_snap"
        rm -rf "$new"
        err "Failed to replace scripts, previous version restored"
    fi
    if VPSM_LOCK_HELD=1 "$ROOT/sh/vpsm.sh" regen && run_installed_units; then
        [[ -n $arg ]] && echo "$repo $ref" >"$ROOT/repo"
        rm -f "$db_snap"
        rm -rf "$ROOT/sh.old"
        ver=$("$ROOT/sh/vpsm.sh" version)
        ok "Scripts updated to $ver"
    else
        warn "Failed to regenerate configs with the new scripts, restoring previous version"
        if [[ -n $db_snap && -f $db_snap ]]; then
            db_restore "$db_snap" || warn "Failed to restore the database"
        fi
        rm -rf "$ROOT/sh"
        mv "$ROOT/sh.old" "$ROOT/sh" || err "Failed to restore previous scripts"
        run_installed_units || warn "Failed to restore systemd units with previous scripts"
        VPSM_LOCK_HELD=1 "$ROOT/sh/vpsm.sh" regen >/dev/null 2>&1 || warn "Failed to regenerate configs with restored scripts"
        warn "Previous scripts and units restored. Retry with: vpsm update sh"
        return 1
    fi
}

update_cmd() {
    case ${1:-all} in
        core | xray) update_core "${2:-}" ;;
        caddy) update_caddy "${2:-}" ;;
        sh | script) update_sh "${2:-}" ;;
        all)
            local rc=0
            (update_core) || rc=1
            (update_caddy) || rc=1
            (update_sh) || rc=1
            return "$rc"
            ;;
        *) err "Usage: vpsm update [core|caddy|sh|all] [version]" ;;
    esac
}

update_kernel() {
    local yes=${1:-} pm
    echo "Running kernel: $(uname -r)"
    if cmd_exists apt-get; then
        pm=apt
    elif cmd_exists dnf; then
        pm=dnf
    elif cmd_exists yum; then
        pm=yum
    else
        err "Unsupported package manager; use your distribution's standard kernel update procedure"
    fi
    msg "System packages and kernel will be updated safely from configured repositories without removing existing packages. No reboot will be performed."
    confirm_or_yes "Continue with the package and kernel update?" "$yes" || return 0
    [[ -n ${VPSM_NO_SERVICE:-} ]] && { msg "(dry run, skipped) update packages and kernel using $pm"; return 0; }
    case $pm in
        apt)
            apt-get update || err "Failed to refresh package indexes"
            DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -o Dpkg::Options::=--force-confold ||
                err "Package and kernel update failed"
            ;;
        dnf) dnf upgrade -y --nobest || dnf upgrade -y || err "Package and kernel update failed" ;;
        yum) yum update -y || err "Package and kernel update failed" ;;
    esac
    ok "Distribution packages and kernel updated successfully"
    if [[ -f /var/run/reboot-required ]]; then
        warn "A reboot is required to use the new kernel. Reboot manually after verifying your out-of-band access"
    else
        msg "Review the installed kernel packages and reboot manually if a newer kernel was installed"
    fi
}

BBR_SYSCTL_CONF=${VPSM_BBR_SYSCTL:-/etc/sysctl.d/99-vpsm-bbr.conf}

enable_bbr() {
    local best_effort="" cc avail mem buf_max dir tmp
    [[ ${1:-} == --best-effort ]] && best_effort=1
    [[ -n ${VPSM_NO_SERVICE:-} ]] && { msg "(dry run, skipped) enable BBR and TCP tuning"; return 0; }
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    if [[ $cc != bbr ]]; then
        modprobe tcp_bbr 2>/dev/null || true
        avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null ||
            cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)
        if ! grep -qw bbr <<<"$avail"; then
            if [[ -n $best_effort ]]; then
                warn "The current kernel does not support BBR (Linux 4.9+ required); skipping BBR/TCP tuning"
                return 1
            fi
            err "The current kernel does not support BBR (Linux 4.9+ required)"
        fi
    fi
    mem=$(host_mem_mib)
    if ((mem < 900)); then
        buf_max=8388608
    else
        buf_max=16777216
    fi
    dir=${BBR_SYSCTL_CONF%/*}
    mkdir -p "$dir" 2>/dev/null || true
    tmp=$(mktemp "$dir/.vpsm-bbr.XXXXXX" 2>/dev/null) || tmp=""
    if [[ -z $tmp ]]; then
        if [[ -n $best_effort ]]; then
            warn "Failed to write $BBR_SYSCTL_CONF; skipping BBR/TCP tuning"
            return 1
        fi
        err "Failed to create temporary sysctl config"
    fi
    cat >"$tmp" <<EOF
# Managed by vpsm - BBR congestion control and proxy TCP tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_syncookies = 1
net.core.rmem_max = $buf_max
net.core.wmem_max = $buf_max
net.ipv4.tcp_rmem = 4096 131072 $buf_max
net.ipv4.tcp_wmem = 4096 65536 $buf_max
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$BBR_SYSCTL_CONF"
    if sysctl -p "$BBR_SYSCTL_CONF" >/dev/null 2>&1; then
        ok "BBR and TCP network tuning enabled"
        return 0
    fi
    if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true) == bbr ]]; then
        ok "BBR enabled (some optional TCP sysctl parameters were skipped by this kernel/container)"
        return 0
    fi
    rm -f "$BBR_SYSCTL_CONF"
    if [[ -n $best_effort ]]; then
        warn "Failed to apply BBR/TCP sysctl settings (read-only container or unsupported kernel)"
        return 1
    fi
    err "Failed to apply BBR sysctl settings"
}

do_uninstall() {
    [[ -n $ROOT && $ROOT == /* && $ROOT != / && -f $ROOT/users.json ]] ||
        err "Refusing to uninstall from invalid or uninitialized root directory: ${ROOT:-empty}"
    confirm_or_yes "Uninstall vpsm (deletes all config and user data under $ROOT)?" "${1:-}" || return 0
    svc disable --now vpsm-traffic.timer 2>/dev/null
    svc disable --now vpsm-extra-sub.path 2>/dev/null
    svc disable --now "$XRAY_SVC" 2>/dev/null
    svc disable --now "$CADDY_SVC" 2>/dev/null
    svc disable --now "$FV_SVC" 2>/dev/null
    svc disable --now "$FW_SVC" 2>/dev/null
    fw_flush_all
    if swap_is_managed; then
        swap_off
    elif swap_is_active; then
        warn "Leaving unmanaged swap $SWAP_FILE active; disable it manually if needed"
    fi
    if [[ -n ${VPSM_NO_SERVICE:-} ]]; then
        msg "(dry run, skipped) remove unit files, $ROOT and the vpsm user"
        ok "Uninstalled (dry run)"
        return 0
    fi
    local unit_dir=${VPSM_SYSTEMD_DIR:-/etc/systemd/system}
    rm -f "$unit_dir"/vpsm-{xray,caddy,traffic,firewall,futures-view,extra-sub}.service "$unit_dir"/vpsm-{traffic.timer,extra-sub.path}
    rm -f /usr/local/bin/vpsm "$BBR_SYSCTL_CONF"
    fw_untune_conntrack
    systemctl daemon-reload
    userdel "$SVC_USER" 2>/dev/null || true
    groupdel "$SVC_USER" 2>/dev/null || true
    userdel "$FV_USER" 2>/dev/null || true
    groupdel "$FV_USER" 2>/dev/null || true
    rm -rf "$ROOT"
    ok "Uninstalled"
}

show_help() {
    cat <<EOF
vpsm $VPSM_VERSION - single-node multi-user VLESS+Reality+Vision manager
Usage: vpsm [command] [args]   (no command opens the fixed numeric menu)

Users:
  user add <name> [quota]           Add a user with an individual monthly quota
  user del|list|info [name]         Delete, list or inspect users
  quota <name> <traffic>            Set quota (200G / 500M / 0=unlimited)
  reset <name|all>                  Reset used traffic
  enable|disable <name>             Manually enable or disable a user
  token <name>                      Rotate the user's subscription token

Global policy:
  expire <date|30d|+30d|0>          Set one expiry date shared by every user
  reset-day <1-28>                  Set the monthly reset day shared by every user

Subscriptions:
  sub <name>                        Show the user's Clash subscription URL
  sub qr|url <name>                 Show a QR code or single-node vless:// link
  sub name [name|0]                 Set the subscription profile name
  sub refresh [alias|all]           Refresh shared external subscriptions now
  attach <alias> <url> [filter]     Attach a Clash/Mihomo subscription shared by every user
  detach <alias>                    Detach a shared external subscription
  filter <alias> <regex|0>          Filter a subscription's nodes by a regular expression

Node:
  node                              Show node information
  node name [name|0]                Show or set the local proxy name (or: vpsm name [name|0])
  node port|domain|key|shortid|udp  Configure the listener, Reality parameters, and UDP forwarding
  rules                             Edit custom Clash rules
  regen                             Regenerate all configs and subscriptions

Security:
  ssh-port <port>                   Change SSH with socket and rollback handling
  firewall [status|on|off|reload]   Manage the inbound whitelist
  firewall allow|deny <port>[/proto]
  swap <size|off|status>            Configure the dedicated vpsm swap file

System:
  sync                              Sync traffic, quota and expiry now
  status                            Show service and security status
  check                             Probe the fallback site the way a censor does
  start|stop|restart [xray|caddy|fv|all]
  log [xray|caddy|fv|sync]
  fv [deploy|update|status|password|apikey|cpu|restart|log|remove] Manage FuturesView web panel
  update [core|caddy|sh|all]        Update components and scripts, not the kernel
  kernel [-y]                       Update system packages and kernel safely
  bbr                               Enable BBR
  uninstall [-y]
  version | help
EOF
}
