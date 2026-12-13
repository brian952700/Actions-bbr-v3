#!/bin/bash
# Managed by brian952700/Actions-bbr-v3
ARCH=$(uname -m)
# sysctl 配置文件路径
SYSCTL_CONF="/etc/sysctl.d/99-brian952700.conf"
# 模块自动加载配置文件路径
MODULES_CONF="/etc/modules-load.d/brian952700-qdisc.conf"
# IPv6 开关使用独立文件，恢复时不改用户自己的 sysctl 配置
IPV6_CONF="/etc/sysctl.d/99-brian952700-ipv6.conf"
IPV6_PROC_DIR="/proc/sys/net/ipv6/conf"
IPV6_STATE_FILE="/var/lib/brian952700/ipv6-before-disable"
BOOT_DIR="/boot"
BOOT_BACKUP_DIR="/var/backups/brian952700-kernel"
DKMS_STATE_DIR="/var/lib/dkms"
DMI_VENDOR_FILE="/sys/class/dmi/id/sys_vendor"
# 安全加固配置（Dirty Frag 风险面收敛）
SECURITY_MODPROBE_CONF="/etc/modprobe.d/99-brian952700-security.conf"
# 脚本远程入口和本地快捷命令
PROJECT_REPO="brian952700/Actions-bbr-v3"
INSTALL_SCRIPT_URL="https://raw.githubusercontent.com/${PROJECT_REPO}/main/install.sh"
QUICK_COMMAND_PATH="/usr/local/bin/b"
# 可选：提升 GitHub API 限额（支持 GITHUB_TOKEN / GH_TOKEN）
GITHUB_API_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

gh_api_get() {
    local auth=()
    if [[ -n "${GITHUB_API_TOKEN:-}" ]]; then
        auth=(-H "Authorization: Bearer $GITHUB_API_TOKEN")
    fi
    curl -q -fsSL --proto '=https' --connect-timeout 6 --max-time 25 --retry 1 \
        "${auth[@]}" -H 'Accept: application/vnd.github+json' "$1"
}

MENU_HAS_TTY=0
[[ -t 1 ]] && MENU_HAS_TTY=1

# 仅在支持颜色的交互终端中添加颜色。
terminal_label() {
    if [[ "${MENU_HAS_TTY:-0}" == 1 && -n "${TERM:-}" && "${TERM:-}" != dumb && -z "${NO_COLOR:-}" ]]; then
        printf '\033[%sm%s\033[0m' "$1" "$2"
    else
        printf '%s' "$2"
    fi
}

print_section() {
    local title
    title=$(terminal_label 36 "$1")
    printf '\n%s\n------------------------\n' "$title"
}

print_status() {
    local label
    label=$(terminal_label "$1" "$2")
    printf '%s：%s\n' "$label" "$3"
}

check_release_api_response() {
    local response="$1"
    local api_message=""
    api_message=$(echo "$response" | jq -r 'if type=="object" then .message // "" else "" end')

    if [[ -n "$api_message" ]]; then
        echo -e "GitHub API 返回错误：$api_message"
        if echo "$api_message" | grep -qi "rate limit exceeded"; then
            echo -e "提示：可先执行 export GITHUB_TOKEN=你的令牌，再重新运行脚本。"
        fi
        return 1
    fi

    if ! echo "$response" | jq -e 'type=="array"' > /dev/null 2>&1; then
        echo -e "GitHub API 返回数据格式异常，无法继续。"
        return 1
    fi
}

confirm() {
    local answer
    printf '%s [y/N] ' "$1"
    read -r answer && [[ "$answer" == [yY] ]]
}

prepare_action() {
    local cmd pkg missing=()
    if ! command -v apt-get >/dev/null || [[ "$ARCH" != x86_64 && "$ARCH" != aarch64 ]]; then
        echo '仅支持 Debian/Ubuntu x86_64 或 ARM64。'
        return 1
    fi
    if (( EUID == 0 )); then
        sudo() { "$@"; }
    elif ! command -v sudo >/dev/null; then
        echo '此操作需要 root 或 sudo 权限。'
        return 1
    fi
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null && continue
        case "$cmd" in
            sysctl) pkg=procps ;;
            ip|tc) pkg=iproute2 ;;
            modprobe|modinfo|lsmod) pkg=kmod ;;
            awk) pkg=mawk ;;
            *) pkg="$cmd" ;;
        esac
        [[ " ${missing[*]} " == *" $pkg "* ]] || missing+=("$pkg")
    done
    if (( ${#missing[@]} )); then
        confirm "安装所需依赖 ${missing[*]}？" || return 1
        sudo apt-get update && sudo apt-get install -y "${missing[@]}" || return 1
        for cmd in "$@"; do command -v "$cmd" >/dev/null || return 1; done
    fi
}

# 下载完成并检查后才替换旧版本。保留不属于本项目的同名命令。
install_quick_command() (
    local tmp dest="$QUICK_COMMAND_PATH" stage=''
    if [[ -L "$dest" ]] || { [[ -e "$dest" ]] &&
        ! grep -Fxq '# Managed by brian952700/Actions-bbr-v3' "$dest" &&
        ! grep -Fxq "exec bash <(curl -fsSL \"$INSTALL_SCRIPT_URL\")" "$dest"; }; then
        echo "已有其他命令 $dest，已保留。"
        return 1
    fi
    tmp=$(mktemp) || return 1
    trap 'rm -f "$tmp"; if [[ -n "$stage" ]]; then sudo rm -f "$stage"; fi' EXIT
    curl -q -fsSL --proto '=https' --connect-timeout 6 --max-time 45 --retry 1 \
        -o "$tmp" "$INSTALL_SCRIPT_URL" &&
        grep -Fxq '# Managed by brian952700/Actions-bbr-v3' "$tmp" &&
        grep -Fxq '# End of Actions-bbr-v3 installer' "$tmp" &&
        bash -n "$tmp" || { echo '获取或检查脚本失败，保留旧版本。'; return 1; }
    stage=$(sudo mktemp "$dest.XXXXXX") || return 1
    sudo install -m 755 "$tmp" "$stage" && sudo mv -fT "$stage" "$dest" || return 1
    stage=''
    print_status 32 '成功' '本地命令已更新。运行 b 打开菜单，b status 查看状态，b update 更新脚本。'
)

version_ge() {
    local current="$1"
    local required="$2"
    [[ "$(printf '%s\n' "$required" "$current" | sort -V | head -n 1)" == "$required" ]]
}

# 当前 SSH 走 IPv6 时绝不直接断开连接；本地控制台也须有 IPv4 出口。
assert_safe_ipv6_disable() {
    local ssh_client="${SSH_CONNECTION:-}"
    ssh_client="${ssh_client%% *}"
    if [[ -z "$ssh_client" ]]; then
        ssh_client="${SSH_CLIENT:-}"
        ssh_client="${ssh_client%% *}"
    fi
    if [[ "$ssh_client" == *:* ]]; then
        echo -e "当前 SSH 连接使用 IPv6，禁用会立即断线。请改用 IPv4 SSH 或云控制台后重试。"
        return 1
    fi
    if ! command -v ip >/dev/null 2>&1 \
        || ! ip -4 route show default 2>/dev/null | grep -q '^default'; then
        echo -e "未检测到 IPv4 默认路由，已拒绝禁用 IPv6，避免机器失联。"
        return 1
    fi
}

validate_ipv6_snapshot() {
    awk -F '\t' '
        NF != 2 || $1 !~ /^[a-zA-Z0-9_.:-]+$/ || $2 !~ /^[01]$/ || seen[$1]++ {bad=1}
        END {exit (bad || !seen["all"] || !seen["default"])}
    '
}

save_ipv6_snapshot() {
    local snapshot_file switch_file iface value
    if sudo test -f "$IPV6_STATE_FILE"; then
        sudo cat "$IPV6_STATE_FILE" | validate_ipv6_snapshot
        return $?
    fi
    snapshot_file=$(mktemp) || return 1
    for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do
        [[ -f "$switch_file" ]] || continue
        iface="${switch_file%/disable_ipv6}"
        iface="${iface##*/}"
        value=$(cat "$switch_file") || { rm -f "$snapshot_file"; return 1; }
        printf '%s\t%s\n' "$iface" "$value" >> "$snapshot_file"
    done
    if ! validate_ipv6_snapshot < "$snapshot_file" \
        || ! sudo install -d -m 700 "${IPV6_STATE_FILE%/*}" \
        || ! sudo install -m 600 "$snapshot_file" "$IPV6_STATE_FILE"; then
        rm -f "$snapshot_file"
        echo -e "无法保存原有 IPv6 设置，未执行禁用。"
        return 1
    fi
    rm -f "$snapshot_file"
}

disable_ipv6() {
    local answer=""
    assert_safe_ipv6_disable || return 1
    if ! sysctl -n net.ipv6.conf.all.disable_ipv6 >/dev/null 2>&1; then
        echo -e "当前内核没有可用的 IPv6 开关。"
        return 1
    fi
    echo -e "禁用后所有 IPv6 连接、监听和隧道都会中断；重启后仍保持禁用。"
    echo -n -e "确认禁用 IPv6？输入 y 继续："
    read -r answer
    [[ "$answer" == "y" || "$answer" == "Y" ]] || return 0
    save_ipv6_snapshot || return 1

    printf '%s\n' '# 由 Actions-bbr-v3 管理；使用菜单恢复 IPv6' \
        'net.ipv6.conf.all.disable_ipv6 = 1' \
        'net.ipv6.conf.default.disable_ipv6 = 1' \
        | sudo tee "$IPV6_CONF" >/dev/null || return 1
    if ! sudo sysctl -p "$IPV6_CONF"; then
        echo -e "IPv6 设置未全部应用，请检查上面的错误；配置文件位于 $IPV6_CONF。"
        return 1
    fi
    echo -e "IPv6 已禁用。需要恢复时选择菜单 14。"
}

restore_ipv6() {
    local snapshot iface value switch_file default_value disabled=""
    if ! sudo test -f "$IPV6_STATE_FILE"; then
        if [[ -f "$IPV6_CONF" ]]; then
            echo -e "缺少禁用前的 IPv6 状态快照，无法安全还原逐接口设置，请先人工检查。"
            return 1
        fi
        echo -e "没有本脚本写入的 IPv6 禁用配置。若系统自行禁用了 IPv6，请检查其他 sysctl 配置及 ipv6.disable=1 启动参数。"
        return 0
    fi
    snapshot=$(sudo cat "$IPV6_STATE_FILE") || return 1
    if ! printf '%s\n' "$snapshot" | validate_ipv6_snapshot; then
        echo -e "IPv6 状态快照无效，未改动当前设置。"
        return 1
    fi
    sudo rm -f "$IPV6_CONF" || return 1
    # all 会同时覆盖现有接口，必须先恢复它，再恢复各接口的原值。
    for iface in all default; do
        value=$(printf '%s\n' "$snapshot" | awk -F '\t' -v name="$iface" '$1 == name {print $2}')
        printf '%s\n' "$value" | sudo tee "$IPV6_PROC_DIR/$iface/disable_ipv6" >/dev/null || return 1
    done
    default_value=$(printf '%s\n' "$snapshot" | awk -F '\t' '$1 == "default" {print $2}')
    for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do
        [[ -f "$switch_file" ]] || continue
        iface="${switch_file%/disable_ipv6}"
        iface="${iface##*/}"
        [[ "$iface" == all || "$iface" == default ]] && continue
        value=$(printf '%s\n' "$snapshot" | awk -F '\t' -v name="$iface" '$1 == name {print $2}')
        printf '%s\n' "${value:-$default_value}" | sudo tee "$switch_file" >/dev/null || return 1
    done
    # 在原有运行态上重载持久规则，不删除管理员的其他配置。
    sudo sysctl --system --pattern '^net[.]ipv6[.]conf[.].*[.]disable_ipv6
    sudo rm -f "$IPV6_STATE_FILE" || return 1
    for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do
        [[ -f "$switch_file" ]] || continue
        if [[ "$(cat "$switch_file")" == 1 ]]; then
            iface="${switch_file%/disable_ipv6}"
            disabled="$disabled ${iface##*/}"
        fi
    done
    echo -e "已撤回本脚本的 IPv6 禁用，恢复禁用前设置并重新加载系统规则。"
    [[ -z "$disabled" ]] || echo -e "以下开关仍禁用 IPv6（原有设置或其他持久规则）：$disabled"
    echo -e "地址和默认路由可能需要网络服务重新配置或重启后恢复。"
}

debian_version_from_codename() {
    case "${1:-}" in
        bookworm) echo "12" ;;
        trixie) echo "13" ;;
        forky) echo "14" ;;
        sid|unstable) echo "999" ;;
        *) return 1 ;;
    esac
}

