#!/bin/bash
# xm 模块: Xray 内核升级、GeoSite/GeoIP 规则库更新与定时计划任务

: "${RED:=\033[31m}"
: "${GREEN:=\033[32m}"
: "${YELLOW:=\033[33m}"
: "${BLUE:=\033[34m}"
: "${CYAN:=\033[36m}"
: "${PLAIN:=\033[0m}"
: "${XRAY_BIN:=/usr/local/bin/xray}"
: "${XRAY_ASSET_DIR:=/usr/local/share/xray}"
: "${CONFIG:=/etc/xray/config.json}"
: "${GEO_REPO_URL:=https://github.com/Loyalsoldier/v2ray-rules-dat}"
: "${GEO_DEFAULT_HOUR:=23}"
: "${GEO_TIMER:=/etc/systemd/system/xray-geo-update.timer}"
: "${GEO_SERVICE:=/etc/systemd/system/xray-geo-update.service}"
: "${GEO_LOG:=/var/log/xray-geo-update.log}"
: "${GEO_CRON_TAG:=# xray-xhttp-warp-geo-update}"
: "${GEO_CRON_CONF:=/etc/xray/geo_cron.conf}"

if ! declare -F is_systemd >/dev/null 2>&1; then
    is_systemd() {
        [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]
    }
fi

if ! declare -F read_tty >/dev/null 2>&1; then
    read_tty() {
        if [ ! -t 0 ] && ( : </dev/tty ) 2>/dev/null; then
            read "$@" </dev/tty
        else
            read "$@"
        fi
    }
fi

_geo_core_sha256() {
    local file="$1"
    if declare -F compute_sha256 >/dev/null 2>&1; then
        compute_sha256 "$file" | tr -d ' \t\r\n' | tr '[:upper:]' '[:lower:]'
        return 0
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print tolower($1)}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" | awk '{print tolower($NF)}'
    else
        printf ''
    fi
}

_geo_core_extract_dgst_sha256() {
    local dgst_file="$1"
    [ -s "$dgst_file" ] || return 0
    LC_ALL=C awk '
        toupper($0) ~ /^SHA2?-?256[[:space:]]*=/ {
            line = $0
            sub(/^[^=]*=[[:space:]]*/, "", line)
            gsub(/[[:space:]\r\n]/, "", line)
            if (line ~ /^[0-9A-Fa-f]{64}$/) {
                print tolower(line)
                exit 0
            }
        }
    ' "$dgst_file" 2>/dev/null || true
}

_geo_core_was_xray_running() {
    if declare -F is_systemd >/dev/null 2>&1 && is_systemd; then
        systemctl is-active --quiet xray 2>/dev/null
        return $?
    fi
    if [ -n "${XM_STOPPED_FLAG:-}" ] && [ -f "$XM_STOPPED_FLAG" ]; then
        return 1
    fi
    if [ -n "${XM_ETC_DIR:-}" ] && [ -f "${XM_ETC_DIR}/.stopped" ]; then
        return 1
    fi
    if [ -n "${CONFIG:-}" ] && [ -f "$(dirname "$CONFIG")/.stopped" ]; then
        return 1
    fi
    if [ "${CONFIG:-/etc/xray/config.json}" = "/etc/xray/config.json" ] && [ -f "/etc/xray/.stopped" ]; then
        return 1
    fi
    if declare -F _core_is_xray_running_non_systemd >/dev/null 2>&1; then
        _core_is_xray_running_non_systemd
        return $?
    fi
    if declare -F is_proc_alive >/dev/null 2>&1; then
        is_proc_alive xray
        return $?
    fi
    pgrep -x xray >/dev/null 2>&1
}

_geo_core_map_arch_zip() {
    local arch="${1:-$(uname -m)}"
    case "$arch" in
        x86_64|amd64)        printf 'Xray-linux-64.zip' ;;
        aarch64|arm64)       printf 'Xray-linux-arm64-v8a.zip' ;;
        armv8l|armv7l|armv7) printf 'Xray-linux-arm32-v7a.zip' ;;
        armv6l|armv6)        printf 'Xray-linux-arm32-v6.zip' ;;
        i386|i686|x86)       printf 'Xray-linux-32.zip' ;;
        riscv64)             printf 'Xray-linux-riscv64.zip' ;;
        *)                   return 1 ;;
    esac
}

