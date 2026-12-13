#!/bin/bash
# ==============================================================================
# 官方 acme.sh 证书申请与续期管理脚本
# 支持模式：
#   1. HTTP-01 独立 80 端口申请域名证书 (Let's Encrypt EC-384)
#   2. DNS API 申请域名/泛域名证书 (Cloudflare / 腾讯云 DNSPod / 阿里云)
#   3. HTTP-01 独立 80 端口申请 IP 短期证书 (Let's Encrypt shortlived)
# 默认输出路径：/etc/xray/cert/cert.crt 与 /etc/xray/cert/private.key
# ==============================================================================

set -e

install_cert_print_help() {
    cat << 'EOF'
用法:
  install_cert.sh [issue|standalone|dns|ip|status|renew|ensure-timer]

子命令:
  issue         打开交互式 SSL 证书申请菜单 (HTTP-01 域名 / DNS API / 6天短期 IP 证书)
  standalone    HTTP-01 独立 80 端口申请域名证书 (输入裸 IP 时自动切换短期 IP 证书)
  dns           DNS API 申请单域名/泛域名证书 (输入裸 IP 时自动切换短期 IP 证书)
  ip            HTTP-01 独立 80 端口申请 Let's Encrypt 短期 IP 证书 (shortlived)
  status        查看当前生效证书状态、剩余有效期与续期定时器
  renew         立即强制执行一次 acme.sh --cron --force 续期检查
  ensure-timer  部署并启用 6 小时周期 xray-cert-renew.timer (无 Systemd 时启用 crond 兜底)
  -h, --help    显示本帮助信息
EOF
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        help|-h|--help)
            install_cert_print_help
            exit 0
            ;;
    esac
fi

REPO_URL="${REPO_URL:-https://raw.githubusercontent.com/weiweibunan/xray-xhttp-warp/main}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

if ! declare -F log_info >/dev/null 2>&1; then
    if [ -f "${SCRIPT_DIR}/common.sh" ]; then
        . "${SCRIPT_DIR}/common.sh"
    elif [ -f "${SCRIPT_DIR}/scripts/common.sh" ]; then
        . "${SCRIPT_DIR}/scripts/common.sh"
    elif [ -f "/usr/local/lib/xm/common.sh" ]; then
        . "/usr/local/lib/xm/common.sh"
    else
        _COMMON_TMP=$(mktemp /tmp/xray-common.XXXXXX.sh)
        if ! curl -fsSL --connect-timeout 15 --retry 3 "${REPO_URL}/scripts/common.sh?_ts=$(date +%s)" -o "$_COMMON_TMP"; then
            rm -f "$_COMMON_TMP"
            echo "❌ 下载公共函数库 scripts/common.sh 失败！"
            exit 1
        fi
        . "$_COMMON_TMP"
        rm -f "$_COMMON_TMP"
    fi
fi

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    require_root
fi