# 函数：限制旧系统安装 7.x 主线内核，避免启动失败或 kernel panic
assert_supported_kernel_install_system() {
    local os_id=""
    local os_version=""
    local os_codename=""
    local os_name=""
    local min_version=""
    local distro_name=""

    if [[ ! -r /etc/os-release ]]; then
        echo -e "无法识别当前系统版本，已拒绝安装 7.x 主线内核。"
        echo -e "最低支持：Ubuntu 24.04+ / Debian 12+；推荐系统：Ubuntu 24.04+ / Debian 12。"
        return 1
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    os_id="${ID:-}"
    os_version="${VERSION_ID:-}"
    os_codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    os_name="${PRETTY_NAME:-${NAME:-未知系统}}"

    case "$os_id" in
        ubuntu)
            min_version="24.04"
            distro_name="Ubuntu"
            ;;
        debian)
            min_version="12"
            distro_name="Debian"
            if [[ -z "$os_version" ]]; then
                os_version="$(debian_version_from_codename "$os_codename" || true)"
            fi
            ;;
        *)
            echo -e "当前系统为 $os_name，不在 7.x 主线内核安装白名单内。"
            echo -e "最低支持：Ubuntu 24.04+ / Debian 12+；推荐系统：Ubuntu 24.04+ / Debian 12。旧系统/衍生系统可能因用户态、initramfs 或引导链路过旧导致 kernel panic。"
            return 1
            ;;
    esac

    if [[ -z "$os_version" ]] || ! version_ge "$os_version" "$min_version"; then
        echo -e "当前系统版本过旧：$os_name。已拒绝安装 7.x 主线内核。"
        echo -e "最低要求：${distro_name} ${min_version}+。推荐使用 Ubuntu 24.04+ 或 Debian 12+。请先升级系统，再重新运行安装脚本。"
        echo -e "你仍可使用本脚本的状态检查、网络调优、清空优化或卸载功能。"
        return 1
    fi
}

 >/dev/null || {
        echo 'IPv6 持久规则重载失败，保留原始快照供重试。'
        return 1
    }
    sudo rm -f "$IPV6_STATE_FILE" || return 1
    for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do
        [[ -f "$switch_file" ]] || continue
        if [[ "$(cat "$switch_file")" == 1 ]]; then
            iface="${switch_file%/disable_ipv6}"
            disabled="$disabled ${iface##*/}"
        fi
    done
    echo -e "已撤回本脚本的 IPv6 禁用，恢复禁用前设置并重新加载系统规则。"
    [[ -z "$disabled" ]] || echo -e "以下开关仍禁用 IPv6（原有设置或其他持久规则）：$disabled"
    echo -e "地址和默认路由可能需要网络服务重新配置或重启后恢复。"
}

debian_version_from_codename() {
    case "${1:-}" in
        bookworm) echo "12" ;;
        trixie) echo "13" ;;
        forky) echo "14" ;;
        sid|unstable) echo "999" ;;
        *) return 1 ;;
    esac
}

# 函数：限制旧系统安装 7.x 主线内核，避免启动失败或 kernel panic
assert_supported_kernel_install_system() {
    local os_id=""
    local os_version=""
    local os_codename=""
    local os_name=""
    local min_version=""
    local distro_name=""

    if [[ ! -r /etc/os-release ]]; then
        echo -e "无法识别当前系统版本，已拒绝安装 7.x 主线内核。"
        echo -e "最低支持：Ubuntu 24.04+ / Debian 12+；推荐系统：Ubuntu 24.04+ / Debian 12。"
        return 1
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    os_id="${ID:-}"
    os_version="${VERSION_ID:-}"
    os_codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    os_name="${PRETTY_NAME:-${NAME:-未知系统}}"

    case "$os_id" in
        ubuntu)
            min_version="24.04"
            distro_name="Ubuntu"
            ;;
        debian)
            min_version="12"
            distro_name="Debian"
            if [[ -z "$os_version" ]]; then
                os_version="$(debian_version_from_codename "$os_codename" || true)"
            fi
            ;;
        *)
            echo -e "当前系统为 $os_name，不在 7.x 主线内核安装白名单内。"
            echo -e "最低支持：Ubuntu 24.04+ / Debian 12+；推荐系统：Ubuntu 24.04+ / Debian 12。旧系统/衍生系统可能因用户态、initramfs 或引导链路过旧导致 kernel panic。"
            return 1
            ;;
    esac

    if [[ -z "$os_version" ]] || ! version_ge "$os_version" "$min_version"; then
        echo -e "当前系统版本过旧：$os_name。已拒绝安装 7.x 主线内核。"
        echo -e "最低要求：${distro_name} ${min_version}+。推荐使用 Ubuntu 24.04+ 或 Debian 12+。请先升级系统，再重新运行安装脚本。"
        echo -e "你仍可使用本脚本的状态检查、网络调优、清空优化或卸载功能。"
        return 1
    fi
}