upgrade_core() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm update-core"
            return 0
            ;;
    esac
    echo -e "${CYAN}>>> 正在检查官方最新 Xray 内核版本...${PLAIN}"
    local arch zip_name cur_ver="" latest_tag="" was_running=0
    arch="${XM_TEST_ARCH:-$(uname -m)}"
    if ! zip_name=$(_geo_core_map_arch_zip "$arch"); then
        echo -e "${RED}❌ 不支持的 CPU 架构: ${arch}${PLAIN}"
        return 1
    fi

    if _geo_core_was_xray_running; then
        was_running=1
    fi

    if [ -x "$XRAY_BIN" ]; then
        cur_ver=$("$XRAY_BIN" version 2>/dev/null | head -n1 | awk '{print $2}' | tr -d '\r\n' || true)
    fi
    local api_url="${XRAY_CORE_RELEASE_API_URL:-https://api.github.com/repos/XTLS/Xray-core/releases/latest}"
    local latest_url="${XRAY_CORE_RELEASE_LATEST_URL:-https://github.com/XTLS/Xray-core/releases/latest}"
    local base_url="${XRAY_CORE_DOWNLOAD_BASE_URL:-https://github.com/XTLS/Xray-core/releases/latest/download}"

    if [ -n "${XRAY_CORE_TARGET_TAG:-}" ]; then
        latest_tag="$XRAY_CORE_TARGET_TAG"
    else
        latest_tag=$(curl -fsSL --connect-timeout 10 "$api_url" 2>/dev/null | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n1 | cut -d'"' -f4 || true)
        if [ -z "$latest_tag" ]; then
            latest_tag=$(curl -fsSI -o /dev/null -w '%{url_effective}' -L --connect-timeout 10 "$latest_url" 2>/dev/null | sed -nE 's#.*/tag/(v?[0-9][^/?#[:space:]]+).*#\1#p' | tr -d '\r\n' || true)
        fi
    fi

    if [ -n "$cur_ver" ] && [ -n "$latest_tag" ] && [ "v${cur_ver#v}" = "v${latest_tag#v}" ]; then
        echo -e "${GREEN}✅ 当前已是最新版 Xray (${cur_ver})，无需重复升级！${PLAIN}"
        if declare -F load_tunnel_meta >/dev/null 2>&1; then load_tunnel_meta; fi
        if [ "$was_running" -eq 1 ] && declare -F is_tunnel_active >/dev/null 2>&1 && is_tunnel_active && [ -n "${CF_BIN:-}" ] && [ -x "${CF_BIN:-}" ] && declare -F upgrade_cloudflared >/dev/null 2>&1; then
            upgrade_cloudflared || true
        fi
        return 0
    fi

    local tmp_dir zip_file dgst_file expected="" actual="" new_bin="" prev_bin="${XRAY_BIN}.prev.$$" had_prev=0
    tmp_dir=$(mktemp -d)
    zip_file="${tmp_dir}/${zip_name}"
    dgst_file="${zip_file}.dgst"

    if ! curl -fsSL --connect-timeout 15 --retry 3 "${base_url}/${zip_name}" -o "$zip_file" || [ ! -s "$zip_file" ]; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 下载 Xray 内核安装包 (${zip_name}) 失败！${PLAIN}"
        return 1
    fi
    if ! curl -fsSL --connect-timeout 15 --retry 3 "${base_url}/${zip_name}.dgst" -o "$dgst_file" || [ ! -s "$dgst_file" ]; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 下载官方 SHA256 校验文件 (${zip_name}.dgst) 失败，已拒绝未校验升级！${PLAIN}"
        return 1
    fi

    expected=$(_geo_core_extract_dgst_sha256 "$dgst_file")
    actual=$(_geo_core_sha256 "$zip_file")
    if [ -z "$expected" ] || [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 官方校验文件 (${zip_name}.dgst) 未包含有效 SHA256 摘要，已放弃升级！${PLAIN}"
        return 1
    fi
    if [ -z "$actual" ] || [ "$expected" != "$actual" ]; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ Xray 安装包 SHA256 校验失败 (期望: ${expected} != 实际: ${actual:-空})，已放弃升级！${PLAIN}"
        return 1
    fi

    if ! unzip -qo "$zip_file" xray -d "$tmp_dir" || [ ! -s "${tmp_dir}/xray" ]; then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 解压 Xray 安装包失败！${PLAIN}"
        return 1
    fi

    # Stage in target binary directory (not /tmp) so /tmp mounted with noexec never blocks pre-flight execution
    mkdir -p "$(dirname "$XRAY_BIN")"
    if ! new_bin=$(umask 077 && mktemp "${XRAY_BIN}.new.XXXXXX"); then
        rm -rf "$tmp_dir"
        echo -e "${RED}❌ 无法在目标目录 ($(dirname "$XRAY_BIN")) 创建临时内核文件！${PLAIN}"
        return 1
    fi
    if ! cp -f "${tmp_dir}/xray" "$new_bin"; then
        rm -rf "$tmp_dir"
        rm -f "$new_bin"
        echo -e "${RED}❌ 写入临时内核文件失败！${PLAIN}"
        return 1
    fi
    rm -rf "$tmp_dir"
    chmod 700 "$new_bin"

    if ! "$new_bin" version >/dev/null 2>&1; then
        rm -f "$new_bin"
        echo -e "${RED}❌ 新版 Xray 内核二进制无法在当前系统执行 (version 自检失败)，已放弃升级！${PLAIN}"
        return 1
    fi

    if [ -f "$CONFIG" ]; then
        if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$new_bin" run -test -config "$CONFIG" >/dev/null 2>&1; then
            echo -e "${RED}❌ 新版 Xray 与当前配置 ($CONFIG) 不兼容，已放弃升级以保留现网可用！${PLAIN}"
            XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$new_bin" run -test -config "$CONFIG" || true
            rm -f "$new_bin"
            return 1
        fi
    fi

    if [ -f "$XRAY_BIN" ]; then
        if cp -fp "$XRAY_BIN" "$prev_bin" 2>/dev/null || cp -f "$XRAY_BIN" "$prev_bin" 2>/dev/null; then
            had_prev=1
        fi
    fi

    chmod 755 "$new_bin"
    if ! mv -f "$new_bin" "$XRAY_BIN"; then
        rm -f "$new_bin" "$prev_bin" 2>/dev/null || true
        echo -e "${RED}❌ 原子替换 Xray 内核文件 ($XRAY_BIN) 失败！${PLAIN}"
        return 1
    fi

    if [ "$was_running" -eq 1 ]; then
        if ! restart_xray_only; then
            echo -e "${RED}❌ 新版 Xray 内核运行期启动失败！${PLAIN}"
            if [ "$had_prev" -eq 1 ] && [ -f "$prev_bin" ]; then
                echo -e "${YELLOW}>>> 正在自动回滚至升级前的旧版 Xray 内核二进制...${PLAIN}"
                chmod 755 "$prev_bin" 2>/dev/null || true
                mv -f "$prev_bin" "$XRAY_BIN"
                if restart_xray_only; then
                    echo -e "${GREEN}✅ 已自动恢复旧版 Xray 内核并重新拉起服务在线！${PLAIN}"
                else
                    echo -e "${RED}❌ 旧版 Xray 回滚后重启仍异常，请执行 xm log 检查运行日志！${PLAIN}"
                fi
            fi
            rm -f "$prev_bin" 2>/dev/null || true
            return 1
        fi
    else
        echo -e "${CYAN}ℹ️ 检测到升级前 Xray 处于停止状态，已完成内核二进制更新并保持停止状态（需要时请执行 xm start）。${PLAIN}"
    fi

    rm -f "$prev_bin" 2>/dev/null || true
    echo -e "${GREEN}✅ Xray 内核升级完成！当前版本：${PLAIN}"
    "$XRAY_BIN" version | head -n1
    if declare -F load_tunnel_meta >/dev/null 2>&1; then load_tunnel_meta; fi
    if [ "$was_running" -eq 1 ] && declare -F is_tunnel_active >/dev/null 2>&1 && is_tunnel_active && [ -n "${CF_BIN:-}" ] && [ -x "${CF_BIN:-}" ] && declare -F upgrade_cloudflared >/dev/null 2>&1; then
        upgrade_cloudflared || true
    fi
    return 0
}