_resolve_default_acme_home() {
    if [ -n "${ACME_HOME:-}" ]; then
        printf '%s' "${ACME_HOME%/}"
        return 0
    fi
    if [ -x "/root/.acme.sh/acme.sh" ]; then
        printf '/root/.acme.sh'
        return 0
    fi
    local cand=""
    for cand in \
        ${SUDO_USER:+"/home/${SUDO_USER}/.acme.sh/acme.sh"} \
        ${HOME:+"${HOME%/}/.acme.sh/acme.sh"} \
        /home/*/.acme.sh/acme.sh; do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        dirname "$cand"
        return 0
    done
    printf '/root/.acme.sh'
}

ACME_HOME="$(_resolve_default_acme_home)"
ACME_SH="${ACME_BIN:-${ACME_HOME}/acme.sh}"
CERT_OUT_DIR="${CERT_OUT_DIR:-/etc/xray/cert}"
CERT_FILE="${CERT_OUT_DIR}/cert.crt"
KEY_FILE="${CERT_OUT_DIR}/private.key"
PORT80_HOOK_SCRIPT="${CERT_OUT_DIR}/acme-port80-hook.sh"

_has_active_acme_cronjob() {
    command -v crontab >/dev/null 2>&1 || return 1
    crontab -l 2>/dev/null | grep -vE '^[[:space:]]*#' | grep -qE 'acme\.sh.*--cron'
}

ensure_acme_deps() {
    log_info ">>> 安装证书申请必要依赖 (curl, socat, openssl, cron)..."
    if command -v apt-get >/dev/null 2>&1; then
        install_pkg curl socat openssl cron ca-certificates jq
        is_systemd && systemctl enable --now cron >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
        install_pkg curl socat openssl cronie ca-certificates jq
        is_systemd && systemctl enable --now crond >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
        install_pkg curl socat openssl cronie ca-certificates jq
        is_systemd && systemctl enable --now crond >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
        install_pkg curl socat openssl ca-certificates jq dcron 2>/dev/null || install_pkg curl socat openssl ca-certificates jq
        if command -v rc-update >/dev/null 2>&1 && [ -x /etc/init.d/crond ]; then
            rc-update add crond default >/dev/null 2>&1 || true
            command -v rc-service >/dev/null 2>&1 && rc-service crond start >/dev/null 2>&1 || true
        elif command -v rc-update >/dev/null 2>&1 && [ -x /etc/init.d/dcron ]; then
            rc-update add dcron default >/dev/null 2>&1 || true
            command -v rc-service >/dev/null 2>&1 && rc-service dcron start >/dev/null 2>&1 || true
        fi
    fi
}

ensure_acme_installed() {
    if [ -x "$ACME_SH" ]; then
        if ! command -v socat >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || ! command -v crontab >/dev/null 2>&1; then
            ensure_acme_deps
        elif is_systemd; then
            systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
        fi
        if command -v crontab >/dev/null 2>&1 && ! _has_active_acme_cronjob; then
            "$ACME_SH" --install-cronjob --home "$ACME_HOME" >/dev/null 2>&1 || true
        fi
        return 0
    fi

    ensure_acme_deps

    local email
    read_tty -p "请输入证书通知邮箱 (可选，直接回车跳过不设置邮箱): " email || return 1
    email=$(echo "$email" | tr -d ' \r\n')
    if [[ "$email" == *@example.* || "$email" == *@localhost* || "$email" == *@invalid* ]]; then
        log_warn "⚠️ Let's Encrypt 拒绝保留域名邮箱 (${email})，将改为无邮箱模式安装。"
        email=""
    fi
    if [ -n "$email" ]; then
        log_info ">>> 正在安装官方 acme.sh (注册邮箱: ${email})..."
    else
        log_info ">>> 正在安装官方 acme.sh (无邮箱模式)..."
    fi

    local tmp_script
    tmp_script=$(mktemp)
    if ! fetch_to_file "$tmp_script" "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"; then
        rm -f "$tmp_script"
        log_err "❌ 下载官方 acme.sh 失败，请检查网络连接！"
        return 1
    fi

    local install_args=(--install-online --home "$ACME_HOME")
    [ -n "$email" ] && install_args+=(-m "$email")
    command -v crontab >/dev/null 2>&1 || install_args+=(--force)
    sh "$tmp_script" "${install_args[@]}"
    rm -f "$tmp_script"

    if [ ! -x "$ACME_SH" ]; then
        log_err "❌ 官方 acme.sh 安装失败！"
        return 1
    fi
    if command -v crontab >/dev/null 2>&1 && ! _has_active_acme_cronjob; then
        "$ACME_SH" --install-cronjob --home "$ACME_HOME" >/dev/null 2>&1 || true
    fi
    "$ACME_SH" --home "$ACME_HOME" --set-default-ca --server letsencrypt >/dev/null 2>&1 || true
    log_ok "✅ 官方 acme.sh 安装完成（路径: ${ACME_HOME}，默认 CA: Let's Encrypt）。"
}

get_vps_ips() {
    VPS_V4=$(curl -fsS4 --connect-timeout 4 --max-time 6 https://icanhazip.com 2>/dev/null || curl -fsS4 --connect-timeout 4 --max-time 6 https://api.ipify.org 2>/dev/null || true)
    VPS_V6=$(curl -fsS6 --connect-timeout 4 --max-time 6 https://icanhazip.com 2>/dev/null || curl -fsS6 --connect-timeout 4 --max-time 6 https://api64.ipify.org 2>/dev/null || true)
    VPS_V4=$(echo "$VPS_V4" | tr -d ' \r\n')
    VPS_V6=$(echo "$VPS_V6" | tr -d ' \r\n')
}

resolve_domain_ips() {
    local domain="$1"
    DOM_V4=""
    DOM_V6=""
    if command -v dig >/dev/null 2>&1; then
        DOM_V4=$( (dig @1.1.1.1 +time=2 +tries=1 +short A "$domain" 2>/dev/null || dig @2606:4700:4700::1111 +time=2 +tries=1 +short A "$domain" 2>/dev/null) | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)
        DOM_V6=$( (dig @1.1.1.1 +time=2 +tries=1 +short AAAA "$domain" 2>/dev/null || dig @2606:4700:4700::1111 +time=2 +tries=1 +short AAAA "$domain" 2>/dev/null) | grep ':' | head -n1 || true)
    fi
    if [ -z "$DOM_V4" ] && command -v jq >/dev/null 2>&1; then
        DOM_V4=$( (curl -fsS --connect-timeout 4 --max-time 6 -H 'accept: application/dns-json' "https://1.1.1.1/dns-query?name=${domain}&type=A" 2>/dev/null || \
                   curl -fsS --connect-timeout 4 --max-time 6 -H 'accept: application/dns-json' "https://[2606:4700:4700::1111]/dns-query?name=${domain}&type=A" 2>/dev/null) | jq -r '.Answer[]? | select(.type==1) | .data' 2>/dev/null | head -n1 || true)
    fi
    if [ -z "$DOM_V6" ] && command -v jq >/dev/null 2>&1; then
        DOM_V6=$( (curl -fsS --connect-timeout 4 --max-time 6 -H 'accept: application/dns-json' "https://1.1.1.1/dns-query?name=${domain}&type=AAAA" 2>/dev/null || \
                   curl -fsS --connect-timeout 4 --max-time 6 -H 'accept: application/dns-json' "https://[2606:4700:4700::1111]/dns-query?name=${domain}&type=AAAA" 2>/dev/null) | jq -r '.Answer[]? | select(.type==28) | .data' 2>/dev/null | head -n1 || true)
    fi
}

STOPPED_WEB_SVCS=()
STOPPED_OPENRC_SVCS=()
STOPPED_DOCKER_CNTS=()
PORT80_PRE_HOOK_CMD=""
PORT80_POST_HOOK_CMD=""

is_protected_port80_name() {
    local n="${1:-}"
    n="${n%.service}"
    case "$n" in
        ""|ssh|sshd|xray|cloudflared|warp-svc|warp-taskbar|systemd*|init|openrc*|docker|dockerd|docker-proxy|containerd*|podman*|crio*|tailscaled)
            return 0
            ;;
    esac
    return 1
}

sanitize_cert_target_input() {
    local s="${1:-}"
    s=$(printf '%s' "$s" | tr -d ' \t\r\n"'\''' | tr '[:upper:]' '[:lower:]')
    s=$(printf '%s' "$s" | sed -E 's#^https?://##; s#/.*$##')
    if [[ "$s" =~ ^\[([0-9a-f:.]+)\](:[0-9]+)?$ ]]; then
        s="${BASH_REMATCH[1]}"
    elif [[ "$s" != *:*:* ]]; then
        s=$(printf '%s' "$s" | sed -E 's/:[0-9]+$//')
    fi
    printf '%s' "$s"
}

detect_port80_holders() {
    DETECTED_P80_SYSTEMD=()
    DETECTED_P80_OPENRC=()
    DETECTED_P80_DOCKER=()

    local cname cports docker_out=""
    if command -v docker >/dev/null 2>&1; then
        docker_out=$(docker ps --format '{{.Names}}	{{.Ports}}' 2>/dev/null || true)
        if [ -n "$docker_out" ]; then
            while IFS=$'\t' read -r cname cports; do
                [ -n "$cname" ] && [[ "$cname" =~ ^[a-zA-Z0-9_.-]+$ ]] || continue
                if printf '%s\n' "$cports" | grep -qE '(^|[[:space:],]|0\.0\.0\.0:|\[::\]:|:::|\*:):?80->[0-9]+/tcp'; then
                    DETECTED_P80_DOCKER+=("$cname")
                fi
            done <<< "$docker_out"
        fi
    fi

    local ss_lines="" pid="" pname="" unit="" pnames="" pids=""
    if command -v ss >/dev/null 2>&1; then
        ss_lines=$(LC_ALL=C ss -tlnp 2>/dev/null | awk '
            $1 == "State" || $1 == "Netid" { next }
            {
                loc = ($1 ~ /^tcp/) ? $5 : $4
                n = split(loc, a, ":")
                if (n >= 2 && a[n] == "80") print $0
            }
        ' || true)
    elif command -v netstat >/dev/null 2>&1; then
        ss_lines=$(LC_ALL=C netstat -tlnp 2>/dev/null | awk '
            tolower($1) ~ /^tcp6?$/ && $6 == "LISTEN" {
                n = split($4, a, ":")
                if (n >= 2 && a[n] == "80") print $0
            }
        ' || true)
    fi

    if [ -n "$ss_lines" ]; then
        pnames=$(printf '%s\n' "$ss_lines" | grep -oE '\("[^"]+"|[0-9]+/[a-zA-Z0-9_.-]+' | sed -E 's/^\("//; s/"$//; s#^[0-9]+/##' || true)
        while IFS= read -r pname; do
            [ -n "$pname" ] || continue
            is_protected_port80_name "$pname" && continue
            if is_systemd && systemctl is-active --quiet "${pname}.service" 2>/dev/null; then
                [[ " ${DETECTED_P80_SYSTEMD[*]} " == *" ${pname}.service "* ]] || DETECTED_P80_SYSTEMD+=("${pname}.service")
            elif command -v rc-service >/dev/null 2>&1 && [ -x "/etc/init.d/${pname}" ]; then
                [[ " ${DETECTED_P80_OPENRC[*]} " == *" ${pname} "* ]] || DETECTED_P80_OPENRC+=("$pname")
            fi
        done <<< "$pnames"

        if is_systemd; then
            pids=$(printf '%s\n' "$ss_lines" | grep -oE 'pid=[0-9]+|[0-9]+/[a-zA-Z0-9_.-]+' | sed -E 's/^pid=//; s#/.*$##' || true)
            while IFS= read -r pid; do
                [[ "$pid" =~ ^[0-9]+$ ]] && [ -r "/proc/${pid}/cgroup" ] || continue
                unit=$(grep -oE '[a-zA-Z0-9_.@-]+\.service' "/proc/${pid}/cgroup" 2>/dev/null | tail -n1 || true)
                [ -n "$unit" ] && [[ "$unit" =~ ^[a-zA-Z0-9_.@-]+\.service$ ]] || continue
                case "$unit" in user@*|init.scope) continue ;; esac
                is_protected_port80_name "$unit" && continue
                if systemctl is-active --quiet "$unit" 2>/dev/null; then
                    [[ " ${DETECTED_P80_SYSTEMD[*]} " == *" ${unit} "* ]] || DETECTED_P80_SYSTEMD+=("$unit")
                fi
            done <<< "$pids"
        fi
    fi

    local svc
    for svc in nginx caddy apache2 httpd lighttpd openresty haproxy traefik; do
        if is_systemd && systemctl is-active --quiet "${svc}.service" 2>/dev/null; then
            if [ -z "$ss_lines" ] || printf '%s\n' "$ss_lines" | grep -qiF "$svc"; then
                [[ " ${DETECTED_P80_SYSTEMD[*]} " == *" ${svc}.service "* ]] || DETECTED_P80_SYSTEMD+=("${svc}.service")
            fi
        elif ! is_systemd && command -v rc-service >/dev/null 2>&1 && [ -x "/etc/init.d/${svc}" ] && rc-service "$svc" status >/dev/null 2>&1; then
            if [ -z "$ss_lines" ] || printf '%s\n' "$ss_lines" | grep -qiF "$svc"; then
                [[ " ${DETECTED_P80_OPENRC[*]} " == *" ${svc} "* ]] || DETECTED_P80_OPENRC+=("$svc")
            fi
        fi
    done
}

write_acme_port80_hook_script() {
    mkdir -p "$CERT_OUT_DIR" 2>/dev/null || return 1
    local hook_path="${PORT80_HOOK_SCRIPT:-${CERT_OUT_DIR}/acme-port80-hook.sh}"
    local tmp_h="${hook_path}.tmp.$$"
    cat > "$tmp_h" << 'HOOK_EOF'
#!/bin/bash
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
STATE_FILE="${XM_PORT80_STATE_FILE:-/run/xray-cert-port80.state}"
[ -d "$(dirname "$STATE_FILE")" ] || STATE_FILE="/tmp/xray-cert-port80.state"
ACTION="${1:-pre}"

is_protected() {
    local n="${1%.service}"
    case "$n" in
        ""|ssh|sshd|xray|cloudflared|warp-svc|warp-taskbar|systemd*|init|openrc*|docker|dockerd|docker-proxy|containerd*|podman*|crio*|tailscaled)
            return 0 ;;
    esac
    return 1
}

is_sysd() {
    [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1
}

if [ "$ACTION" = "post" ]; then
    if [ -f "$STATE_FILE" ]; then
        while IFS=: read -r kind target; do
            [ -n "$target" ] || continue
            case "$kind" in
                systemd) is_sysd && systemctl start "$target" >/dev/null 2>&1 || true ;;
                openrc)  command -v rc-service >/dev/null 2>&1 && rc-service "$target" start >/dev/null 2>&1 || true ;;
                docker)  command -v docker >/dev/null 2>&1 && docker start "$target" >/dev/null 2>&1 || true ;;
            esac
        done < "$STATE_FILE"
        rm -f "$STATE_FILE" 2>/dev/null || true
    fi
    exit 0
fi

: > "$STATE_FILE" 2>/dev/null || true
chmod 600 "$STATE_FILE" 2>/dev/null || true

if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 || true
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --add-port=80/tcp >/dev/null 2>&1 || true
fi

if command -v docker >/dev/null 2>&1; then
    docker ps --format '{{.Names}}	{{.Ports}}' 2>/dev/null | while IFS=$'\t' read -r cn cp; do
        [ -n "$cn" ] && [[ "$cn" =~ ^[a-zA-Z0-9_.-]+$ ]] || continue
        if printf '%s\n' "$cp" | grep -qE '(^|[[:space:],]|0\.0\.0\.0:|\[::\]:|:::|\*:):?80->[0-9]+/tcp'; then
            if docker stop "$cn" >/dev/null 2>&1; then
                printf 'docker:%s\n' "$cn" >> "$STATE_FILE"
            fi
        fi
    done
fi

P80_LINES=""
if command -v ss >/dev/null 2>&1; then
    P80_LINES=$(LC_ALL=C ss -tlnp 2>/dev/null | awk '$1!="State"&&$1!="Netid"{loc=($1~/^tcp/)?$5:$4;n=split(loc,a,":");if(n>=2&&a[n]=="80")print $0}' || true)
elif command -v netstat >/dev/null 2>&1; then
    P80_LINES=$(LC_ALL=C netstat -tlnp 2>/dev/null | awk 'tolower($1)~/^tcp6?$/&&$6=="LISTEN"{n=split($4,a,":");if(n>=2&&a[n]=="80")print $0}' || true)
fi

if [ -n "$P80_LINES" ]; then
    for pn in $(printf '%s\n' "$P80_LINES" | grep -oE '\("[^"]+"|[0-9]+/[a-zA-Z0-9_.-]+' | sed -E 's/^\("//; s/"$//; s#^[0-9]+/##' || true); do
        is_protected "$pn" && continue
        if is_sysd && systemctl is-active --quiet "${pn}.service" 2>/dev/null; then
            grep -qxF "systemd:${pn}.service" "$STATE_FILE" 2>/dev/null || {
                systemctl stop "${pn}.service" >/dev/null 2>&1 && printf 'systemd:%s.service\n' "$pn" >> "$STATE_FILE"
            }
        elif command -v rc-service >/dev/null 2>&1 && [ -x "/etc/init.d/${pn}" ]; then
            grep -qxF "openrc:${pn}" "$STATE_FILE" 2>/dev/null || {
                rc-service "$pn" stop >/dev/null 2>&1 && printf 'openrc:%s\n' "$pn" >> "$STATE_FILE"
            }
        fi
    done
    for svc in nginx caddy apache2 httpd lighttpd openresty haproxy traefik; do
        if is_sysd && systemctl is-active --quiet "${svc}.service" 2>/dev/null && printf '%s\n' "$P80_LINES" | grep -qiF "$svc"; then
            grep -qxF "systemd:${svc}.service" "$STATE_FILE" 2>/dev/null || {
                systemctl stop "${svc}.service" >/dev/null 2>&1 && printf 'systemd:%s.service\n' "$svc" >> "$STATE_FILE"
            }
        elif ! is_sysd && command -v rc-service >/dev/null 2>&1 && [ -x "/etc/init.d/${svc}" ] && rc-service "$svc" status >/dev/null 2>&1; then
            grep -qxF "openrc:${svc}" "$STATE_FILE" 2>/dev/null || {
                rc-service "$svc" stop >/dev/null 2>&1 && printf 'openrc:%s\n' "$svc" >> "$STATE_FILE"
            }
        fi
    done
fi
exit 0
HOOK_EOF
    chmod 755 "$tmp_h" 2>/dev/null || true
    mv -f "$tmp_h" "$hook_path"
}

restore_stopped_web_svcs() {
    local svc cnt
    for svc in "${STOPPED_WEB_SVCS[@]}"; do
        if is_systemd && systemctl start "$svc" >/dev/null 2>&1; then
            log_info ">>> 已恢复临时停止的 Systemd Web 服务: ${svc}"
        fi
    done
    for svc in "${STOPPED_OPENRC_SVCS[@]}"; do
        if command -v rc-service >/dev/null 2>&1 && rc-service "$svc" start >/dev/null 2>&1; then
            log_info ">>> 已恢复临时停止的 OpenRC Web 服务: ${svc}"
        fi
    done
    for cnt in "${STOPPED_DOCKER_CNTS[@]}"; do
        if command -v docker >/dev/null 2>&1 && docker start "$cnt" >/dev/null 2>&1; then
            log_info ">>> 已恢复临时停止的 80 端口 Docker 容器: ${cnt}"
        fi
    done
    STOPPED_WEB_SVCS=()
    STOPPED_OPENRC_SVCS=()
    STOPPED_DOCKER_CNTS=()
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    trap restore_stopped_web_svcs EXIT INT TERM
fi

prepare_port_80() {
    STOPPED_WEB_SVCS=()
    STOPPED_OPENRC_SVCS=()
    STOPPED_DOCKER_CNTS=()
    PORT80_PRE_HOOK_CMD=""
    PORT80_POST_HOOK_CMD=""

    write_acme_port80_hook_script || true
    local hook_path="${PORT80_HOOK_SCRIPT:-${CERT_OUT_DIR}/acme-port80-hook.sh}"
    if [ -x "$hook_path" ]; then
        PORT80_PRE_HOOK_CMD="${hook_path} pre"
        PORT80_POST_HOOK_CMD="${hook_path} post"
    fi

    local conflict
    if conflict=$(check_port_conflict tcp 80); then
        if printf '%s\n' "$conflict" | grep -qE '"(sshd|cloudflared|warp-svc)"|/(sshd|cloudflared|warp-svc)([^a-zA-Z0-9_-]|$)'; then
            log_err "❌ 检测到核心守护进程 (sshd/cloudflared/warp-svc) 占用 80/tcp 端口，出于防失联保护拒绝自动停止！请改用模式 2（DNS API 申请）。"
            return 1
        fi
        log_warn "⚠️ 检测到 80/tcp 端口当前被占用："
        echo "$conflict"
        detect_port80_holders
        local ans="y"
        if [ "${CERT_AUTO_STOP_80:-0}" != "1" ]; then
            read_tty -p "是否临时停止占用 80 端口的 Web 服务/容器并自动配置续期启停钩子？(y/n): " ans || ans="n"
        fi
        if [[ "$ans" != "y" && "$ans" != "Y" ]]; then
            log_err "❌ 80 端口被占用，无法继续 HTTP-01 验证。建议改用模式 2（DNS API 申请）。"
            return 1
        fi

        local u c pre_extra=() post_extra=()
        for c in "${DETECTED_P80_DOCKER[@]}"; do
            if docker stop "$c" >/dev/null 2>&1; then
                STOPPED_DOCKER_CNTS+=("$c")
                pre_extra+=("docker stop ${c} >/dev/null 2>&1 || true")
                post_extra+=("docker start ${c} >/dev/null 2>&1 || true")
            fi
        done
        for u in "${DETECTED_P80_SYSTEMD[@]}"; do
            is_protected_port80_name "$u" && continue
            if systemctl stop "$u" >/dev/null 2>&1; then
                STOPPED_WEB_SVCS+=("$u")
                pre_extra+=("systemctl stop ${u} >/dev/null 2>&1 || true")
                post_extra+=("systemctl start ${u} >/dev/null 2>&1 || true")
            fi
        done
        for u in "${DETECTED_P80_OPENRC[@]}"; do
            is_protected_port80_name "$u" && continue
            if rc-service "$u" stop >/dev/null 2>&1; then
                STOPPED_OPENRC_SVCS+=("$u")
                pre_extra+=("rc-service ${u} stop >/dev/null 2>&1 || true")
                post_extra+=("rc-service ${u} start >/dev/null 2>&1 || true")
            fi
        done

        if [ "${#pre_extra[@]}" -gt 0 ]; then
            local joined_pre="" joined_post="" _cmd
            for _cmd in "${pre_extra[@]}"; do joined_pre+="${joined_pre:+; }${_cmd}"; done
            for _cmd in "${post_extra[@]}"; do joined_post+="${joined_post:+; }${_cmd}"; done
            PORT80_PRE_HOOK_CMD="${PORT80_PRE_HOOK_CMD:+${PORT80_PRE_HOOK_CMD}; }${joined_pre}"
            PORT80_POST_HOOK_CMD="${joined_post}${PORT80_POST_HOOK_CMD:+; ${PORT80_POST_HOOK_CMD}}"
        fi

        sleep 1
        if conflict=$(check_port_conflict tcp 80); then
            restore_stopped_web_svcs
            log_err "❌ 仍无法安全释放 80 端口 (${conflict})，为避免误杀无关进程已中止，请手动释放 80 端口或改用 DNS API 模式。"
            return 1
        fi
        log_ok "✅ 80 端口已安全释放（续期钩子已同步绑定）。"
    fi

    open_firewall_port tcp 80
}

ensure_cert_renew_timer() {
    local unit_dir="${1:-${XM_SYSTEMD_UNIT_DIR:-${XM_SYSTEMD_DIR:-/etc/systemd/system}}}"
    local acme_home="${ACME_HOME:-/root/.acme.sh}"
    local acme_bin="${ACME_BIN:-${acme_home}/acme.sh}"

    if is_systemd || [ -n "${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ] || [ "$#" -ge 1 ]; then
        if declare -F write_cert_renew_systemd_units_common >/dev/null 2>&1; then
            write_cert_renew_systemd_units_common "$unit_dir" || return 1
        else
            mkdir -p "$unit_dir" 2>/dev/null || return 1
            cat > "${unit_dir%/}/xray-cert-renew.service" << EOF
[Unit]
Description=Xray SSL and Short-Lived IP Certificate Auto-Renewal (acme.sh)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=/bin/sh -c '[ -x "${acme_bin}" ] && "${acme_bin}" --cron --home "${acme_home}" >/dev/null 2>&1 || true'
EOF
            cat > "${unit_dir%/}/xray-cert-renew.timer" << 'EOF'
[Unit]
Description=6-Hour Renewal Timer for Xray SSL and Short-Lived IP Certificates

[Timer]
OnCalendar=*-*-* 00/6:15:00
RandomizedDelaySec=900
Persistent=true
Unit=xray-cert-renew.service

[Install]
WantedBy=timers.target
EOF
            chmod 644 "${unit_dir%/}/xray-cert-renew.service" "${unit_dir%/}/xray-cert-renew.timer" 2>/dev/null || true
        fi
        if is_systemd || [ -n "${XM_SYSTEMD_DIR:-}${XM_SYSTEMD_UNIT_DIR:-}" ]; then
            if command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload >/dev/null 2>&1 || true
                systemctl enable --now xray-cert-renew.timer >/dev/null 2>&1 || \
                    systemctl enable xray-cert-renew.timer >/dev/null 2>&1 || true
            fi
        fi
        return 0
    fi

    if command -v crontab >/dev/null 2>&1; then
        local cur_cron="" cron_line="15 */6 * * * \"${acme_bin}\" --cron --home \"${acme_home}\" > /dev/null 2>&1 # xray-cert-renew"
        cur_cron=$(crontab -l 2>/dev/null | grep -vF '# xray-cert-renew' || true)
        if [ -n "$cur_cron" ]; then
            printf '%s\n%s\n' "$cur_cron" "$cron_line" | crontab - 2>/dev/null || true
        else
            printf '%s\n' "$cron_line" | crontab - 2>/dev/null || true
        fi
    fi
    if command -v rc-update >/dev/null 2>&1; then
        if [ -x /etc/init.d/crond ]; then
            rc-update add crond default >/dev/null 2>&1 || true
            command -v rc-service >/dev/null 2>&1 && rc-service crond start >/dev/null 2>&1 || true
        elif [ -x /etc/init.d/dcron ]; then
            rc-update add dcron default >/dev/null 2>&1 || true
            command -v rc-service >/dev/null 2>&1 && rc-service dcron start >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

install_issued_cert() {
    local main_domain="$1"
    # 停用此前指向同一 Xray 证书路径的旧域名托管，防止 --cron 续期时反向覆盖当前证书
    local old_conf old_dom
    for old_conf in "${ACME_HOME}"/*/*.conf; do
        [ -f "$old_conf" ] || continue
        old_dom=$(basename "$(dirname "$old_conf")" | sed -E 's/_ecc$//')
        [ "$old_dom" = "$main_domain" ] && continue
        if grep -qE "Le_RealFullChainPath=['\"]?${CERT_FILE}['\"]?" "$old_conf" 2>/dev/null; then
            "$ACME_SH" --home "$ACME_HOME" --remove -d "$old_dom" --ecc >/dev/null 2>&1 || \
                "$ACME_SH" --home "$ACME_HOME" --remove -d "$old_dom" >/dev/null 2>&1 || true
        fi
    done

    mkdir -p "$CERT_OUT_DIR"
    if ! "$ACME_SH" --home "$ACME_HOME" --install-cert -d "$main_domain" --ecc \
        --fullchain-file "$CERT_FILE" \
        --key-file "$KEY_FILE" \
        --reloadcmd "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; if [ -x /usr/local/bin/xm ]; then /usr/local/bin/xm reload-xray >/dev/null 2>&1; elif [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then systemctl restart xray >/dev/null 2>&1; elif command -v rc-service >/dev/null 2>&1; then rc-service xray restart >/dev/null 2>&1; elif [ -x /etc/xray/container-watchdog.sh ]; then pkill -x xray >/dev/null 2>&1; sleep 1; /etc/xray/container-watchdog.sh >/dev/null 2>&1; fi || true"; then
        log_err "❌ acme.sh 安装证书文件失败！"
        return 1
    fi

    chmod 644 "$CERT_FILE"
    chmod 600 "$KEY_FILE"

    if [ ! -s "$CERT_FILE" ] || [ ! -s "$KEY_FILE" ] || ! is_cert_key_pair_usable "$CERT_FILE" "$KEY_FILE" 0; then
        log_err "❌ 证书文件安装失败或公私钥校验未通过！"
        return 1
    fi

    ensure_cert_renew_timer || true

    echo -e "${GREEN}==================================================${PLAIN}"
    echo -e "${GREEN}🎉 SSL 证书申请与安装成功！${PLAIN}"
    echo -e "  - 证书域名 : ${CYAN}${main_domain}${PLAIN}"
    echo -e "  - 公钥路径 : ${CYAN}${CERT_FILE}${PLAIN}"
    echo -e "  - 私钥路径 : ${CYAN}${KEY_FILE}${PLAIN}"
    echo -e "  - 有效期限 : $(openssl x509 -in "$CERT_FILE" -noout -enddate 2>/dev/null | cut -d= -f2)"
    echo -e "  - 自动续期 : 已配置 6 小时周期自动续期守护 (xray-cert-renew.timer / cron)"
    echo -e "${GREEN}==================================================${PLAIN}"
}

run_acme_issue() {
    local domain="$1"
    shift
    local -a hook_args=()
    local is_standalone=0 _a
    for _a in "$@"; do
        [ "$_a" = "--standalone" ] && is_standalone=1
    done
    if [ "$is_standalone" -eq 1 ]; then
        if [ -z "$PORT80_PRE_HOOK_CMD" ] && [ -x "${PORT80_HOOK_SCRIPT:-${CERT_OUT_DIR}/acme-port80-hook.sh}" ]; then
            PORT80_PRE_HOOK_CMD="${PORT80_HOOK_SCRIPT:-${CERT_OUT_DIR}/acme-port80-hook.sh} pre"
            PORT80_POST_HOOK_CMD="${PORT80_HOOK_SCRIPT:-${CERT_OUT_DIR}/acme-port80-hook.sh} post"
        fi
        if [ -n "$PORT80_PRE_HOOK_CMD" ] && [ -n "$PORT80_POST_HOOK_CMD" ]; then
            hook_args=(
                --pre-hook "$PORT80_PRE_HOOK_CMD"
                --post-hook "$PORT80_POST_HOOK_CMD"
            )
        fi
    fi
    local rc=0
    "$ACME_SH" --home "$ACME_HOME" --issue "${hook_args[@]}" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        if install_issued_cert "$domain"; then
            return 0
        fi
        return 1
    elif [ "$rc" -eq 2 ]; then
        log_info "ℹ️ 检测到 ${domain} 在 acme.sh 中已有未到期有效证书，直接安装并应用！"
        if install_issued_cert "$domain"; then
            return 0
        fi
        return 1
    fi
    return "$rc"
}

issue_standalone_domain() {
    ensure_acme_installed
    get_vps_ips

    local domain
    while true; do
        read_tty -p "请输入已解析到本机 IP 的域名 (如 node.example.com，输入裸 IP 将自动切换短期 IP 证书): " domain || return 1
        domain=$(sanitize_cert_target_input "$domain")
        if is_valid_ip_addr "$domain"; then
            log_warn "💡 检测到输入为裸 IP 地址 (${domain})，已自动切换至 Let's Encrypt 短期 IP 证书 (HTTP-01 shortlived) 签发模式..."
            issue_standalone_ip "$domain"
            return $?
        fi
        if [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            break
        fi
        log_err "❌ 域名格式无效（80 端口模式不支持通配符 *，请使用模式 2 申请泛域名）！"
    done

    resolve_domain_ips "$domain"
    log_info ">>> 本机公网 IPv4: ${VPS_V4:-无} | IPv6: ${VPS_V6:-无}"
    log_info ">>> 域名解析 IPv4: ${DOM_V4:-无} | IPv6: ${DOM_V6:-无}"

    local listen_v6=false v4_match=false v6_match=false
    if [ -n "$VPS_V4" ] && [ "$DOM_V4" = "$VPS_V4" ]; then
        log_ok "✅ 域名 IPv4 解析与本机一致。"
        v4_match=true
    fi
    if [ -n "$VPS_V6" ] && [ -n "$DOM_V6" ]; then
        local _canon_vps6 _canon_dom6
        _canon_vps6=$(awk -v ip="$VPS_V6" 'BEGIN{ip=tolower(ip);gsub(/[\[\] \t\r\n]/,"",ip);n=split(ip,h,"::");n1=(h[1]==""?0:split(h[1],L,":"));n2=(n>1&&h[2]!=""?split(h[2],R,":"):0);z=(n>1?8-n1-n2:0);o="";for(i=1;i<=n1;i++)o=o (o==""?"":":") sprintf("%04s",L[i]);for(i=1;i<=z;i++)o=o (o==""?"":":") "0000";for(i=1;i<=n2;i++)o=o (o==""?"":":") sprintf("%04s",R[i]);gsub(/ /,"0",o);print o}')
        _canon_dom6=$(awk -v ip="$DOM_V6" 'BEGIN{ip=tolower(ip);gsub(/[\[\] \t\r\n]/,"",ip);n=split(ip,h,"::");n1=(h[1]==""?0:split(h[1],L,":"));n2=(n>1&&h[2]!=""?split(h[2],R,":"):0);z=(n>1?8-n1-n2:0);o="";for(i=1;i<=n1;i++)o=o (o==""?"":":") sprintf("%04s",L[i]);for(i=1;i<=z;i++)o=o (o==""?"":":") "0000";for(i=1;i<=n2;i++)o=o (o==""?"":":") sprintf("%04s",R[i]);gsub(/ /,"0",o);print o}')
        if [ -n "$_canon_vps6" ] && [ "$_canon_vps6" = "$_canon_dom6" ]; then
            log_ok "✅ 域名 IPv6 解析与本机一致（将启用 IPv6 监听）。"
            v6_match=true
            listen_v6=true
        fi
    fi
    if [ "$v4_match" = "true" ] && [ -n "$DOM_V6" ] && [ "$v6_match" != "true" ]; then
        log_warn "⚠️ 注意：域名 IPv4 已指向本机，但检测到 AAAA (IPv6: ${DOM_V6}) 与本机 IPv6 (${VPS_V6:-无}) 不一致！"
        log_warn "💡 Let's Encrypt 会优先通过 AAAA (IPv6) 验证 80 端口，若该 AAAA 并非本机或开启了 CDN 代理会导致验证失败。"
        local cont_v6
        read_tty -p "是否仍要继续尝试签发？(y/n): " cont_v6
        [[ "$cont_v6" == "y" || "$cont_v6" == "Y" ]] || return 1
    elif [ "$v4_match" != "true" ] && [ "$v6_match" != "true" ]; then
        log_warn "⚠️ 域名当前解析 IP 与本机公网 IP 不一致（若开启了 Cloudflare 小黄云代理，请先改为仅 DNS/灰云）。"
        local cont
        read_tty -p "是否仍要强制尝试签发？(y/n): " cont
        [[ "$cont" == "y" || "$cont" == "Y" ]] || return 1
        [ -n "$VPS_V6" ] && listen_v6=true
    fi

    prepare_port_80 || return 1

    local extra_flags=""
    [ "$listen_v6" = "true" ] && extra_flags="--listen-v6"

    local issue_rc=0
    run_acme_issue "$domain" -d "$domain" --standalone -k ec-384 --server letsencrypt $extra_flags || issue_rc=$?
    restore_stopped_web_svcs
    if [ "$issue_rc" -ne 0 ]; then
        log_err "❌ 域名证书签发失败（详见上方 acme.sh 输出）！请检查：1) 80 端口公网入站防火墙是否放行；2) 域名解析是否关闭 CDN 小黄云并指向本机；3) 是否触发 Let's Encrypt 速率限制。"
        return 1
    fi
}

issue_dns_api() {
    ensure_acme_installed

    local domain
    while true; do
        read_tty -p "请输入域名 (支持单域名如 node.example.com 或泛域名 *.example.com): " domain || return 1
        domain=$(sanitize_cert_target_input "$domain")
        if is_valid_ip_addr "$domain"; then
            log_warn "💡 检测到输入为裸 IP 地址 (${domain})，DNS API 模式不适用于裸 IP，已自动切换至 HTTP-01 短期 IP 证书签发模式..."
            issue_standalone_ip "$domain"
            return $?
        fi
        if [[ "$domain" =~ ^(\*\.)?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
            break
        fi
        log_err "❌ 域名格式无效！"
    done

    echo -e "${CYAN}请选择 DNS 解析托管服务商（DNS 验证无需开放 80 端口，CF 可全程开启小黄云）：${PLAIN}"
    echo -e "  1) Cloudflare (推荐)"
    echo -e "  2) 腾讯云 DNSPod"
    echo -e "  3) 阿里云 Aliyun DNS"
    local dns_choice dns_type=""
    read_tty -p "请选择 [1-3]: " dns_choice
    case "$dns_choice" in
        1)
            dns_type="dns_cf"
            echo -e "  1) Cloudflare API Token (推荐，需 Zone:DNS:Edit 权限)"
            echo -e "  2) Cloudflare Global API Key + 登录邮箱"
            local cf_auth
            read_tty -p "请选择认证方式 [1-2]: " cf_auth
            if [ "$cf_auth" = "1" ]; then
                read_tty -p "请输入 Cloudflare API Token (CF_Token): " CF_Token
                read_tty -p "请输入 Cloudflare Account ID (CF_Account_ID，可回车跳过若使用 Zone Token): " CF_Account_ID
                CF_Token=$(echo "${CF_Token:-}" | tr -d ' \t\r\n')
                CF_Account_ID=$(echo "${CF_Account_ID:-}" | tr -d ' \t\r\n')
                [ -z "$CF_Token" ] && { log_err "❌ Cloudflare API Token 不能为空！"; return 1; }
                export CF_Token
                [ -n "$CF_Account_ID" ] && export CF_Account_ID
            else
                read_tty -p "请输入 Cloudflare 登录邮箱 (CF_Email): " CF_Email
                read_tty -p "请输入 Cloudflare Global API Key (CF_Key): " CF_Key
                CF_Email=$(echo "${CF_Email:-}" | tr -d ' \t\r\n')
                CF_Key=$(echo "${CF_Key:-}" | tr -d ' \t\r\n')
                { [ -z "$CF_Email" ] || [ -z "$CF_Key" ]; } && { log_err "❌ CF_Email 与 CF_Key 均不能为空！"; return 1; }
                export CF_Email CF_Key
            fi
            ;;
        2)
            dns_type="dns_dp"
            read_tty -p "请输入 DNSPod DP_Id: " DP_Id
            read_tty -p "请输入 DNSPod DP_Key: " DP_Key
            DP_Id=$(echo "${DP_Id:-}" | tr -d ' \t\r\n')
            DP_Key=$(echo "${DP_Key:-}" | tr -d ' \t\r\n')
            { [ -z "$DP_Id" ] || [ -z "$DP_Key" ]; } && { log_err "❌ DNSPod DP_Id 与 DP_Key 均不能为空！"; return 1; }
            export DP_Id DP_Key
            ;;
        3)
            dns_type="dns_ali"
            read_tty -p "请输入 Aliyun Ali_Key: " Ali_Key
            read_tty -p "请输入 Aliyun Ali_Secret: " Ali_Secret
            Ali_Key=$(echo "${Ali_Key:-}" | tr -d ' \t\r\n')
            Ali_Secret=$(echo "${Ali_Secret:-}" | tr -d ' \t\r\n')
            { [ -z "$Ali_Key" ] || [ -z "$Ali_Secret" ]; } && { log_err "❌ Aliyun Ali_Key 与 Ali_Secret 均不能为空！"; return 1; }
            export Ali_Key Ali_Secret
            ;;
        *)
            log_err "❌ 无效选项！"
            return 1
            ;;
    esac

    local domain_args=(-d "$domain")
    if [[ "$domain" == \*.* ]]; then
        local apex="${domain#\*.}"
        domain_args=(-d "$apex" -d "$domain")
        log_info ">>> 检测到泛域名，将同时签发 ${apex} 与 ${domain}（SAN 将优先匹配根域以兼容直连与 CDN 节点）。"
    fi

    local main_d="$domain"
    [[ "$domain" == \*.* ]] && main_d="${domain#\*.}"
    if ! run_acme_issue "$main_d" --dns "$dns_type" "${domain_args[@]}" -k ec-384 --server letsencrypt; then
        log_err "❌ DNS API 证书签发失败！请核对 API 密钥权限与域名归属。"
        return 1
    fi
}

is_valid_ip_addr() {
    local ip="$1" o
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS='.'
        for o in $ip; do
            [ "$o" -ge 0 ] && [ "$o" -le 255 ] || return 1
        done
        return 0
    fi
    [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]] && [[ "$ip" != *:::* ]] && [ "${#ip}" -ge 2 ]
}

issue_standalone_ip() {
    local pre_ip="${1:-}"
    ensure_acme_installed
    local target_ip=""
    if [ -n "$pre_ip" ]; then
        target_ip=$(sanitize_cert_target_input "$pre_ip")
    else
        get_vps_ips
        local default_ip="${VPS_V4:-$VPS_V6}"
        log_info ">>> 本机公网 IPv4: ${VPS_V4:-无} | IPv6: ${VPS_V6:-无}"
        log_warn "💡 提示：Let's Encrypt 短期 IP 证书 (~6天有效期，每6小时自动续期) 仅可用于直连节点，不能用于 Cloudflare CDN 优选节点。"

        read_tty -p "请输入要申请证书的公网 IP [默认 ${default_ip}]: " target_ip
        target_ip=$(sanitize_cert_target_input "$target_ip")
        [ -z "$target_ip" ] && target_ip="$default_ip"
    fi
    [ -z "$target_ip" ] && { log_err "❌ 未能检测到本机公网 IP！"; return 1; }
    if ! is_valid_ip_addr "$target_ip"; then
        log_err "❌ IP 地址格式无效: ${target_ip}"
        return 1
    fi

    prepare_port_80 || return 1

    local extra_flags=""
    [[ "$target_ip" == *:* ]] && extra_flags="--listen-v6"

    local issue_rc=0
    run_acme_issue "$target_ip" -d "$target_ip" --standalone -k ec-384 --server letsencrypt --cert-profile shortlived --days 3 $extra_flags || issue_rc=$?
    restore_stopped_web_svcs
    if [ "$issue_rc" -ne 0 ]; then
        log_err "❌ IP 证书签发失败，请确认 80 端口公网可达且未触发速率限制。"
        return 1
    fi
}

show_cert_status() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}              SSL 证书状态检查                    ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    local active_cert=""
    if [ -f "$XRAY_CONFIG" ] && command -v jq >/dev/null 2>&1; then
        active_cert=$(jq -r '.inbounds[]? | .streamSettings.tlsSettings.certificates[0].certificateFile // empty' "$XRAY_CONFIG" 2>/dev/null | head -n1 || true)
    fi
    [ -z "$active_cert" ] && [ -f "$CERT_FILE" ] && active_cert="$CERT_FILE"

    if [ -n "$active_cert" ] && [ -f "$active_cert" ]; then
        echo -e "  当前证书路径 : ${CYAN}${active_cert}${PLAIN}"
        echo -e "  证书主题     : $(openssl x509 -in "$active_cert" -noout -subject 2>/dev/null || echo '未知')"
        echo -e "  SAN 扩展域名 : $(openssl x509 -in "$active_cert" -noout -ext subjectAltName 2>/dev/null | tr '\n' ' ' | sed 's/X509v3 Subject Alternative Name://')"
        echo -e "  过期时间     : ${GREEN}$(openssl x509 -in "$active_cert" -noout -enddate 2>/dev/null | cut -d= -f2)${PLAIN}"
    else
        echo -e "  ${YELLOW}⚠️ 当前未检测到已安装证书。${PLAIN}"
    fi

    if [ -x "$ACME_SH" ]; then
        echo -e "\n${CYAN}>>> acme.sh 托管列表 (${ACME_HOME})：${PLAIN}"
        "$ACME_SH" --home "$ACME_HOME" --list
    else
        echo -e "\n  acme.sh 状态 : ${YELLOW}未安装${PLAIN}"
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

renew_certs() {
    if [ ! -x "$ACME_SH" ]; then
        log_err "❌ 未检测到 acme.sh，请先申请证书！"
        return 1
    fi
    if command -v crontab >/dev/null 2>&1 && ! _has_active_acme_cronjob; then
        "$ACME_SH" --install-cronjob --home "$ACME_HOME" >/dev/null 2>&1 || true
    fi
    ensure_cert_renew_timer || true
    log_info ">>> 正在强制触发 acme.sh 证书续期检查..."
    "$ACME_SH" --home "$ACME_HOME" --cron --force
}

issue_menu() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}       官方 acme.sh 免费 SSL 证书申请向导         ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e " ${GREEN}1.${PLAIN} HTTP-01 独立 80 端口申请域名证书 (需关闭 CF 小黄云，单域名)"
    echo -e " ${GREEN}2.${PLAIN} DNS API 申请域名/泛域名证书 (无需 80 端口，支持 CF/DNSPod/阿里云)"
    echo -e " ${GREEN}3.${PLAIN} HTTP-01 独立 80 端口申请 IP 证书 (无需域名，仅用于直连节点)"
    echo -e " ${YELLOW}0.${PLAIN} 返回/取消"
    echo -e "${BLUE}==================================================${PLAIN}"
    local c
    read_tty -p "请选择申请方式 [0-3]: " c
    case "$c" in
        1) issue_standalone_domain ;;
        2) issue_dns_api ;;
        3) issue_standalone_ip ;;
        0) return 1 ;;
        *) log_err "输入无效！"; return 1 ;;
    esac
}

manage_menu() {
    while true; do
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}           SSL 证书管理 (官方 acme.sh)            ${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 查看当前证书状态与到期时间"
        echo -e " ${GREEN}2.${PLAIN} 申请 / 更换 SSL 证书"
        echo -e " ${GREEN}3.${PLAIN} 立即检查/强制续期所有托管证书"
        echo -e " ${YELLOW}0.${PLAIN} 退出"
        echo -e "${BLUE}==================================================${PLAIN}"
        local choice
        read_tty -p "请输入选项 [0-3]: " choice || return 0
        case "$choice" in
            1) show_cert_status ;;
            2) issue_menu || true ;;
            3) renew_certs || true ;;
            0) return 0 ;;
            *) log_err "输入无效！" ;;
        esac
    done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        help|-h|--help) install_cert_print_help ;;
        issue) issue_menu ;;
        standalone) issue_standalone_domain ;;
        dns) issue_dns_api ;;
        ip) shift; issue_standalone_ip "${1:-}" ;;
        status) show_cert_status ;;
        renew) renew_certs ;;
        ensure-timer) shift; ensure_cert_renew_timer "$@" ;;
        *) manage_menu ;;
    esac
fi