# 每个配置组只维护一份键名。保留用户添加的注释和其他键。
QUEUE_KEYS='net.core.default_qdisc net.ipv4.tcp_congestion_control'
TCP_KEYS='net.core.rmem_max net.core.wmem_max net.core.optmem_max net.core.netdev_max_backlog net.core.somaxconn
net.ipv4.tcp_wmem net.ipv4.tcp_rmem net.ipv4.tcp_limit_output_bytes net.ipv4.tcp_slow_start_after_idle
net.ipv4.tcp_notsent_lowat net.ipv4.tcp_autocorking net.ipv4.tcp_no_metrics_save net.ipv4.tcp_mtu_probing
net.ipv4.tcp_fastopen net.ipv4.tcp_window_scaling net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_ecn'
RUNTIME_DIR=/run/brian952700-bbr

atomic_write() (
    local file="$1" tmp
    [[ ! -L "$file" ]] || { echo "拒绝替换符号链接 $file" >&2; return 1; }
    tmp=$(sudo mktemp "$file.XXXXXX") || return 1
    trap 'sudo rm -f "$tmp"' EXIT
    sudo tee "$tmp" >/dev/null || return 1
    if sudo test -f "$file"; then
        sudo chown --reference="$file" "$tmp" && sudo chmod --reference="$file" "$tmp" || return 1
    else
        sudo chmod 644 "$tmp" || return 1
    fi
    sudo mv -fT "$tmp" "$file"
)

merge_config() {
    local keys="$1" existing="$2"
    shift 2
    awk -v keys="$keys" '
        BEGIN {n=split(keys, k, /[[:space:]]+/); for(i=1;i<=n;i++) drop[k[i]]=1}
        {key=$0; sub(/=.*/, "", key); gsub(/^[ \t]+|[ \t]+$/, "", key)}
        !(key in drop) && NF {print}
    ' <<< "$existing" || return 1
    if (( $# )); then printf '%s\n' "$@"; fi
}

read_settings() {
    local key value
    for key in "$@"; do
        key=${key%%=*}
        value=$(sysctl -n "$key") || return 1
        printf '%s=%s\n' "$key" "$value"
    done
}

write_settings() {
    local entry key value actual failed=0
    for entry in "$@"; do
        [[ -n "$entry" ]] || continue
        key=${entry%%=*}
        value=${entry#*=}
        if ! sudo sysctl -w "$entry" >/dev/null || ! actual=$(sysctl -n "$key") ||
            [[ "${actual//$'\t'/ }" != "${value//$'\t'/ }" ]]; then
            echo "无法应用或验证 $key" >&2
            failed=1
        fi
    done
    return "$failed"
}

# 记录本次开机时首次调优前的值。后续切换档位保留初始值。
save_initial_settings() {
    local file="$RUNTIME_DIR/original" prior='' combined
    sudo install -d -m 755 "$RUNTIME_DIR" || return 1
    if [[ -f "$file" ]]; then prior=$(sudo cat "$file") || return 1; fi
    combined=$(printf '%s\n' "$prior" "$1" | awk -F= 'NF>1 && !seen[$1]++') || return 1
    atomic_write "$file" <<< "$combined"
}

# 仅变更本组参数。切换档位时，恢复上一次额外修改的运行值。
apply_profile() {
    local keys="$1" persist="$2" previous='' updated snapshot entry key
    local changes=() revert=()
    shift 2
    changes=("$@")
    if [[ -f "$RUNTIME_DIR/original" ]]; then
        while IFS= read -r entry; do
            key=${entry%%=*}
            [[ -n "$key" && " ${keys//$'\n'/ } " == *" $key "* ]] || continue
            [[ " $* " == *" $key="* ]] || changes+=("$entry")
        done < "$RUNTIME_DIR/original"
    fi
    if [[ "$persist" == yes ]]; then
        if [[ -f "$SYSCTL_CONF" ]]; then previous=$(sudo cat "$SYSCTL_CONF") || return 1; fi
        updated=$(merge_config "$keys" "$previous" "$@") || return 1
    fi
    if (( ${#changes[@]} )); then
        snapshot=$(read_settings "${changes[@]}") || return 1
        mapfile -t revert <<< "$snapshot"
        save_initial_settings "$snapshot" || return 1
    fi
    if ! write_settings "${changes[@]}" ||
        { [[ "$persist" == yes ]] && ! atomic_write "$SYSCTL_CONF" <<< "$updated"; }; then
        print_status 31 '失败' '应用或保存未完成，正在恢复原值。'
        write_settings "${revert[@]}" || echo "部分参数恢复失败，请核对 $RUNTIME_DIR/original。"
        return 1
    fi
    if [[ "$persist" == yes ]]; then
        print_status 32 '成功' "已保存到 $SYSCTL_CONF"
    else
        print_status 32 '成功' '已临时应用，未修改持久配置。'
    fi
}

get_default_route_interfaces() {
    command -v ip >/dev/null || return 0
    { ip -o route show default 2>/dev/null || :
      ip -o -6 route show default 2>/dev/null || :; } |
        awk '{for (i=1;i<NF;i++) if ($i=="dev" && !seen[$(i+1)]++) print $(i+1)}'
}

root_queue() {
    tc qdisc show dev "$1" 2>/dev/null | awk '$1=="qdisc" && $4=="root" {print $2, $3; exit}'
}

apply_interfaces() {
    local target="$1" iface root found=0 failed=0
    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        found=1
        root=$(root_queue "$iface")
        if [[ "${root%% *}" == "$target" ]]; then
            echo "$iface 已使用 $target。"
            continue
        fi
        case "$root" in
            'fq 0:'|'fq_codel 0:'|'fq_pie 0:'|'pfifo_fast 0:') ;;
            'mq '*|'noqueue '*|'')
                echo "$iface 保留现有队列（${root:-无法检测}），仅设置系统默认值。"
                failed=1; continue ;;
            *)
                if ! confirm "$iface 当前为 $root，替换会丢失自定义参数。继续？"; then
                    failed=1; continue
                fi ;;
        esac
        if sudo tc qdisc replace dev "$iface" root "$target" &&
            [[ "$(root_queue "$iface")" == "$target "* ]]; then
            echo "$iface 已切换到 $target。"
        else
            echo "$iface 队列切换或验证失败。"
            failed=1
        fi
    done < <(get_default_route_interfaces)
    if (( !found || failed )); then
        print_status 33 '注意' '系统默认值已修改，部分或全部出口队列未能确认生效。'
        return 1
    fi
}

apply_queue() {
    local qdisc="$1" persist=no
    shift
    if confirm '将配置保存到下次启动？'; then persist=yes; fi
    sudo modprobe "sch_$qdisc" 2>/dev/null || :
    apply_profile "${1:-$QUEUE_KEYS}" "$persist" "net.core.default_qdisc=$qdisc" \
        'net.ipv4.tcp_congestion_control=bbr' "${@:2}" || return 1
    if [[ "$persist" == yes ]]; then
        if [[ -d "/sys/module/sch_$qdisc" ]] && modinfo -F filename "sch_$qdisc" 2>/dev/null | grep -q '\.ko'; then
            atomic_write "$MODULES_CONF" <<< "sch_$qdisc" || {
                echo '开机模块保存失败，请复核重启后的队列。'; return 1; }
        else
            sudo rm -f "$MODULES_CONF" || return 1
        fi
    fi
    apply_interfaces "$qdisc"
}

apply_apac_tuning() {
    confirm '应用并保存亚太 TCP 参数，替换已有调优档位？' || return 0
    apply_profile "$TCP_KEYS" yes \
        'net.ipv4.tcp_wmem=4096 16384 12582912' 'net.ipv4.tcp_rmem=4096 131072 33554432' \
        net.ipv4.tcp_limit_output_bytes=4194304 net.ipv4.tcp_slow_start_after_idle=0
}

clear_network_optimizations() {
    confirm '清空本脚本的调优配置并恢复本次开机已记录的参数？' || return 0
    apply_profile "$QUEUE_KEYS $TCP_KEYS" yes || return 1
    sudo rm -f "$MODULES_CONF" "$RUNTIME_DIR/original" || return 1
    echo '调优配置已清空。网卡队列和没有快照的旧参数可能需重启才能恢复。'
}


# 函数：按内存容量限制智能优化 buffer，单位：MB
get_tcp_buffer_cap_mb() {
    local mem_kb
    mem_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)

    if ! [[ "$mem_kb" =~ ^[0-9]+$ ]]; then
        echo 64
    elif (( mem_kb < 524288 )); then
        echo 16
    elif (( mem_kb < 1048576 )); then
        echo 32
    else
        echo 64
    fi
}

# 函数：按带宽和地区映射智能优化 buffer，单位：MB
calculate_smart_buffer_mb() {
    local bandwidth="$1"
    local region="$2"
    local cap_mb="$3"
    local buffer_mb=16

    bandwidth="${bandwidth%.*}"
    if ! [[ "$bandwidth" =~ ^[0-9]+$ ]] || (( bandwidth <= 0 )); then
        bandwidth=1
    fi

    if [[ "$region" == "overseas" ]]; then
        if (( bandwidth < 500 )); then
            buffer_mb=16
        elif (( bandwidth < 1000 )); then
            buffer_mb=48
        else
            buffer_mb=64
        fi
    else
        if (( bandwidth < 500 )); then
            buffer_mb=8
        elif (( bandwidth < 1000 )); then
            buffer_mb=12
        elif (( bandwidth < 2000 )); then
            buffer_mb=16
        elif (( bandwidth < 5000 )); then
            buffer_mb=24
        elif (( bandwidth < 10000 )); then
            buffer_mb=28
        else
            buffer_mb=32
        fi
    fi

    if (( buffer_mb > cap_mb )); then
        buffer_mb="$cap_mb"
    fi
    echo "$buffer_mb"
}


# 固定 1.2.0 的 SHA-256，来源见 NixOS/nixpkgs 的 ookla-speedtest 包。
measure_upload() (
    local bin tmp='' digest result
    bin=$(command -v speedtest || :)
    if [[ -z "$bin" ]] || ! "$bin" --version 2>&1 | grep -q 'Speedtest by Ookla'; then
        case "$ARCH" in
            x86_64) digest=5690596c54ff9bed63fa3732f818a05dbc2db19ad36ed68f21ca5f64d5cfeeb7 ;;
            aarch64) digest=3953d231da3783e2bf8904b6dd72767c5c6e533e163d3742fd0437affa431bd3 ;;
            *) return 1 ;;
        esac
        tmp=$(mktemp -d) || return 1
        trap 'rm -rf "$tmp"' EXIT
        curl -q -fsSL --proto '=https' --connect-timeout 6 --max-time 45 \
            -o "$tmp/cli.tgz" "https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-$ARCH.tgz" &&
            printf '%s  %s\n' "$digest" "$tmp/cli.tgz" | sha256sum -c --status &&
            tar -xOf "$tmp/cli.tgz" --wildcards --no-anchored speedtest > "$tmp/speedtest" &&
            chmod 700 "$tmp/speedtest" || return 1
        bin="$tmp/speedtest"
    fi
    result=$(timeout 90 "$bin" --accept-license --accept-gdpr --format=json) || return 1
    jq -er '.upload.bandwidth | select(type=="number" and .>0) | . * 8 / 1000000' <<< "$result"
)