_truncate_geo_log_if_needed() {
    local log_file="${GEO_LOG:-/var/log/xray-geo-update.log}" log_sz=0 tmp_log=""
    [ -f "$log_file" ] || return 0
    log_sz=$(wc -c < "$log_file" 2>/dev/null | tr -d ' \t\r\n' || echo 0)
    if [[ "$log_sz" =~ ^[0-9]+$ ]] && [ "$log_sz" -gt 1048576 ]; then
        tmp_log=$(umask 077 && mktemp "${log_file}.XXXXXX" 2>/dev/null || true)
        if [ -n "$tmp_log" ]; then
            tail -c 262144 "$log_file" > "$tmp_log" 2>/dev/null || true
            chmod 600 "$tmp_log" 2>/dev/null || true
            mv -f "$tmp_log" "$log_file" 2>/dev/null || rm -f "$tmp_log"
        fi
    fi
}

upgrade_geo() {
    case "${1:-}" in
        help|-h|--help)
            echo "用法: xm update-geo"
            return 0
            ;;
    esac
    _truncate_geo_log_if_needed
    echo -e "${CYAN}>>> 正在安全检查并升级 geosite.dat 与 geoip.dat 规则库...${PLAIN}"
    echo -e "  规则来源 : ${CYAN}${GEO_REPO_URL}${PLAIN}"
    mkdir -p "$XRAY_ASSET_DIR"
    chmod 755 "$XRAY_ASSET_DIR" 2>/dev/null || true

    local file new_file sum_file prev_file expected="" cur_sha="" actual=""
    local updated=0 was_running=0 had_prev_geosite=0 had_prev_geoip=0
    local dl_base="${GEO_DOWNLOAD_BASE_URL:-${GEO_REPO_URL}/releases/latest/download}"
    local cdn_base="${GEO_CDN_BASE_URL:-https://fastly.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release}"

    _cleanup_geo_staged() {
        rm -f "${XRAY_ASSET_DIR}/.geosite.dat.new.$$" "${XRAY_ASSET_DIR}/.geoip.dat.new.$$" \
              "${XRAY_ASSET_DIR}/.geosite.dat.sha256sum.$$" "${XRAY_ASSET_DIR}/.geoip.dat.sha256sum.$$" 2>/dev/null || true
    }

    _revert_geo_prev() {
        if [ -f "${XRAY_ASSET_DIR}/.geosite.dat.prev.$$" ]; then
            chmod 644 "${XRAY_ASSET_DIR}/.geosite.dat.prev.$$" 2>/dev/null || true
            mv -f "${XRAY_ASSET_DIR}/.geosite.dat.prev.$$" "${XRAY_ASSET_DIR}/geosite.dat" 2>/dev/null || true
        elif [ "$had_prev_geosite" -eq 0 ] && [ -f "${XRAY_ASSET_DIR}/.geosite.dat.swapped.$$" ]; then
            rm -f "${XRAY_ASSET_DIR}/geosite.dat" 2>/dev/null || true
        fi
        if [ -f "${XRAY_ASSET_DIR}/.geoip.dat.prev.$$" ]; then
            chmod 644 "${XRAY_ASSET_DIR}/.geoip.dat.prev.$$" 2>/dev/null || true
            mv -f "${XRAY_ASSET_DIR}/.geoip.dat.prev.$$" "${XRAY_ASSET_DIR}/geoip.dat" 2>/dev/null || true
        elif [ "$had_prev_geoip" -eq 0 ] && [ -f "${XRAY_ASSET_DIR}/.geoip.dat.swapped.$$" ]; then
            rm -f "${XRAY_ASSET_DIR}/geoip.dat" 2>/dev/null || true
        fi
        rm -f "${XRAY_ASSET_DIR}/.geosite.dat.prev.$$" "${XRAY_ASSET_DIR}/.geoip.dat.prev.$$" \
              "${XRAY_ASSET_DIR}/.geosite.dat.swapped.$$" "${XRAY_ASSET_DIR}/.geoip.dat.swapped.$$" 2>/dev/null || true
        _cleanup_geo_staged
    }

    for file in geosite.dat geoip.dat; do
        new_file="${XRAY_ASSET_DIR}/.${file}.new.$$"
        sum_file="${XRAY_ASSET_DIR}/.${file}.sha256sum.$$"
        expected=""
        local gh_url="${dl_base}/${file}"
        local cdn_url="${cdn_base}/${file}"

        if curl -fsSL --connect-timeout 10 "${gh_url}.sha256sum" -o "$sum_file" 2>/dev/null || \
           curl -fsSL --connect-timeout 10 "${cdn_url}.sha256sum" -o "$sum_file" 2>/dev/null; then
            expected=$(LC_ALL=C awk '{gsub(/\r/, ""); if ($1 ~ /^[0-9A-Fa-f]{64}$/) {print tolower($1); exit}}' "$sum_file" 2>/dev/null || true)
        fi
        rm -f "$sum_file" 2>/dev/null || true

        if [ -z "$expected" ] || [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
            _cleanup_geo_staged
            unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
            echo -e "${RED}❌ 获取 ${file}.sha256sum 官方校验摘要失败，已保留原有规则库！${PLAIN}"
            return 1
        fi

        if [ -s "${XRAY_ASSET_DIR}/${file}" ]; then
            cur_sha=$(_geo_core_sha256 "${XRAY_ASSET_DIR}/${file}")
            if [ -n "$cur_sha" ] && [ "$cur_sha" = "$expected" ]; then
                echo -e "${GREEN}✅ ${file} 已是最新版本 (SHA256 一致)，跳过下载。${PLAIN}"
                continue
            fi
        fi

        if ! curl -fsSL --connect-timeout 15 --retry 3 "$gh_url" -o "$new_file" && \
           ! curl -fsSL --connect-timeout 15 --retry 3 "$cdn_url" -o "$new_file"; then
            _cleanup_geo_staged
            unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
            echo -e "${RED}❌ 下载 ${file} 失败，已保留原有规则库！${PLAIN}"
            return 1
        fi

        actual=$(_geo_core_sha256 "$new_file")
        if [ -z "$actual" ] || [ "$actual" != "$expected" ]; then
            _cleanup_geo_staged
            unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
            echo -e "${RED}❌ ${file} SHA256 校验失败 (期望: ${expected} != 实际: ${actual:-空})，已放弃覆盖！${PLAIN}"
            return 1
        fi

        chmod 644 "$new_file"
        updated=1
    done

    if [ "$updated" -eq 1 ]; then
        if _geo_core_was_xray_running; then
            was_running=1
        fi
        if [ -f "${XRAY_ASSET_DIR}/geosite.dat" ]; then had_prev_geosite=1; fi
        if [ -f "${XRAY_ASSET_DIR}/geoip.dat" ]; then had_prev_geoip=1; fi

        for file in geosite.dat geoip.dat; do
            new_file="${XRAY_ASSET_DIR}/.${file}.new.$$"
            prev_file="${XRAY_ASSET_DIR}/.${file}.prev.$$"
            [ -s "$new_file" ] || continue
            if [ -f "${XRAY_ASSET_DIR}/${file}" ]; then
                if ! cp -fp "${XRAY_ASSET_DIR}/${file}" "$prev_file" 2>/dev/null && ! cp -f "${XRAY_ASSET_DIR}/${file}" "$prev_file" 2>/dev/null; then
                    _revert_geo_prev
                    unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
                    echo -e "${RED}❌ 创建 ${file} 回滚备份失败，已放弃覆盖！${PLAIN}"
                    return 1
                fi
            fi
            chmod 644 "$new_file"
            if ! mv -f "$new_file" "${XRAY_ASSET_DIR}/${file}"; then
                _revert_geo_prev
                unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
                echo -e "${RED}❌ 原子替换 ${file} 失败，已回滚原有规则库！${PLAIN}"
                return 1
            fi
            chmod 644 "${XRAY_ASSET_DIR}/${file}" 2>/dev/null || true
            : > "${XRAY_ASSET_DIR}/.${file}.swapped.$$" 2>/dev/null || true
        done

        if [ -f "$CONFIG" ] && [ -x "$XRAY_BIN" ]; then
            if ! XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$CONFIG" >/dev/null 2>&1; then
                echo -e "${RED}❌ 新规则库与当前配置 ($CONFIG) 校验不兼容，正在自动回滚至升级前规则库！${PLAIN}"
                XRAY_LOCATION_ASSET="$XRAY_ASSET_DIR" "$XRAY_BIN" run -test -config "$CONFIG" || true
                _revert_geo_prev
                unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
                if [ "$was_running" -eq 1 ] && ! _geo_core_was_xray_running; then
                    restart_xray_only >/dev/null 2>&1 || true
                fi
                _truncate_geo_log_if_needed
                return 1
            fi
        fi

        if [ -f "$CONFIG" ]; then
            if [ "$was_running" -eq 1 ]; then
                if ! restart_xray_only; then
                    echo -e "${RED}❌ 加载新规则库后 Xray 服务重启失败，正在自动回滚至升级前规则库...${PLAIN}"
                    _revert_geo_prev
                    unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
                    if restart_xray_only; then
                        echo -e "${GREEN}✅ 已自动恢复旧版 geosite.dat / geoip.dat 并重新拉起 Xray 在线！${PLAIN}"
                    else
                        echo -e "${RED}❌ 回滚规则库后 Xray 重启仍异常，请执行 xm log 检查运行日志！${PLAIN}"
                    fi
                    _truncate_geo_log_if_needed
                    return 1
                fi
            else
                echo -e "${CYAN}ℹ️ 检测到升级前 Xray 处于停止状态，已完成规则库更新并保持停止状态。${PLAIN}"
            fi
        fi

        rm -f "${XRAY_ASSET_DIR}/.geosite.dat.prev.$$" "${XRAY_ASSET_DIR}/.geoip.dat.prev.$$" \
              "${XRAY_ASSET_DIR}/.geosite.dat.swapped.$$" "${XRAY_ASSET_DIR}/.geoip.dat.swapped.$$" 2>/dev/null || true
        if [ "$XRAY_ASSET_DIR" = "/usr/local/share/xray" ]; then
            for file in geosite.dat geoip.dat; do
                rm -f "/usr/local/bin/${file}" "/etc/xray/${file}" 2>/dev/null || true
            done
        fi
        echo -e "${GREEN}✅ 规则库更新成功！geosite: $(ls -lh "${XRAY_ASSET_DIR}/geosite.dat" 2>/dev/null | awk '{print $5}') | geoip: $(ls -lh "${XRAY_ASSET_DIR}/geoip.dat" 2>/dev/null | awk '{print $5}')${PLAIN}"
    else
        _cleanup_geo_staged
        echo -e "${GREEN}✅ geosite.dat 与 geoip.dat 均已是最新版本，无需重启 Xray！${PLAIN}"
    fi
    unset -f _cleanup_geo_staged _revert_geo_prev 2>/dev/null || true
    _truncate_geo_log_if_needed
    return 0
}

geo_cron_status_str() {
    if is_systemd; then
        if [ -f "$GEO_TIMER" ] && systemctl is-enabled --quiet xray-geo-update.timer 2>/dev/null; then
            local cal
            cal=$(grep -E '^OnCalendar=' "$GEO_TIMER" 2>/dev/null | head -n1 | cut -d'=' -f2-)
            echo "已开启 (Systemd Timer: ${cal:-默认})"
            return 0
        fi
    else
        if command -v crontab >/dev/null 2>&1; then
            local line
            line=$(crontab -l 2>/dev/null | grep -F "$GEO_CRON_TAG" | head -n1 || true)
            if [ -n "$line" ]; then
                local sched
                sched=$(echo "$line" | awk '{print $1, $2, $3, $4, $5}')
                echo "已开启 (Cron: ${sched})"
                return 0
            fi
        fi
    fi
    echo "未开启"
}

convert_cron_to_oncalendar() {
    local expr="$1" m="" h="" dom="" mon="" dow="" extra="" mm hh day
    read -r m h dom mon dow extra <<< "$expr"
    [ -z "$extra" ] || return 1
    [[ "$m" =~ ^[0-9]+$ ]] && [ "$m" -ge 0 ] && [ "$m" -le 59 ] || return 1
    [[ "$h" =~ ^[0-9]+$ ]] && [ "$h" -ge 0 ] && [ "$h" -le 23 ] || return 1
    [ "$mon" = "*" ] || return 1
    mm=$(printf '%02d' "$((10#$m))")
    hh=$(printf '%02d' "$((10#$h))")
    if [ "$dom" = "*" ] && [ "$dow" = "*" ]; then
        echo "*-*-* ${hh}:${mm}:00"
        return 0
    elif [[ "$dom" =~ ^\*/([0-9]+)$ ]] && [ "$dow" = "*" ]; then
        echo "*-*-1/${BASH_REMATCH[1]} ${hh}:${mm}:00"
        return 0
    elif [[ "$dom" =~ ^[0-9]+$ ]] && [ "$dom" -ge 1 ] && [ "$dom" -le 31 ] && [ "$dow" = "*" ]; then
        printf '*-*-%02d %s:%s:00\n' "$((10#$dom))" "$hh" "$mm"
        return 0
    elif [ "$dom" = "*" ] && [[ "$dow" =~ ^[0-7]$ ]]; then
        case "$dow" in
            0|7) day="Sun" ;; 1) day="Mon" ;; 2) day="Tue" ;; 3) day="Wed" ;;
            4) day="Thu" ;; 5) day="Fri" ;; 6) day="Sat" ;;
        esac
        echo "${day} *-*-* ${hh}:${mm}:00"
        return 0
    fi
    return 1
}