apply_smart_bandwidth_tuning() {
    local choice upload='' region cap mb bytes
    print_section '智能带宽优化'
    printf '%s\n' '1. 自动测速（消耗流量，使用 Ookla 服务）' '2. 手动输入上传带宽' '0. 返回'
    read -rp '请选择 [0-2]：' choice || return 1
    case "$choice" in
        1)
            confirm '同意 Ookla 许可和隐私条款并开始测速？' || return 0
            prepare_action curl jq || return 1
            echo '正在测速，最多等待 90 秒...'
            upload=$(measure_upload) || { echo '测速失败，请手动输入。'; upload=''; } ;;
        2) ;;
        0) RETURN_MENU=1; return 0 ;;
        *) echo '无效选项。'; return 1 ;;
    esac
    if [[ -z "$upload" ]]; then
        read -rp '上传带宽（Mbit/s，0 返回）：' upload || return 1
    fi
    [[ "$upload" != 0 ]] || { RETURN_MENU=1; return 0; }
    if [[ ! "$upload" =~ ^(0|[1-9][0-9]{0,7})(\.[0-9]+)?$ || ! "$upload" =~ [1-9] ]]; then
        echo '请输入有效正数。'; return 1
    fi
    read -rp '线路 [1 亚太 / 2 美欧 / 0 返回]：' choice || return 1
    case "$choice" in
        1) region=asia ;;
        2) region=overseas ;;
        0) RETURN_MENU=1; return 0 ;;
        *) echo '无效选项。'; return 1 ;;
    esac
    cap=$(get_tcp_buffer_cap_mb)
    mb=$(calculate_smart_buffer_mb "$upload" "$region" "$cap")
    bytes=$((mb*1024*1024))
    printf '上传 %s Mbit/s，推荐缓冲区 %s MiB，内存保护上限 %s MiB。\n' "$upload" "$mb" "$cap"
    confirm '应用 BBR + FQ 并替换已有调优档位？' || return 0
    prepare_action sysctl ip tc modprobe modinfo || return 1
    apply_queue fq "$QUEUE_KEYS $TCP_KEYS" "net.core.rmem_max=$bytes" "net.core.wmem_max=$bytes" \
        "net.ipv4.tcp_wmem=4096 65536 $bytes" "net.ipv4.tcp_rmem=4096 87380 $bytes" \
        net.ipv4.tcp_limit_output_bytes=4194304 net.ipv4.tcp_slow_start_after_idle=0
}

restore_experiment() {
    local file="$RUNTIME_DIR/experiment" entry iface failed=0
    [[ -f "$file" ]] || return 0
    while IFS= read -r entry; do
        case "$entry" in
            link:*)
                iface=${entry%=*}
                sudo ip link set dev "${iface#link:}" txqueuelen "${entry#*=}" || failed=1 ;;
            net.*=*) write_settings "$entry" || failed=1 ;;
            *) failed=1 ;;
        esac
    done < "$file"
    if (( failed )); then
        print_status 31 '失败' "未完全恢复，已保留 $file，请重新运行选项 12。"
        return 1
    fi
    sudo rm -f "$file" || return 1
    echo '已恢复实验前的运行参数。'
}

apply_extreme_speedtest_tuning() (
    local entry iface state length found=0
    local -a values=(
        net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr
        net.core.rmem_max=1073741824 net.core.wmem_max=1073741824
        'net.ipv4.tcp_wmem=4096 1048576 1073741824' 'net.ipv4.tcp_rmem=4096 1048576 1073741824'
        net.ipv4.tcp_limit_output_bytes=268435456 net.ipv4.tcp_slow_start_after_idle=0
        net.core.netdev_max_backlog=1000000 net.core.optmem_max=1073741824 net.core.somaxconn=65535
        net.ipv4.tcp_notsent_lowat=4294967295 net.ipv4.tcp_autocorking=0 net.ipv4.tcp_no_metrics_save=1
        net.ipv4.tcp_mtu_probing=1 net.ipv4.tcp_fastopen=3 net.ipv4.tcp_window_scaling=1
        net.ipv4.tcp_moderate_rcvbuf=1 net.ipv4.tcp_ecn=0
    )
    if [[ -f "$RUNTIME_DIR/experiment" ]]; then
        confirm '发现未恢复的实验快照，立即恢复？' || return 1
        restore_experiment
        return $?
    fi
    print_section '极限测速（临时实验）'
    echo '缓冲区上限 1 GiB，发送队列长度 100000。可能增加延迟、丢包和内存压力。'
    echo '仅限自有链路。请保持此终端开启，在另一个终端测速。'
    state=$(read_settings "${values[@]}") || return 1
    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        if [[ "$(root_queue "$iface")" != 'fq '* ]]; then
            echo "请先通过选项 4 检查并切换 $iface 到 FQ，以保留原有队列结构。"
            return 1
        fi
        read -r length < "/sys/class/net/$iface/tx_queue_len" || return 1
        state+=$'\n'"link:$iface=$length"
        found=1
    done < <(get_default_route_interfaces)
    (( found )) || { echo '未找到出口网卡。'; return 1; }
    confirm '确认临时应用，结束后恢复？' || return 0
    sudo install -d -m 755 "$RUNTIME_DIR" && atomic_write "$RUNTIME_DIR/experiment" <<< "$state" || return 1
    trap 'restore_experiment || exit 1' EXIT
    trap 'exit 1' HUP INT TERM
    write_settings "${values[@]}" || return 1
    while IFS= read -r entry; do
        [[ "$entry" == link:* ]] || continue
        iface=${entry%=*}
        sudo ip link set dev "${iface#link:}" txqueuelen 100000 || return 1
    done <<< "$state"
    read -rp '已临时应用。测速结束后按回车恢复：' _ || :
)