save_geo_cron_state() {
    local disabled="${1:-0}"
    mkdir -p "$(dirname "${GEO_CRON_CONF:-/etc/xray/geo_cron.conf}")" 2>/dev/null || true
    cat > "$GEO_CRON_CONF" 2>/dev/null << EOF || true
GEO_CRON_DISABLED="${disabled}"
EOF
    chmod 600 "$GEO_CRON_CONF" 2>/dev/null || true
}

is_geo_schedule_active() {
    if is_systemd; then
        [ -f "$GEO_TIMER" ] && systemctl is-enabled --quiet xray-geo-update.timer 2>/dev/null && return 0
    else
        if command -v crontab >/dev/null 2>&1; then
            crontab -l 2>/dev/null | grep -qF "$GEO_CRON_TAG" && return 0
        fi
    fi
    return 1
}

apply_geo_schedule() {
    local on_cal="$1"
    local cron_expr="$2"
    local desc="${3:-$on_cal}"

    if is_systemd; then
        if command -v systemd-analyze >/dev/null 2>&1; then
            if ! systemd-analyze calendar "$on_cal" >/dev/null 2>&1; then
                echo -e "${RED}❌ 无效的 Systemd OnCalendar 时间表达式: ${on_cal}${PLAIN}"
                echo -e "${YELLOW}💡 示例: '*-*-* 23:00:00' (每天23:00) 或 'Mon *-*-* 23:00:00' (每周一23:00)${PLAIN}"
                return 1
            fi
        fi
        cat > "$GEO_SERVICE" << SERVICE
[Unit]
Description=Xray Geosite & GeoIP Auto-Update (Loyalsoldier/v2ray-rules-dat)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStart=/usr/local/bin/xm update-geo
SERVICE
        cat > "$GEO_TIMER" << TIMER
[Unit]
Description=Scheduled Xray Geosite & GeoIP Auto-Update Timer

[Timer]
OnCalendar=${on_cal}
RandomizedDelaySec=900
Persistent=true

[Install]
WantedBy=timers.target
TIMER
        systemctl daemon-reload
        systemctl enable --now xray-geo-update.timer
        save_geo_cron_state 0
        echo -e "${GREEN}✅ 已开启规则库定时自动更新: ${desc} (OnCalendar: ${on_cal})${PLAIN}"
        systemctl list-timers xray-geo-update.timer --no-pager 2>/dev/null || true
    else
        if [ -z "$cron_expr" ]; then
            echo -e "${RED}❌ 容器环境仅支持标准 5 段 Cron 表达式 (如 '0 23 * * *' 或 '0 23 * * 1')！${PLAIN}"
            return 1
        fi
        if ! command -v crontab >/dev/null 2>&1; then
            echo -e "${CYAN}>>> 正在安装 cron 以支持容器内定时更新...${PLAIN}"
            if command -v apt-get >/dev/null 2>&1; then
                DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cron >/dev/null 2>&1 || true
            elif command -v apk >/dev/null 2>&1; then
                apk add --no-cache dcron >/dev/null 2>&1 || true
            elif command -v dnf >/dev/null 2>&1; then
                dnf install -y cronie >/dev/null 2>&1 || true
            elif command -v yum >/dev/null 2>&1; then
                yum install -y cronie >/dev/null 2>&1 || true
            fi
        fi
        if ! command -v crontab >/dev/null 2>&1; then
            echo -e "${RED}❌ 当前环境缺少 crontab，无法配置定时任务！${PLAIN}"
            return 1
        fi
        local existing
        existing=$(crontab -l 2>/dev/null | grep -vF "$GEO_CRON_TAG" || true)
        {
            if [ -n "$existing" ]; then printf '%s\n' "$existing"; fi
            echo "${cron_expr} PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /usr/local/bin/xm update-geo >> ${GEO_LOG} 2>&1 ${GEO_CRON_TAG}"
        } | crontab -
        pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1 || cron >/dev/null 2>&1 || crond >/dev/null 2>&1 || true
        save_geo_cron_state 0
        echo -e "${GREEN}✅ 已设置规则库 Crontab 定时更新: ${desc} (${cron_expr})${PLAIN}"
        echo -e "  💡 请注意无 Systemd 容器内需确保 cron/crond 后台运行。"
    fi
}

disable_geo_schedule() {
    local quiet="${1:-0}"
    if is_systemd; then
        systemctl stop xray-geo-update.timer 2>/dev/null || true
        systemctl disable xray-geo-update.timer 2>/dev/null || true
        if [ -f "$GEO_TIMER" ] || [ -f "$GEO_SERVICE" ]; then
            rm -f "$GEO_TIMER" "$GEO_SERVICE"
            systemctl daemon-reload 2>/dev/null || true
        fi
    fi
    if command -v crontab >/dev/null 2>&1; then
        local existing
        existing=$(crontab -l 2>/dev/null || true)
        if echo "$existing" | grep -qF "$GEO_CRON_TAG"; then
            local filtered
            filtered=$(echo "$existing" | grep -vF "$GEO_CRON_TAG" || true)
            if [ -n "$filtered" ]; then
                printf '%s\n' "$filtered" | crontab -
            else
                crontab -r 2>/dev/null || true
            fi
        fi
    fi
    if [ "$quiet" != "1" ]; then
        save_geo_cron_state 1
        echo -e "${YELLOW}⏸️ 已关闭 geosite/geoip 规则库定时自动更新！${PLAIN}"
    fi
    return 0
}

ensure_default_geo_schedule() {
    if is_geo_schedule_active; then
        echo -e "${CYAN}ℹ️ 已保留现有 geosite/geoip 定时更新计划: $(geo_cron_status_str)（如需修改请执行 xm geo-cron）${PLAIN}"
        return 0
    fi
    local saved_dis=""
    if [ -f "$GEO_CRON_CONF" ]; then
        saved_dis=$(grep -E '^GEO_CRON_DISABLED=' "$GEO_CRON_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d "\"' \t\r\n" || true)
    fi
    if [ "$saved_dis" = "1" ]; then
        echo -e "${CYAN}ℹ️ 检测到已手动关闭 geosite/geoip 定时自动更新，保持关闭状态（如需开启请执行 xm geo-cron）${PLAIN}"
        return 0
    fi
    echo -e "${CYAN}>>> 正在配置默认规则库自动更新（每天 ${GEO_DEFAULT_HOUR}:00 自动更新 geosite/geoip，可通过 xm geo-cron 修改）...${PLAIN}"
    set_geo_schedule_cli daily "$GEO_DEFAULT_HOUR"
}