# 函数：确保安全规则存在（不存在则追加）
ensure_security_rule() {
    local rule="$1"
    local changed_var="$2"
    if ! grep -Fqx "$rule" "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
        echo "$rule" | sudo tee -a "$SECURITY_MODPROBE_CONF" > /dev/null || return 1
        printf -v "$changed_var" '%s' 1
    fi
}

current_kernel_disables_aead() {
    local kernel_release
    local boot_config

    kernel_release=$(uname -r)
    boot_config="/boot/config-$kernel_release"

    if [[ -r "$boot_config" ]]; then
        grep -Fqx "# CONFIG_CRYPTO_USER_API_AEAD is not set" "$boot_config"
        return $?
    fi

    if [[ -r /proc/config.gz ]] && command -v gzip >/dev/null 2>&1; then
        gzip -dc /proc/config.gz 2>/dev/null | grep -Fqx "# CONFIG_CRYPTO_USER_API_AEAD is not set"
        return $?
    fi

    return 1
}

# 函数：应用安全缓解（Dirty Frag）
apply_security_mitigations() {
    local changed=0

    sudo touch "$SECURITY_MODPROBE_CONF" || return 1
    if ! grep -Fqx "# Managed by Actions-bbr-v3" "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
        echo "# Managed by Actions-bbr-v3" | sudo tee -a "$SECURITY_MODPROBE_CONF" > /dev/null || return 1
        changed=1
    fi

    # The latest kernel builds disable CONFIG_CRYPTO_USER_API_AEAD, so remove
    # legacy algif_aead runtime blacklists written by older script versions.
    if grep -Eq '^(blacklist algif_aead|install algif_aead /bin/false)$' "$SECURITY_MODPROBE_CONF" 2>/dev/null; then
        if current_kernel_disables_aead; then
            sudo sed -i '/^blacklist algif_aead$/d' "$SECURITY_MODPROBE_CONF" || return 1
            sudo sed -i '/^install algif_aead \/bin\/false$/d' "$SECURITY_MODPROBE_CONF" || return 1
            changed=1
            echo -e "已移除旧的 algif_aead 黑名单；CVE-2026-31431 风险由当前内核配置侧收敛"
        else
            echo -e "当前运行内核尚未确认关闭 CRYPTO_USER_API_AEAD，暂保留旧的 algif_aead 黑名单"
        fi
    fi

    # Dirty Frag mitigation
    ensure_security_rule "blacklist esp4" changed || return 1
    ensure_security_rule "install esp4 /bin/false" changed || return 1
    ensure_security_rule "blacklist esp6" changed || return 1
    ensure_security_rule "install esp6 /bin/false" changed || return 1
    ensure_security_rule "blacklist rxrpc" changed || return 1
    ensure_security_rule "install rxrpc /bin/false" changed || return 1

    for mod in esp4 esp6 rxrpc; do
        if lsmod | grep -q "^$mod"; then
            if sudo modprobe -r "$mod" 2>/dev/null; then
                echo -e "已卸载 $mod 模块，当前会话已完成缓解"
            else
                echo -e "当前被占用，已写入黑名单，重启后将生效"
            fi
        fi
    done

    if [[ "$changed" -eq 1 ]]; then
        echo -e "已写入安全策略：$SECURITY_MODPROBE_CONF"
    fi
}

# 函数：获取已安装的 brian952700 内核版本
get_installed_version() {
    local profile="${1:-any}"
    local versions

    versions=$(dpkg -l 2>/dev/null | awk '/^ii/ && $2 ~ /^linux-image-/ && $2 ~ /brian952700/ {sub(/^linux-image-/, "", $2); print $2}')
    case "$profile" in
        standard)
            echo "$versions" | grep -E -- '-brian952700-bbrv3$' | sort -V | tail -n 1
            ;;
        max)
            echo "$versions" | grep -E -- '-brian952700-bbrv3-max$' | sort -V | tail -n 1
            ;;
        *)
            echo "$versions" | sort -V | tail -n 1
            ;;
    esac
}

get_arch_filter() {
    if [[ "$ARCH" == "aarch64" ]]; then
        echo "arm64"
    elif [[ "$ARCH" == "x86_64" ]]; then
        echo "x86_64"
    fi
}

get_profile_label() {
    case "${1:-standard}" in
        max) echo "BBR v3 Max（激进吞吐内核）" ;;
        *) echo "BBR v3 标准版" ;;
    esac
}

get_expected_installed_version() {
    local tag="$1"
    local profile="${2:-standard}"
    local version

    version="${tag#x86_64-}"
    version="${version#arm64-}"
    version="${version%-max}"

    if [[ "$profile" == "max" ]]; then
        echo "${version}-brian952700-bbrv3-max"
    else
        echo "${version}-brian952700-bbrv3"
    fi
}

select_kernel_profile() {
    KERNEL_PROFILE="standard"

    print_section '安装 BBR v3'
    echo -e " 1. BBR v3 标准版（推荐日常使用）"
    echo -e " 2. BBR v3 Max 激进吞吐版（自有链路测速实验）"
    printf '\n%s' '请选择内核类型 (0 返回，默认 1): '
    read -r PROFILE_CHOICE || return 1

    case "${PROFILE_CHOICE:-1}" in
        0) KERNEL_PROFILE=""; return 0 ;;
        1)
            KERNEL_PROFILE="standard"
            ;;
        2)
            KERNEL_PROFILE="max"
            echo -e "警告：BBR v3 Max 会提高探测和窗口策略的进攻性，但仍保留 loss/ECN/inflight 反馈闭环；只适合自有链路吞吐测试，不建议日常生产使用。"
            ;;
        *)
            print_status 31 '失败' '输入无效，取消安装。'
            return 1
            ;;
    esac
}

# 检查已知不兼容的 DKMS 模块，不能用跳过 postinst 的方式假装安装成功。
assert_compatible_dkms() {
    local status=""
    if command -v dkms >/dev/null 2>&1; then
        if ! status=$(sudo dkms status 2>&1); then
            echo -e "无法读取 DKMS 状态，已停止安装：\n$status"
            return 1
        fi
    fi
    if printf '%s\n' "$status" | grep -Eq '^mimic(/|,[[:space:]]*)0\.7\.1([,/[:space:]]|$)'; then
        echo -e "检测到 mimic/0.7.1：已有在本项目 7.1.8 内核上 DKMS 编译失败的报告，尚未确认目标内核兼容，已保护性停止。"
        echo -e "请先升级为已确认支持目标内核的 mimic，或继续使用发行版内核。本脚本不会删除该模块或跳过 DKMS。"
        echo -e "已有失败的详细日志：$DKMS_STATE_DIR/mimic/0.7.1/build/make.log。"
        return 1
    fi
}

is_hyperv_system() {
    [[ -d /sys/bus/vmbus ]] \
        || grep -qi 'Microsoft' "$DMI_VENDOR_FILE" 2>/dev/null \
        || { command -v systemd-detect-virt >/dev/null 2>&1 \
            && [[ "$(systemd-detect-virt 2>/dev/null)" == "microsoft" ]]; }
}

assert_cloud_kernel_config() {
    local config_file="$1"
    local symbol
    is_hyperv_system || return 0
    local symbols='HYPERV HYPERV_STORAGE HYPERV_NET PCI_HYPERV BLK_DEV_SD'
    # 以目标配置识别独立 VMBus 开关，避免按内核版本猜测布局。
    if grep -Eq '^(CONFIG_HYPERV_VMBUS=|# CONFIG_HYPERV_VMBUS is not set$)' "$config_file"; then
        symbols="$symbols HYPERV_VMBUS"
    fi
    for symbol in $symbols; do
        if ! grep -Eq "^CONFIG_${symbol}=[ym]$" "$config_file"; then
            echo -e "当前为 Hyper-V/Azure，目标内核缺少 CONFIG_${symbol}，重启可能无法挂载磁盘或联网。已拒绝安装。"
            return 1
        fi
    done
}