geo_status_view() {
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "${GREEN}        geosite / geoip 规则库状态信息            ${PLAIN}"
    echo -e "${BLUE}==================================================${PLAIN}"
    echo -e "  规则来源     : ${CYAN}${GEO_REPO_URL}${PLAIN}"
    echo -e "  定时更新状态 : ${CYAN}$(geo_cron_status_str)${PLAIN}"
    local f
    for f in geosite.dat geoip.dat; do
        if [ -f "${XRAY_ASSET_DIR}/${f}" ]; then
            local sz dt sha
            sz=$(ls -lh "${XRAY_ASSET_DIR}/${f}" | awk '{print $5}')
            dt=$(date -r "${XRAY_ASSET_DIR}/${f}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || stat -c '%y' "${XRAY_ASSET_DIR}/${f}" 2>/dev/null | cut -d'.' -f1 || echo "未知")
            sha=$(_geo_core_sha256 "${XRAY_ASSET_DIR}/${f}" | cut -c1-12)
            echo -e "  ${f}  : ${GREEN}${sz}${PLAIN} (更新于 ${dt}, sha256:${sha}...)"
        else
            echo -e "  ${f}  : ${RED}未安装${PLAIN}"
        fi
    done
    if is_systemd && [ -f "$GEO_TIMER" ]; then
        echo -e "\n${CYAN}>>> Systemd 定时器详情:${PLAIN}"
        systemctl list-timers xray-geo-update.timer --no-pager 2>/dev/null || true
        echo -e "\n${CYAN}>>> 最近一次自动更新日志:${PLAIN}"
        journalctl -u xray-geo-update -n 10 --no-pager 2>/dev/null || true
    elif [ -f "$GEO_LOG" ]; then
        echo -e "\n${CYAN}>>> 最近自动更新日志 (${GEO_LOG}):${PLAIN}"
        tail -n 10 "$GEO_LOG" 2>/dev/null || true
    fi
    echo -e "${BLUE}==================================================${PLAIN}"
}

set_geo_schedule_cli() {
    local mode="${1:-}"
    local arg2="${2:-}"
    local arg3="${3:-}"

    if [ -z "$mode" ]; then
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e "${GREEN}      设置 geosite/geoip 规则库定时自动更新       ${PLAIN}"
        echo -e "      当前状态: ${CYAN}$(geo_cron_status_str)${PLAIN}"
        echo -e "${BLUE}==================================================${PLAIN}"
        echo -e " ${GREEN}1.${PLAIN} 每天自动更新 (默认 ${GEO_DEFAULT_HOUR}:00) [系统默认]"
        echo -e " ${GREEN}2.${PLAIN} 每周自动更新 (默认每周一 ${GEO_DEFAULT_HOUR}:00)"
        echo -e " ${GREEN}3.${PLAIN} 每 N 天自动更新 (自定义天数 1-30 与小时)"
        echo -e " ${GREEN}4.${PLAIN} 自定义 Cron / OnCalendar 表达式"
        echo -e " ${RED}5.${PLAIN} 关闭定时自动更新"
        echo -e " ${YELLOW}0.${PLAIN} 返回"
        echo -e "${BLUE}==================================================${PLAIN}"
        local c h d expr
        read_tty -r -p "请输入选项 [0-5]: " c || return 0
        c=$(printf '%s' "$c" | tr -d ' \t\r\n')
        case "$c" in
            1)
                read_tty -r -p "请输入每日执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli daily "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            2)
                read_tty -r -p "请输入每周一执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli weekly "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            3)
                read_tty -r -p "请输入更新间隔天数 [1-30, 默认 3]: " d || return 1
                read_tty -r -p "请输入执行小时 [0-23, 默认 ${GEO_DEFAULT_HOUR}]: " h || return 1
                set_geo_schedule_cli days "${d:-3}" "${h:-$GEO_DEFAULT_HOUR}"
                ;;
            4)
                echo -e "${YELLOW}示例: 5段Cron '0 23 * * *' / '30 3 * * 1'，或 Systemd OnCalendar '*-*-* 23:00:00'${PLAIN}"
                read_tty -r -p "请输入表达式: " expr || return 1
                set_geo_schedule_cli custom "$expr"
                ;;
            5) disable_geo_schedule ;;
            0|"") return 0 ;;
            *) echo -e "${RED}输入无效！${PLAIN}"; return 1 ;;
        esac
        return $?
    fi

    local _garg
    for _garg in "$@"; do
        case "$_garg" in
            help|-h|--help)
                echo "用法: xm geo-cron [daily [小时]|weekly [小时]|days <1-30> [小时]|custom <表达式>|status|off]"
                return 0
                ;;
        esac
    done

    local hh
    case "$mode" in
        help|-h|--help)
            echo "用法: xm geo-cron [daily [小时]|weekly [小时]|days <1-30> [小时]|custom <表达式>|status|off]"
            return 0
            ;;
        ensure-default|init-default)
            ensure_default_geo_schedule
            ;;
        status)
            geo_status_view
            ;;
        off|disable|stop)
            disable_geo_schedule
            ;;
        daily)
            local hour="${arg2:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hour=$((10#$hour))
            if [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$hour")
            apply_geo_schedule "*-*-* ${hh}:00:00" "0 ${hour} * * *" "每天 ${hh}:00"
            ;;
        weekly)
            local hour="${arg2:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$hour" =~ ^[0-9]+$ ]]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hour=$((10#$hour))
            if [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$hour")
            apply_geo_schedule "Mon *-*-* ${hh}:00:00" "0 ${hour} * * 1" "每周一 ${hh}:00"
            ;;
        days)
            local days="${arg2:-3}"
            local hour="${arg3:-$GEO_DEFAULT_HOUR}"
            if [[ ! "$days" =~ ^[0-9]+$ ]]; then
                echo -e "${RED}❌ 天数必须是 1-30 之间的整数！${PLAIN}"; return 1
            fi
            days=$((10#$days))
            if [ "$days" -lt 1 ] || [ "$days" -gt 30 ]; then
                echo -e "${RED}❌ 天数必须是 1-30 之间的整数！${PLAIN}"; return 1
            fi
            if [[ ! "$hour" =~ ^[0-9]+$ ]]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hour=$((10#$hour))
            if [ "$hour" -lt 0 ] || [ "$hour" -gt 23 ]; then
                echo -e "${RED}❌ 小时必须是 0-23 之间的整数！${PLAIN}"; return 1
            fi
            hh=$(printf '%02d' "$hour")
            if [ "$days" -eq 1 ]; then
                apply_geo_schedule "*-*-* ${hh}:00:00" "0 ${hour} * * *" "每天 ${hh}:00"
            else
                apply_geo_schedule "*-*-1/${days} ${hh}:00:00" "0 ${hour} */${days} * *" "每 ${days} 天 ${hh}:00"
            fi
            ;;
        custom)
            local expr="${arg2:-}"
            [ -z "$expr" ] && { echo -e "${RED}❌ 表达式不能为空！${PLAIN}"; return 1; }
            local nf
            nf=$(echo "$expr" | awk '{print NF}')
            if [ "$nf" -eq 5 ] && [[ "$expr" =~ ^[0-9*/,-]+[[:space:]] ]]; then
                if is_systemd; then
                    local converted
                    if converted=$(convert_cron_to_oncalendar "$expr"); then
                        apply_geo_schedule "$converted" "$expr" "自定义 (${expr})"
                    else
                        echo -e "${RED}❌ Systemd 仅支持简单 5 段 Cron 自动转换，复杂周期请直接传 OnCalendar 表达式 (如 'Mon,Thu *-*-* 23:00:00')！${PLAIN}"
                        return 1
                    fi
                else
                    apply_geo_schedule "" "$expr" "自定义 (${expr})"
                fi
            else
                if is_systemd; then
                    apply_geo_schedule "$expr" "" "自定义 (${expr})"
                else
                    echo -e "${RED}❌ 容器环境不支持 Systemd OnCalendar 格式，请输入 5 段 Cron (如 '0 23 * * *')！${PLAIN}"
                    return 1
                fi
            fi
            ;;
        *)
            echo "用法: xm geo-cron [daily [小时]|weekly [小时]|days <1-30> [小时]|custom <表达式>|status|off]"
            return 1
            ;;
    esac
}

manage_geo() {
    local sub="${1:-}" _garg
    if [ "$sub" != "cron" ] && [ "$sub" != "schedule" ] && [ "$sub" != "timer" ]; then
        for _garg in "$@"; do
            case "$_garg" in
                help|-h|--help)
                    echo "用法: xm geo [update|cron|status|off]"
                    return 0
                    ;;
            esac
        done
    fi
    if [ -z "$sub" ]; then
        while true; do
            echo ""
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e "${GREEN}      geosite / geoip 规则库更新与定时管理        ${PLAIN}"
            echo -e "      规则来源: ${CYAN}${GEO_REPO_URL}${PLAIN}"
            echo -e "      定时状态: ${CYAN}$(geo_cron_status_str)${PLAIN}"
            echo -e "${BLUE}==================================================${PLAIN}"
            echo -e " ${GREEN}1.${PLAIN} 立即检查并更新规则库 (update-geo)"
            echo -e " ${GREEN}2.${PLAIN} 设置 / 修改定时自动更新 (geo-cron)"
            echo -e " ${GREEN}3.${PLAIN} 查看规则库版本与定时器日志 (status)"
            echo -e " ${RED}4.${PLAIN} 关闭定时自动更新 (off)"
            echo -e " ${YELLOW}0.${PLAIN} 返回主菜单"
            echo -e "${BLUE}==================================================${PLAIN}"
            local c=""
            read_tty -r -p "请输入选项 [0-4]: " c || return 0
            c=$(printf '%s' "$c" | tr -d ' \t\r\n')
            case "$c" in
                1) upgrade_geo || true ;;
                2) set_geo_schedule_cli || true ;;
                3) geo_status_view || true ;;
                4) disable_geo_schedule || true ;;
                0|"") return 0 ;;
                *) echo -e "${RED}❌ 输入无效，请输入 0-4！${PLAIN}" ;;
            esac
        done
    fi
    case "$sub" in
        help|-h|--help) echo "用法: xm geo [update|cron|status|off]"; return 0 ;;
        update|now) upgrade_geo ;;
        cron|schedule|timer) shift; set_geo_schedule_cli "$@" ;;
        status) geo_status_view ;;
        off|disable) disable_geo_schedule ;;
        *) echo "用法: xm geo [update|cron|status|off]"; return 1 ;;
    esac
}