# 使用下载包的元数据识别内核，不信任标签或 /tmp 中的其他文件。
validate_kernel_packages() {
    local package_dir="$1"
    local deb_file package_name package_arch image_file="" headers_found=0
    local host_arch
    host_arch=$(dpkg --print-architecture) || return 1
    KERNEL_DEB_FILES=()
    KERNEL_PACKAGE_RELEASE=""
    for deb_file in "$package_dir"/*.deb; do
        [[ -f "$deb_file" ]] || continue
        if ! dpkg-deb -I "$deb_file" >/dev/null 2>&1; then
            echo -e "无法读取安装包：$deb_file；请检查下载是否完整及 dpkg 版本。"
            return 1
        fi
        package_name=$(dpkg-deb -f "$deb_file" Package) || return 1
        package_arch=$(dpkg-deb -f "$deb_file" Architecture) || return 1
        if [[ "$package_arch" != "$host_arch" ]]; then
            echo -e "安装包架构 $package_arch 与系统 $host_arch 不一致。"
            return 1
        fi
        case "$package_name" in
            linux-image-*-brian952700-bbrv3|linux-image-*-brian952700-bbrv3-max)
                [[ -z "$image_file" ]] || { echo '安装目录包含多个内核镜像，已停止。'; return 1; }
                image_file="$deb_file"
                KERNEL_PACKAGE_RELEASE="${package_name#linux-image-}"
                ;;
            linux-headers-*-brian952700-bbrv3|linux-headers-*-brian952700-bbrv3-max)
                headers_found=$((headers_found + 1))
                ;;
            *) echo "拒绝安装不属于目标内核的包：$package_name"; return 1 ;;
        esac
        KERNEL_DEB_FILES+=("$deb_file")
    done
    if [[ -z "$image_file" || "$headers_found" -ne 1 ]]; then
        echo -e "必须完整下载一个内核镜像包和对应 headers 包。"
        return 1
    fi
    for deb_file in "${KERNEL_DEB_FILES[@]}"; do
        package_name=$(dpkg-deb -f "$deb_file" Package) || return 1
        if [[ "${package_name#linux-headers-}" != "$KERNEL_PACKAGE_RELEASE" \
            && "${package_name#linux-image-}" != "$KERNEL_PACKAGE_RELEASE" ]]; then
            echo '镜像与 headers 的内核版本不一致，已停止。'
            return 1
        fi
    done
    if ! (set -o pipefail; dpkg-deb --fsys-tarfile "$image_file" \
        | tar -xOf - "./boot/config-$KERNEL_PACKAGE_RELEASE") > "$package_dir/kernel.config"; then
        echo -e "无法从内核包读取启动配置，已停止安装。"
        return 1
    fi
    assert_cloud_kernel_config "$package_dir/kernel.config"
}

backup_bootloader_state() {
    local backup_dir="$1"
    local name
    sudo mkdir -p "$backup_dir" || return 1
    for name in grub.cfg grubenv; do
        if sudo test -f "$BOOT_DIR/grub/$name"; then
            sudo cp -p "$BOOT_DIR/grub/$name" "$backup_dir/$name" || return 1
        fi
    done
}

restore_bootloader_state() {
    local backup_dir="$1"
    local name restored=0
    for name in grub.cfg grubenv; do
        if sudo test -f "$backup_dir/$name"; then
            sudo cp -p "$backup_dir/$name" "$BOOT_DIR/grub/$name" || return 1
            restored=1
        fi
    done
    if [[ "$restored" == 1 ]]; then
        echo -e "已恢复安装前的 GRUB 配置，保留原有默认引导和旧内核。请先修复软件包状态，不要重启。"
    else
        echo -e "未找到可恢复的 GRUB 快照，请通过云控制台检查引导配置，暂勿重启。"
    fi
}

assert_kernel_boot_ready() {
    local release="$1"
    local config_file="$2"
    local initrd_file="$BOOT_DIR/initrd.img-$release"
    local symbol module module_list
    if [[ "$(dpkg-query -W -f='${Status}' "linux-image-$release" 2>/dev/null)" != "install ok installed" ]] \
        || [[ ! -s "$BOOT_DIR/vmlinuz-$release" || ! -s "$initrd_file" ]]; then
        echo -e "内核包未完成配置，或缺少内核镜像/initramfs，不能重启。"
        return 1
    fi
    is_hyperv_system || return 0
    assert_cloud_kernel_config "$config_file" || return 1
    if grep -Eq '^CONFIG_(HYPERV|HYPERV_VMBUS|HYPERV_STORAGE|HYPERV_NET|PCI_HYPERV|BLK_DEV_SD)=m$' "$config_file"; then
        if ! command -v lsinitramfs >/dev/null 2>&1 \
            || ! module_list=$(sudo lsinitramfs "$initrd_file"); then
            echo -e "无法检查 Azure 启动所需的 initramfs 驱动，已停止重启流程。"
            return 1
        fi
        for symbol in HYPERV HYPERV_VMBUS HYPERV_STORAGE HYPERV_NET PCI_HYPERV BLK_DEV_SD; do
            grep -qx "CONFIG_${symbol}=m" "$config_file" || continue
            case "$symbol" in
                HYPERV)
                    # 独立 VMBus 开关存在时，以它决定驱动是否为模块。
                    grep -Eq '^CONFIG_HYPERV_VMBUS=[ym]$' "$config_file" && continue
                    module='hv[-_]vmbus'
                    ;;
                HYPERV_VMBUS) module='hv[-_]vmbus' ;;
                HYPERV_STORAGE) module='hv[-_]storvsc' ;;
                HYPERV_NET) module='hv[-_]netvsc' ;;
                PCI_HYPERV) module='pci[-_]hyperv' ;;
                BLK_DEV_SD) module='sd[-_]mod' ;;
            esac
            if ! printf '%s\n' "$module_list" | grep -Eq "/${module}\.ko(\.(xz|gz|zst))?$"; then
                echo -e "initramfs 缺少 Azure 必需模块 ${module}，不能重启。"
                return 1
            fi
        done
    fi
}

# 函数：更新已知的引导加载程序；未知引导链不能宣称可以安全重启。
update_bootloader() {
    echo -e "正在更新引导加载程序..."
    if command -v update-grub &> /dev/null; then
        echo -e "检测到 GRUB，正在执行 update-grub..."
        if sudo update-grub; then
            print_status 32 '成功' 'GRUB 更新成功！'
            return 0
        else
            print_status 31 '失败' 'GRUB 更新失败！'
            return 1
        fi
    else
        echo -e "未找到 'update-grub'。您的系统可能使用 U-Boot 或其他引导程序。"
        echo -e "软件包可能已运行自己的引导钩子，但本脚本无法确认当前引导链。请先在控制台核对引导配置，暂勿重启。"
        return 1
    fi
}

# 函数：安全地安装下载的包
install_packages() {
    local package_dir="$1"
    local audit_output backup_dir
    assert_compatible_dkms || return 1
    audit_output=$(sudo dpkg --audit) || return 1
    if [[ -n "$audit_output" ]]; then
        echo -e "系统已有未完成配置的软件包，请先修复；本次未安装新内核：\n$audit_output"
        return 1
    fi
    validate_kernel_packages "$package_dir" || return 1
    if [[ -n "${2:-}" && "$KERNEL_PACKAGE_RELEASE" != "$2" ]]; then
        echo '下载的内核与所选版本或类型不一致，已停止安装。'
        return 1
    fi
    sudo mkdir -p "$BOOT_BACKUP_DIR" || return 1
    backup_dir=$(sudo mktemp -d "$BOOT_BACKUP_DIR/install.XXXXXX") || return 1
    backup_bootloader_state "$backup_dir" || return 1
    echo -e "引导配置快照：$backup_dir"
    echo -e "开始安装新内核；保留现有内核，供引导失败时回退..."
    if sudo dpkg -i "${KERNEL_DEB_FILES[@]}" \
        && assert_kernel_boot_ready "$KERNEL_PACKAGE_RELEASE" "$package_dir/kernel.config" \
        && update_bootloader; then
        echo -e "内核软件包和引导配置已完成；当前仍在运行 $(uname -r)，重启后才能验证新内核。"
        echo -n -e "需要重启系统来加载新内核。是否立即重启？ (y/n): "
        read -r REBOOT_NOW
        if [[ "$REBOOT_NOW" == "y" || "$REBOOT_NOW" == "Y" ]]; then
            echo -e "系统即将重启..."
            sudo reboot
        else
            echo -e "操作完成。请记得稍后手动重启 ('sudo reboot') 来应用新内核。"
        fi
    else
        print_status 31 '失败' '内核安装或引导验证失败。本次未完成，禁止直接重启。'
        restore_bootloader_state "$backup_dir" || echo '恢复 GRUB 快照失败，请立即通过控制台检查引导配置。'
        echo -e "请查看上面的 dpkg/DKMS 错误；不要用跳过 DKMS 的方式强行完成安装。"
        return 1
    fi
}



fetch_asset() {
    local id="$1" url="$2" out="$3" size="$4" digest="$5" status
    local opts=(-q -fL --proto '=https' --connect-timeout 8 --speed-time 20 --speed-limit 1024
                --max-time 900 --progress-bar -o "$out.part" -w '%{http_code}')
    if ! status=$(curl "${opts[@]}" "$url"); then
        print_status 33 '注意' "直链失败（HTTP ${status:-000}），切换到 GitHub API。"
        curl "${opts[@]}" --retry 1 -H 'Accept: application/octet-stream' \
            "https://api.github.com/repos/$PROJECT_REPO/releases/assets/$id" >/dev/null ||
            { echo '备用下载也失败，已停止安装。'; return 1; }
    fi
    if [[ ! -s "$out.part" || "$(stat -c %s "$out.part")" != "$size" ]]; then
        echo '文件大小不符，已停止安装。'; return 1
    fi
    if [[ "$digest" == '-' ]]; then
        print_status 33 '警告' '此历史版本未提供 SHA-256。'
        confirm '仅使用文件大小和包元数据检查，继续？' || return 1
    elif [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] &&
        printf '%s  %s\n' "${digest#sha256:}" "$out.part" | sha256sum -c --status; then
        print_status 32 '通过' 'SHA-256 校验成功。'
    else
        echo 'SHA-256 校验失败，已停止安装。'; return 1
    fi
    mv "$out.part" "$out"
}

download_and_install_release() (
    local release_data="$1" tag="$2" profile=standard expected package_dir rows name id url size digest i=0
    [[ "$tag" != *-max ]] || profile=max
    expected=$(get_expected_installed_version "$tag" "$profile")
    rows=$(jq -er --arg tag "$tag" --arg ver "$expected" '
        [.[] | select(.tag_name == $tag) | .assets[]
        | select((.name | startswith("linux-image-"+$ver+"_") or startswith("linux-headers-"+$ver+"_"))
                 and (.name | endswith(".deb")))]
        | if length==2 and (any(.[]; .name|startswith("linux-image-"))) and
            (any(.[]; .name|startswith("linux-headers-"))) then
            .[] | [.name,.id,.browser_download_url,.size,(.digest // "-")] | @tsv
          else error("需要对应的 image 和 headers 包") end' <<< "$release_data") || return 1
    package_dir=$(mktemp -d "${TMPDIR:-/tmp}/bbrv3.XXXXXX") || return 1
    trap 'rm -rf "$package_dir"' EXIT
    while IFS=$'\t' read -r name id url size digest <&3; do
        if [[ ! "$id" =~ ^[0-9]+$ || ! "$size" =~ ^[1-9][0-9]*$ ||
              ! "$name" =~ ^linux-[a-zA-Z0-9._+-]+\.deb$ || "$url" != https://* ]]; then
            echo '发布文件信息异常，已停止。'; return 1
        fi
        printf '[%d/2] %s (%d MiB)\n' "$((++i))" "${name%%_*}" "$(((size+1048575)/1048576))"
        fetch_asset "$id" "$url" "$package_dir/$name" "$size" "$digest" || return 1
    done 3<<< "$rows"
    install_packages "$package_dir" "$expected"
)

list_tags() {
    local filter="$1" suffix=''
    [[ "$2" != max ]] || suffix='-max'
    jq -r --arg prefix "$filter-" --arg suffix "$suffix" '
        .[] | select(.draft!=true and .prerelease!=true)
        | select(.tag_name | test("^"+$prefix+"[0-9]+\\.[0-9]+\\.[0-9]+"+$suffix+"$"))
        | (.tag_name | ltrimstr($prefix) | sub("-max$";"")) as $v
        | ($v+"-brian952700-bbrv3"+$suffix+"_") as $release
        | select(all(["image","headers"][] as $kind | [.assets[] |
            select(.name | startswith("linux-"+$kind+"-"+$release) and endswith(".deb"))] | length; .==1))
        | .tag_name' | sort -Vru
}

install_version() {
    local mode="$1" profile="$2" filter label data tags tag best="" best_data="" choice installed expected page=1 count
    local choices=()
    assert_supported_kernel_install_system || return 1
    prepare_action curl jq awk sysctl || return 1
    filter=$(get_arch_filter)
    label=$(get_profile_label "$profile")
    while :; do
        printf '正在获取 %s 版本信息（第 %d 页）...\n' "$label" "$page"
        data=$(gh_api_get "https://api.github.com/repos/$PROJECT_REPO/releases?per_page=100&page=$page") ||
            { echo '版本查询失败，请检查网络或 GitHub API 限额。'; return 1; }
        check_release_api_response "$data" || return 1
        count=$(jq length <<< "$data") || return 1
        tags=$(list_tags "$filter" "$profile" <<< "$data") || return 1
        if [[ "$mode" == 1 ]]; then
            tag=${tags%%
            if (( count == 100 )); then page=$((page+1)); continue; fi
            echo '没有更多匹配的完整版本。'; return 1
        fi
        mapfile -t choices <<< "$tags"
        if [[ "$mode" == 1 ]]; then
            tag="${choices[0]}"
            installed=$(get_installed_version "$profile" || :)
            expected=$(get_expected_installed_version "$tag" "$profile")
            printf '仓库版本    %s\n已安装      %s\n正在运行    %s\n' "$tag" "${installed:-无}" "$(uname -r)"
            if [[ -n "$installed" ]] && version_ge "$installed" "$expected"; then
                echo '已安装此版本或更高版本，不自动降级。'
                [[ "$(uname -r)" == "$installed" ]] || echo '运行版本不同，请核对启动项和重启状态。'
                return 0
            fi
            break
        fi
        print_section "$label"
        for choice in "${!choices[@]}"; do printf '%3d. %s\n' "$((choice+1))" "${choices[choice]}"; done
        if (( count == 100 )); then echo '  n. 下一页'; fi
        read -rp '版本编号（0 返回）：' choice || return 1
        [[ "$choice" != 0 ]] || { RETURN_MENU=1; return 0; }
        if [[ "$choice" == n && "$count" == 100 ]]; then page=$((page+1)); continue; fi
        if [[ ! "$choice" =~ ^[1-9][0-9]{0,2}$ ]] || (( choice > ${#choices[@]} )); then
            echo '无效编号。'; return 1
        fi
        tag="${choices[choice-1]}"
        break
    done
    echo "将安装 $tag。"
    download_and_install_release "$data" "$tag"
}
\n'*}
            if [[ -n "$tag" ]] && { [[ -z "$best" ]] || version_ge "$tag" "$best"; }; then
                best=$tag
                best_data=$data
            fi
            if (( count == 100 )); then page=$((page+1)); continue; fi
            tags=$best
            data=$best_data
        fi
        if [[ -z "$tags" ]]; then
            if (( count == 100 )); then page=$((page+1)); continue; fi
            echo '没有更多匹配的完整版本。'; return 1
        fi
        mapfile -t choices <<< "$tags"
        if [[ "$mode" == 1 ]]; then
            tag="${choices[0]}"
            installed=$(get_installed_version "$profile" || :)
            expected=$(get_expected_installed_version "$tag" "$profile")
            printf '仓库版本    %s\n已安装      %s\n正在运行    %s\n' "$tag" "${installed:-无}" "$(uname -r)"
            if [[ -n "$installed" ]] && version_ge "$installed" "$expected"; then
                echo '已安装此版本或更高版本，不自动降级。'
                [[ "$(uname -r)" == "$installed" ]] || echo '运行版本不同，请核对启动项和重启状态。'
                return 0
            fi
            break
        fi
        print_section "$label"
        for choice in "${!choices[@]}"; do printf '%3d. %s\n' "$((choice+1))" "${choices[choice]}"; done
        if (( count == 100 )); then echo '  n. 下一页'; fi
        read -rp '版本编号（0 返回）：' choice || return 1
        [[ "$choice" != 0 ]] || { RETURN_MENU=1; return 0; }
        if [[ "$choice" == n && "$count" == 100 ]]; then page=$((page+1)); continue; fi
        if [[ ! "$choice" =~ ^[1-9][0-9]{0,2}$ ]] || (( choice > ${#choices[@]} )); then
            echo '无效编号。'; return 1
        fi
        tag="${choices[choice-1]}"
        break
    done
    echo "将安装 $tag。"
    download_and_install_release "$data" "$tag"
}


bootable_kernel() {
    local release="$1"
    [[ -s "$BOOT_DIR/vmlinuz-$release" && -s "$BOOT_DIR/initrd.img-$release" ]] &&
        [[ "$(dpkg-query -W -f='${Status}' "linux-image-$release" 2>/dev/null)" == "install ok installed" ]] &&
        sudo grep -Fq "vmlinuz-$release" "$BOOT_DIR/grub/grub.cfg" &&
        sudo grep -Fq "initrd.img-$release" "$BOOT_DIR/grub/grub.cfg"
}

uninstall_kernels() {
    local running pkg status release file backup='' plan action name packages
    local targets=()
    running=$(uname -r) || return 1
    packages=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'linux-image-*' 'linux-headers-*' 2>/dev/null) || return 1
    while read -r status pkg; do
        [[ "$status" == installed && "$pkg" =~ ^linux-(image|headers)-([0-9]+\.[0-9]+\.[0-9]+-brian952700-bbrv3(-max)?)$ ]] || continue
        release=${BASH_REMATCH[2]}
        [[ "$release" == "$running" ]] || targets+=("$pkg")
    done <<< "$packages"
    printf '保留运行中的内核 %s 及其头文件。\n' "$running"
    if (( ! ${#targets[@]} )); then
        echo '没有其他可卸载的项目内核。若要卸载当前版本，请先启动发行版内核。'
        return 0
    fi
    command -v update-grub >/dev/null || { echo '无法确认 GRUB，已取消卸载。'; return 1; }
    for file in "$BOOT_DIR"/vmlinuz-*; do
        release=${file##*/vmlinuz-}
        [[ "$release" != "$running" && "$release" != *-brian952700-bbrv3* ]] || continue
        if bootable_kernel "$release"; then backup=$release; break; fi
    done
    # 运行中的发行版内核本身也可作为卸载项目内核后的回退项。
    if [[ -z "$backup" && "$running" != *-brian952700-bbrv3* ]] && bootable_kernel "$running"; then backup=$running; fi
    [[ -n "$backup" ]] || { echo '未找到完整的发行版内核及 GRUB 引导项，取消卸载。'; return 1; }
    plan=$(LC_ALL=C apt-get -s purge "${targets[@]}") || return 1
    while read -r action name _; do
        case "$action" in
            Remv|Purg) [[ " ${targets[*]} " == *" $name "* ]] ||
                { echo "还会移除其他软件包 $name，取消卸载。"; return 1; } ;;
        esac
    done <<< "$plan"
    echo "保留发行版内核 $backup。将卸载以下包："
    printf '  %s\n' "${targets[@]}"
    confirm '确认卸载上述内核包？' || return 0
    if ! sudo apt-get purge "${targets[@]}" || ! update_bootloader || ! bootable_kernel "$backup"; then
        print_status 31 '失败' '卸载或引导检查未完成，请检查软件包和 GRUB，暂勿重启。'
        return 1
    fi
    print_status 32 '成功' '已卸载选定内核，保留当前运行内核。'
}

read_status() {
    local iface queue
    RUNNING=$(uname -r)
    ALGO=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) || ALGO=未知
    DEFAULT_QUEUE=$(sysctl -n net.core.default_qdisc 2>/dev/null) || DEFAULT_QUEUE=未知
    BBR_VERSION=$(modinfo -F version tcp_bbr 2>/dev/null) || BBR_VERSION=''
    ACTIVE=''
    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        queue=$(root_queue "$iface")
        ACTIVE+="${ACTIVE:+, }$iface / ${queue%% *}"
        [[ -n "$queue" ]] || ACTIVE+=未知
    done < <(get_default_route_interfaces)
    ACTIVE=${ACTIVE:-无法检测}
    STATE='未启用 BBR'
    if [[ "$ALGO" == bbr ]]; then
        STATE="BBR 已启用，版本 ${BBR_VERSION:-未知}"
        [[ "$BBR_VERSION" != 3 ]] || STATE='BBR v3 已启用'
    elif [[ "$ALGO" == 未知 ]]; then STATE='无法检测'; fi
}

show_status() {
    local os='未知' ipv6='不可用' disabled
    read_status
    if [[ -r /etc/os-release ]]; then . /etc/os-release; os="${PRETTY_NAME:-未知}"; fi
    if read -r disabled 2>/dev/null < "$IPV6_PROC_DIR/all/disable_ipv6"; then
        if [[ "$disabled" == 1 ]]; then ipv6='禁用'; else ipv6='开启'; fi
    fi
    print_section 'BBR 运行状态'
    printf '%s\n' "系统        $os / $ARCH" "运行内核    $RUNNING" "BBR 版本    ${BBR_VERSION:-无法确认}" \
        "拥塞控制    $ALGO" "默认队列    $DEFAULT_QUEUE" "出口队列    $ACTIVE" "IPv6 全局   $ipv6" "$STATE"
    if [[ -f "$SECURITY_MODPROBE_CONF" ]]; then
        echo '本项目的模块策略文件存在。'
    fi
}

print_main_menu() {
    local reset='' title='' num='' state='' line='----------------------------------------'
    local entry items=()
    local width=${COLUMNS:-} rows='' i left right group
    local labels=('' '安装或更新' '指定版本安装' '查看运行状态' 'BBR + FQ' 'BBR + FQ_CODEL'
        'BBR + FQ_PIE' 'BBR + CAKE' '亚太 TCP 调优' '卸载内核' '智能带宽优化' '清空调优配置'
        '极限测速（实验）' '禁用 IPv6' '恢复 IPv6')
    if [[ "$MENU_HAS_TTY" == 1 && -n "${TERM:-}" && "$TERM" != dumb && -z "${NO_COLOR:-}" ]]; then
        reset=$'\033[0m'; title=$'\033[36m'; num=$'\033[94m'
        if [[ "$STATE" == 'BBR v3 已启用' ]]; then state=$'\033[32m'; else state=$'\033[33m'; fi
    fi
    if [[ -z "$width" && -t 0 ]]; then read -r _ width < <(stty size 2>/dev/null) || :; fi
    [[ "$width" =~ ^[0-9]+$ ]] || width=40
    if (( width < 44 )); then line='------------------------'; fi
    for group in '内核管理 1 2 3 9' '网络加速 4 5 6 7' '网络调优 8 10 11 12' 'IPv6 13 14'; do
        read -ra items <<< "$group"
        rows+=$'\n'"$title${items[0]}$reset"$'\n'
        for ((i=1; i<${#items[@]}; i++)); do
            left=${items[i]}
            printf -v entry '%s%2d.%s %s' "$num" "$left" "$reset" "${labels[left]}"
            rows+="$entry"
            if (( width >= 44 )); then
                right=${items[++i]}
                # 固定中文双列宽度，不依赖当前 locale 的字符计数。
                case "$left" in
                    1) rows+='           ' ;;
                    3|11) rows+='       ' ;;
                    8) rows+='       ' ;;
                    4) rows+='             ' ;;
                    6) rows+='         ' ;;
                    13) rows+='          ' ;;
                esac
                printf -v entry '%s%2d.%s %s' "$num" "$right" "$reset" "${labels[right]}"
                rows+="$entry"
            fi
            rows+=$'\n'
        done
    done
    printf '%s\n%s\n%s\n%s\n%s\n%s%s\n%s\n%s' \
        "${title}BBR v3 管理   brian952700$reset" "$line" "内核  $RUNNING" \
        "拥塞  $ALGO   $state$STATE$reset" "网卡  $ACTIVE" "$rows" "$line" \
        ' 0. 退出    b. 本地命令    s. 模块策略' '请选择：'
}

main() {
    local action qdisc
    case "${1:-}" in
        status) show_status; return ;;
        update|install) prepare_action curl && install_quick_command; return ;;
        '') ;;
        *) echo '用法：b [status|update]'; return 1 ;;
    esac
    while :; do
        read_status
        print_main_menu
        read -r action || return 0
        case "$action" in
            0) return 0 ;;
            b) prepare_action curl && install_quick_command ;;
            s)
                echo '将禁用并尝试卸载 esp4、esp6、rxrpc，可能影响 IPsec 和 RxRPC 服务。'
                confirm '确认应用模块策略？' || continue
                prepare_action lsmod modprobe && apply_security_mitigations ;;
            1|2)
                select_kernel_profile || continue
                [[ -n "$KERNEL_PROFILE" ]] || continue
                install_version "$action" "$KERNEL_PROFILE" || return 1
                [[ "${RETURN_MENU:-0}" != 1 ]] || { RETURN_MENU=0; continue; } ;;
            3) show_status ;;
            4|5|6|7)
                case "$action" in 4) qdisc=fq ;; 5) qdisc=fq_codel ;; 6) qdisc=fq_pie ;; 7) qdisc=cake ;; esac
                prepare_action sysctl ip tc modprobe modinfo && apply_queue "$qdisc" ;;
            8) prepare_action sysctl awk && apply_apac_tuning ;;
            9) prepare_action && uninstall_kernels ;;
            10) apply_smart_bandwidth_tuning || return 1
                [[ "${RETURN_MENU:-0}" != 1 ]] || { RETURN_MENU=0; continue; } ;;
            11) prepare_action sysctl awk && clear_network_optimizations ;;
            12) prepare_action sysctl ip tc && apply_extreme_speedtest_tuning ;;
            13) prepare_action sysctl ip awk && disable_ipv6 ;;
            14) prepare_action sysctl awk && restore_ipv6 ;;
            *) echo '请输入 0–14、b 或 s。'; continue ;;
        esac
        return $?
    done
}

# --- 主要执行流程 ---
main "$@"
# End of Actions-bbr-v3 installer
