#!/usr/bin/env bash
# =============================================================================
# docker-nosystemd — 在沒有 systemd 的環境(容器 VPS / DinD)安裝並管理 Docker
#
# 支援:Debian / Ubuntu(官方 docker-ce 倉庫,失敗回退 docker.io)
#       Alpine(apk:docker + docker-cli-compose)
#
# 特性:
#   - 無 systemd 時以 nohup 背景啟動 dockerd(pidfile + 日誌檔)
#   - daemon.json 依環境自動生成,iptables/bridge 不可用時自動降級
#     (full → noiptables → none),storage overlay2 失敗回退 vfs
#   - 冪等自啟動配置:/etc/rc.local + /etc/profile.d/
#   - 有 systemd 的機器自動退回 systemctl enable --now docker
#   - 無掛載模式:無 CAP_SYS_ADMIN 且無 user namespace 的容器(dockerd 層存儲必死)
#     自動接管 docker 指令,改走 skopeo + umoci + chroot/proot:pull/run/ps/stop/logs/images/volume
#     與 compose up -d 等子集可直接使用(不支援端口映射/網路隔離)
#
# 功能索引(實現位置,依檔案順序;新增函數後重算行號):
#   環境偵測(detect_distro / detect_init) L91-132
#   daemon.json 生成與日誌降級分析(build_daemon_json / write_daemon_config / analyze_log_hint) L138-201
#   能力探測與網路模式判定(probe_overlay_mount_ok / probe_unshare_mount_ok / probe_unshare_userns_ok) L205-334
#   dockerd 啟停(do_start / do_stop / do_status / do_logs) L338-502
#   開機自啟(render_autostart_snippet / inject_autostart) L506-556
#   Docker 安裝(install_docker_apt / install_docker_alpine / ensure_compose / install_self) L560-691
#   模式判定(scrub_needed / mountless_needed) L695-704
#   scrub proxy(proxy_start / proxy_stop) L710-754
#   共用工具(dsnd_pkg_install / _dsnd_goarch / _dsnd_ref_norm / _dsnd_img_safe / _dsnd_tpl_fill) L757-848
#   映像清洗(install_scrub_tools / do_scrub_pull / _dsnd_json_arr_to_args) L855-953
#   容器執行核心(docker run 相容)(_dsnd_run_parse / _dsnd_run_prepare / dsnd_cmd_run / dsnd_cmd_ps / dsnd_cmd_exec) L963-2462
#   docker 指令接管與無掛載映像庫(_dsnd_docker_takeover / dsnd_ml_pull / dsnd_cmd_images / dsnd_cmd_rmi) L2458-3027
#   JSON 與映像工具(_dsnd_json_field / _dsnd_oci_config / _dsnd_load_image_config / _dsnd_materialize) L3006-3173
#   執行期檔案 / 卷 / system / compose / 總分派(dsnd_docker_volume / dsnd_compose / dsnd_docker) L3145-3782
#   安裝編排(provision_with_fallback / do_install) L3785-3908
#   摘要 / 診斷 / 用法 / 入口(print_summary / do_doctor / usage / main) L3910-4196
#
# 用法:
#   sudo ./docker-nosystemd.sh install          # 一鍵安裝 + 配置 + 啟動
#   sudo docker-nosystemd start|stop|restart    # 生命週期管理(冪等)
#   docker-nosystemd status|logs|doctor         # 狀態 / 日誌 / 診斷
# =============================================================================

set -u

# ── 可覆蓋配置(測試與特殊環境鉤子)──────────────────────────────────────
# DSND_PID_FILE      pidfile 路徑            (默認 /var/run/docker-nosystemd.pid)
# DSND_LOG_FILE      dockerd 日誌路徑         (默認 /var/log/docker-nosystemd.log)
# DSND_DOCKERD_BIN   dockerd 可執行檔        (默認 dockerd,走 PATH)
# DSND_READY_PROBE   就緒探測命令            (默認 docker info)
# DSND_READY_TIMEOUT 就緒等待秒數            (默認 30)
# DSND_CONF_FILE     daemon.json 路徑         (默認 /etc/docker/daemon.json)
# DSND_RC_LOCAL      rc.local 路徑            (默認 /etc/rc.local)
# DSND_PROFILE_DIR   profile.d 目錄           (默認 /etc/profile.d)
# DSND_BIN_PATH      自身安裝目標             (默認 /usr/local/bin/docker-nosystemd)
# DSND_OS_RELEASE    替代 os-release 檔(測試)
# DSND_INIT_PROBE_ROOT / DSND_FORCE_NO_SYSTEMD(測試 init 偵測)
# DSND_FORCE_NET_MODE   full|noiptables|none(強制網路模式,跳過探測)
# DSND_FORCE_STORAGE    overlay2|vfs(強制存儲驅動)
# DSND_PROC_STATUS      /proc/self/status 替代路徑(測試用)
# DSND_USERNS_MAP_SIZE  userns 恆等映射寬度(默認 65536;映射由子 ns 內寫 /proc/self)
# DSND_USERNS_MODE      dockerd 啟動包裝:auto(默認)| never | force(unshare -Ur)
# DSND_FORCE_INSTALL   =1 強制重裝(即使 dockerd 已存在)
# DSND_INSTALL_SCRUB   =1 強制部署映像清洗工具鏈(默認僅單映射 pull 會死環境自動部署)
# DSND_SCRUB_URL       dsnd-scrub 二進制下載基底 URL(GitHub Release)
# DSND_BIN_DIR         工具部署目錄(默認 /usr/local/bin)
# DSND_PROXY_PORT      本地 scrub proxy 埠(默認 5200;設定後 daemon.json 注入 registry-mirrors)
# DSND_PROXY_PID_FILE  scrub proxy pidfile(默認 /var/run/dsnd-scrub-proxy.pid)
# DSND_PROXY_LOG_FILE  scrub proxy 日誌(默認 /var/log/dsnd-scrub-proxy.log)
# DSND_SKOPEO_BIN      scrub-pull 用 skopeo 命令(默認 skopeo)
# DSND_DOCKER_BIN      scrub-pull 用 docker 命令(默認 docker)
# DSND_INSTALL_MOUNTLESS =1 強制部署無掛載模式(默認僅「無 CAP_SYS_ADMIN 且無 userns」環境自動部署)
# DSND_MOUNTLESS_ROOT  無掛載映像庫根目錄(默認 /var/lib/dsnd-images)
# DSND_UMOCI_BIN       無掛載模式用 umoci 命令(默認 umoci)
# DSND_EXECUTOR      auto|proot|chroot|direct    無掛載容器執行器(默認 auto)
# DSND_VOLUME_ROOT   具名卷根目錄          (默認 /var/lib/dsnd-volumes)
# DSND_REAL_DOCKER_HOME  被接管的真實 docker CLI 目錄(默認 /usr/local/lib/docker-nosystemd)
# DSND_RESOLV_CONF     注入容器的 resolv.conf 來源(默認 /etc/resolv.conf)

AUTOSTART_BEGIN="# BEGIN docker-nosystemd autostart"
AUTOSTART_END="# END docker-nosystemd autostart"
DSND_NET_MODE_RESULT=""
DSND_STORAGE_RESULT=""
DSND_MOUNTLESS_ACTIVE="${DSND_MOUNTLESS_ACTIVE:-0}"

log() { printf '[docker-nosystemd] %s\n' "$*"; }
warn() { printf '[docker-nosystemd] 警告: %s\n' "$*" >&2; }
die() { printf '[docker-nosystemd] 錯誤: %s\n' "$*" >&2; exit 1; }

# ═══════════════════════════ 偵測 ═══════════════════════════

# 輸出 debian|ubuntu|alpine;不支援時輸出 unsupported 並返回 1
detect_distro() {
    local os_release="${DSND_OS_RELEASE:-/etc/os-release}"
    if [[ ! -f "$os_release" ]]; then
        echo "unsupported"
        return 1
    fi
    local id id_like like
    id="$(grep -E '^ID=' "$os_release" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"' || true)"
    id_like="$(grep -E '^ID_LIKE=' "$os_release" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '"' || true)"
    case "$id" in
        debian | ubuntu | alpine) echo "$id"; return 0 ;;
    esac
    for like in $id_like; do
        case "$like" in
            debian) echo "debian"; return 0 ;;
            ubuntu) echo "ubuntu"; return 0 ;;
        esac
    done
    echo "unsupported"
    return 1
}

# 輸出 systemd|none
detect_init() {
    if [[ -n "${DSND_FORCE_NO_SYSTEMD:-}" ]]; then
        echo "none"
        return 0
    fi
    local root="${DSND_INIT_PROBE_ROOT:-}"
    if [[ -d "$root/run/systemd/system" ]]; then
        echo "systemd"
        return 0
    fi
    local pid1
    pid1="$(tr -d '[:space:]' < /proc/1/comm 2>/dev/null || true)"
    if [[ "$pid1" == "systemd" ]]; then
        echo "systemd"
        return 0
    fi
    echo "none"
    return 0
}

# ═════════════════════ daemon.json 生成 ═════════════════════

# build_daemon_json <iptables_ok:0|1> <bridge_ok:0|1> <storage_driver>
# 規則:bridge=0 時連帶 iptables=0(bridge none 下 iptables 管理無意義)
build_daemon_json() {
    local iptables_ok="$1" bridge_ok="$2" storage="$3"
    local nl=$'\n'
    local out='{'"$nl"
    out+="  \"storage-driver\": \"$storage\",$nl"
    if [[ "$bridge_ok" != "1" ]]; then
        iptables_ok=0
    fi
    if [[ "$iptables_ok" != "1" ]]; then
        out+="  \"iptables\": false,$nl"
        out+="  \"ip-masq\": false,$nl"
    fi
    if [[ "$bridge_ok" != "1" ]]; then
        out+="  \"bridge\": \"none\",$nl"
    fi
    out+="  \"log-driver\": \"json-file\",$nl"
    out+="  \"log-opts\": {$nl"
    out+="    \"max-size\": \"10m\",$nl"
    out+="    \"max-file\": \"3\"$nl"
    local proxy_port="${DSND_PROXY_PORT:-}"
    if [[ -n "$proxy_port" ]]; then
        out+="  },$nl"
        out+="  \"registry-mirrors\": [\"http://127.0.0.1:${proxy_port}\"],$nl"
        out+="  \"insecure-registries\": [\"127.0.0.1:${proxy_port}\"]$nl"
    else
        out+="  }$nl"
    fi
    out+='}'
    printf '%s\n' "$out"
}

# 將 daemon.json 寫入 DSND_CONF_FILE(首次會備份原檔)
write_daemon_config() { # iptables_ok bridge_ok storage
    local file="${DSND_CONF_FILE:-/etc/docker/daemon.json}"
    mkdir -p "$(dirname "$file")"
    if [[ -f "$file" && ! -f "$file.bak.nosystemd" ]]; then
        cp "$file" "$file.bak.nosystemd" || warn "無法備份原有 $file"
    fi
    build_daemon_json "$1" "$2" "$3" > "$file"
}

# 分析 dockerd 日誌,返回 storage|net|unknown 供降級決策
analyze_log_hint() {
    local logfile="${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
    [[ -f "$logfile" ]] || { echo "unknown"; return 0; }
    if grep -qiE 'overlay|storage-driver|error creating.*graph' "$logfile" 2>/dev/null; then
        echo "storage"
        return 0
    fi
    if grep -qiE 'iptables|firewalld|nat |bridge|address already in use|network' "$logfile" 2>/dev/null; then
        echo "net"
        return 0
    fi
    echo "unknown"
}

# 失敗時輸出 daemon 日誌尾部(省去手動找日誌),走 stderr 與錯誤訊息一致
dump_log_tail() { # [lines]
    local lines="${1:-20}"
    local logfile="${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
    [[ -f "$logfile" ]] || return 0
    printf '── dockerd 日誌(最後 %s 行,完整日誌:%s)──\n' "$lines" "$logfile" >&2
    tail -n "$lines" "$logfile" >&2
}

# ═════════════════════ 環境探測 ═════════════════════

probe_iptables_ok() {
    command -v iptables >/dev/null 2>&1 || return 1
    iptables -t nat -L -n >/dev/null 2>&1
}

probe_bridge_ok() {
    command -v ip >/dev/null 2>&1 || return 1
    ip link add dsndprobe0 type bridge >/dev/null 2>&1 || return 1
    ip link del dsndprobe0 >/dev/null 2>&1 || true
    return 0
}

# cgroup 掛載檢測(無特權容器缺 cgroup 時 dockerd 無法啟動)
probe_cgroup() {
    local mounts="${DSND_PROC_MOUNTS:-/proc/mounts}"
    [[ -f "$mounts" ]] || return 1
    grep -q ' cgroup2\? ' "$mounts" 2>/dev/null
}

# 輸出 v2|v1|none(v2 優先判定)
cgroup_flavor() {
    local mounts="${DSND_PROC_MOUNTS:-/proc/mounts}"
    if [[ -f "$mounts" ]]; then
        grep -q ' cgroup2 ' "$mounts" 2>/dev/null && { echo "v2"; return 0; }
        grep -q ' cgroup ' "$mounts" 2>/dev/null && { echo "v1"; return 0; }
    fi
    echo "none"
}

# 核心是否支援 overlay 檔案系統(不支援則只能用 vfs)
probe_overlay_fs() {
    local fsfiles="${DSND_PROC_FILESYSTEMS:-/proc/filesystems}"
    [[ -f "$fsfiles" ]] || return 1
    grep -qw overlay "$fsfiles" 2>/dev/null
}

# overlay 實際掛載實測:無特權容器核心支援(/proc/filesystems 有 overlay)但掛載會 EPERM,
# 只有實測才能分辨;探測用臨時目錄,結束即清理
probe_overlay_mount_ok() {
    local d
    d="$(mktemp -d 2>/dev/null)" || return 1
    mkdir -p "$d/l" "$d/w" "$d/u" "$d/m" 2>/dev/null || { rm -rf "$d"; return 1; }
    if ! mount -t overlay dsndprobe -o "lowerdir=$d/l,upperdir=$d/w,workdir=$d/u" "$d/m" >/dev/null 2>&1; then
        rm -rf "$d"
        return 1
    fi
    umount "$d/m" >/dev/null 2>&1 || true
    rm -rf "$d"
    return 0
}

# unshare(CLONE_NEWNS) 探測:Docker 註冊映像層(chrootarchive 解壓安全隔離)必需,
# 需要 CAP_SYS_ADMIN;無特權容器被拒 → docker pull/load 報
# "failed to register layer: unshare: operation not permitted"
probe_unshare_mount_ok() {
    command -v unshare >/dev/null 2>&1 || return 1
    unshare -m true >/dev/null 2>&1
}

# unprivileged user namespace 探測(rootless 運行模式的必要條件)
probe_unshare_userns_ok() {
    command -v unshare >/dev/null 2>&1 || return 1
    unshare -U true >/dev/null 2>&1
}

# 對指定進程寫入 user namespace 恆等範圍映射(uid/gid 0..N-1 → 0..N-1)。
# 範圍映射 user namespace 探測(內部寫法):由子進程在新 user namespace 內
# 直接寫 /proc/self/{setgroups,uid_map,gid_map} — 繞過父進程寫 /proc/$pid/*
# 的 ptrace 權限檢查(無特權容器常剝 CAP_SYS_PTRACE 導致外部寫法 EACCES)。
# 成功 = 容器內 root 具備寫 uid_map/gid_map 的權限(CAP_SETUID/CAP_SETGID),
# docker pull 解壓層的 lchown(任意 uid/gid)全落在 0-65535 恆等映射內 → 不再 EINVAL。
# 失敗時將具體原因記錄到全局變量 _DSND_RANGE_FAIL_REASON 供上游輸出。
# DSND_USERNS_MAP_SIZE:映射寬度(默認 65536)
# 註:內部腳本重定向採「2>/dev/null > file」順序 — 先導 stderr 再開檔,
# open 失敗的 shell 錯誤才會被吞掉,僅以非零退出碼傳遞失敗原因。
# 退出碼約定:10 = uid_map 寫入失敗;11 = gid_map 寫入失敗;其他 = ns 建立失敗。
probe_userns_range_map_ok() {
    command -v unshare >/dev/null 2>&1 || { _DSND_RANGE_FAIL_REASON="unshare 命令不可用"; return 1; }
    _DSND_RANGE_FAIL_REASON=""
    local rc=0
    # shellcheck disable=SC2016  # $1 需在子 ns 的 bash 內展開
    unshare --user bash -c '
        echo deny 2>/dev/null > /proc/self/setgroups || true
        printf "0 0 %s\n" "$1" 2>/dev/null > /proc/self/uid_map || exit 10
        printf "0 0 %s\n" "$1" 2>/dev/null > /proc/self/gid_map || exit 11
        exit 0
    ' _ "${DSND_USERNS_MAP_SIZE:-65536}" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) _DSND_RANGE_FAIL_REASON="uid_map 寫入被拒(需 CAP_SETUID)" ;;
        11) _DSND_RANGE_FAIL_REASON="gid_map 寫入被拒(需 CAP_SETGID,且需先成功 deny setgroups)" ;;
        *) _DSND_RANGE_FAIL_REASON="user namespace 建立失敗(rc=$rc)" ;;
    esac
    return 1
}

# 是否需要以 user namespace 包裝模式啟動 dockerd(unshare -Ur)。
# 原理:unshare(CLONE_NEWNS) 檢查「當前 user namespace 內」的 CAP_SYS_ADMIN;
# 無特權容器直接調用 EPERM,但若核心允許 unprivileged userns,把 dockerd 包進
# unshare -Ur 後在新 userns 內即擁有全部 caps → 映像層註冊的 unshare/mount 放行
# (rootless Docker 同原理)。返回 0 = 需要包裝。
# DSND_USERNS_MODE:auto(默認:直接 unshare -m 可行→不包;不可行且 userns 可行→包)
#                   / never(禁用)/ force(只要 userns 可行就包)
userns_wrap_needed() {
    local mode="${DSND_USERNS_MODE:-auto}"
    [[ "$mode" == "never" ]] && return 1
    if [[ "$mode" == "force" ]]; then
        probe_unshare_userns_ok
        return
    fi
    probe_unshare_mount_ok && return 1
    probe_unshare_userns_ok
}

# 讀 /proc/self/status 指定欄位值(如 Seccomp / CapEff);檔案或欄位不存在返回 1
proc_status_field() { # <欄位名> 例:Seccomp
    local f="${DSND_PROC_STATUS:-/proc/self/status}"
    [[ -f "$f" ]] || return 1
    awk -v k="$1:" '$1 == k { print $2; found = 1; exit } END { exit found ? 0 : 1 }' "$f" 2>/dev/null
}

netmode_iptables() { case "$1" in full) echo 1 ;; *) echo 0 ;; esac; }
netmode_bridge() { case "$1" in full | noiptables) echo 1 ;; *) echo 0 ;; esac; }
next_net_mode() {
    case "$1" in
        full) echo "noiptables" ;;
        noiptables) echo "none" ;;
        *) echo "none" ;;
    esac
}

# ═════════════════════ dockerd 生命週期 ═════════════════════

is_running() {
    local pidfile="${DSND_PID_FILE:-/var/run/docker-nosystemd.pid}"
    [[ -f "$pidfile" ]] || return 1
    local pid
    pid="$(cat "$pidfile" 2>/dev/null)" || return 1
    [[ -n "$pid" ]] || return 1
    kill -0 "$pid" 2>/dev/null
}

wait_daemon_ready() {
    local timeout="${DSND_READY_TIMEOUT:-30}"
    local probe="${DSND_READY_PROBE:-docker info}"
    local waited=0
    while ((waited < timeout)); do
        if bash -c "$probe" >/dev/null 2>&1 && is_running; then
            return 0
        fi
        is_running || return 1 # 進程已死,提前失敗
        sleep 1
        waited=$((waited + 1))
    done
    return 1
}

# 以範圍映射 user namespace 啟動 dockerd(內部寫法):
#   unshare --user 起的 bash 在新 ns 內直接寫 /proc/self/{setgroups,uid_map,gid_map}
#   (0..65535 恆等映射),成功後 exec dockerd → pid 全程不變。
#   內部寫 /proc/self 繞過父進程寫 /proc/$pid 的 ptrace 權限檢查
#   (無特權容器常剝 CAP_SYS_PTRACE);映射後 ns 內 root 對映射內任意
#   uid/gid 的 chown/lchown 全放行,docker pull 解壓層不再 EINVAL
#   (如 /home 的 nobody:nogroup 65534、/etc/shadow 的 gid 42)。
# 回顯 pid 供呼叫方寫入 pidfile(exec 鏈 pid 不變,kill/收養語義一致)。
launch_dockerd_userns_range() { # <dockerdbin> <logfile>
    local dockerdbin="$1" logfile="$2"
    # shellcheck disable=SC2016  # $1/$@ 需在子 ns 的 bash 內展開
    nohup unshare --user bash -c '
        echo deny 2>/dev/null > /proc/self/setgroups || true
        printf "0 0 %s\n" "$1" 2>/dev/null > /proc/self/uid_map || { echo "[dsnd] uid_map 寫入失敗,即將退出" >&2; exit 90; }
        printf "0 0 %s\n" "$1" 2>/dev/null > /proc/self/gid_map || { echo "[dsnd] gid_map 寫入失敗,即將退出" >&2; exit 91; }
        exec "$@"' _ "${DSND_USERNS_MAP_SIZE:-65536}" "$dockerdbin" >> "$logfile" 2>&1 &
    echo "$!"
}

do_start() {
    local pidfile="${DSND_PID_FILE:-/var/run/docker-nosystemd.pid}"
    local logfile="${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
    local dockerdbin="${DSND_DOCKERD_BIN:-dockerd}"
    local dpidfile="${DSND_DOCKERD_DEFAULT_PIDFILE:-/var/run/docker.pid}"
    if is_running; then
        [[ -z "${DSND_QUIET:-}" ]] && log "dockerd 已在運行 (PID $(cat "$pidfile"))"
        return 0
    fi
    mkdir -p "$(dirname "$pidfile")" "$(dirname "$logfile")"
    # 處理 dockerd 默認 pidfile(/var/run/docker.pid)殘留:
    #   - 指向活進程(如 systemd 啟動的 dockerd)→ 收養,避免啟動衝突
    #   - 指向死進程 → 刪除殘留,否則 dockerd 拒絕啟動
    if [[ -f "$dpidfile" ]]; then
        local dpid
        dpid="$(cat "$dpidfile" 2>/dev/null)" || dpid=""
        if [[ -n "$dpid" ]] && kill -0 "$dpid" 2>/dev/null; then
            echo "$dpid" > "$pidfile"
            if wait_daemon_ready; then
                [[ -z "${DSND_QUIET:-}" ]] && log "已收養運行中的 dockerd (PID $dpid)"
                return 0
            fi
            rm -f "$pidfile" # 收養失敗(未就緒/非 dockerd),回退正常啟動
        else
            rm -f "$dpidfile"
        fi
    fi
    rm -f "$pidfile"
    local pid
    if userns_wrap_needed; then
        if probe_userns_range_map_ok; then
            [[ -z "${DSND_QUIET:-}" ]] && log "以 user namespace 範圍映射模式啟動 dockerd(0-65535 恆等映射):層內任意 uid/gid chown 均在映射內"
            pid="$(launch_dockerd_userns_range "$dockerdbin" "$logfile")"
        else
            [[ -z "${DSND_QUIET:-}" ]] && log "以 user namespace 單映射包裝模式啟動 dockerd(unshare -Ur -G root):docker pull 對映射外 gid 檔案仍會 EINVAL(範圍映射不可用:${_DSND_RANGE_FAIL_REASON:-原因未知})"
            # -G root:socket group 設為 gid 0(userns 映射內);默認 docker group 的 gid
            # 不在 unshare -Ur 的單一 gid 映射內,chown docker.sock 會 EINVAL
            nohup unshare -Ur "$dockerdbin" -G root >> "$logfile" 2>&1 &
            pid=$!
        fi
    else
        nohup "$dockerdbin" >> "$logfile" 2>&1 &
        pid=$!
    fi
    echo "$pid" > "$pidfile"
    if wait_daemon_ready; then
        [[ -z "${DSND_QUIET:-}" ]] && log "dockerd 已啟動 (PID $pid)"
        if [[ -x "${DSND_SCRUB_BIN:-${DSND_BIN_DIR:-/usr/local/bin}/dsnd-scrub}" ]] && scrub_needed; then
            if proxy_start; then
                [[ -z "${DSND_QUIET:-}" ]] && log "scrub proxy 已啟動(docker pull 將自動清洗)"
            fi
        fi
        # 無掛載模式自癒:包裝在位才做(套件升級換回真實 CLI 時重新接管;重放 --restart 容器)
        _dsnd_start_hooks || true
        return 0
    fi
    if is_running; then
        warn "dockerd 進程存活但未就緒(超時 ${DSND_READY_TIMEOUT:-30}s),請檢查 $logfile"
    else
        warn "dockerd 進程已退出,請檢查 $logfile"
    fi
    return 1
}

do_stop() {
    proxy_stop
    local pidfile="${DSND_PID_FILE:-/var/run/docker-nosystemd.pid}"
    if [[ ! -f "$pidfile" ]]; then
        return 0
    fi
    local pid
    pid="$(cat "$pidfile" 2>/dev/null)" || { rm -f "$pidfile"; return 0; }
    if [[ -z "$pid" ]]; then
        rm -f "$pidfile"
        return 0
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        local i=0
        while kill -0 "$pid" 2>/dev/null && ((i < 30)); do
            sleep 0.5
            i=$((i + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$pidfile"
    [[ -z "${DSND_QUIET:-}" ]] && log "dockerd 已停止"
    return 0
}

do_restart() {
    do_stop
    sleep 1
    do_start
}

do_status() {
    local pidfile="${DSND_PID_FILE:-/var/run/docker-nosystemd.pid}"
    if is_running; then
        log "dockerd 運行中 (PID $(cat "$pidfile"))"
        return 0
    fi
    log "dockerd 未運行"
    return 1
}

do_logs() {
    local logfile="${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
    local lines=50 follow=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --follow) follow="-f" ;;
            *[0-9]*) lines="$1" ;;
        esac
        shift
    done
    [[ -f "$logfile" ]] || die "日誌不存在:$logfile(dockerd 尚未啟動過?)"
    # shellcheck disable=SC2086
    tail -n "$lines" $follow "$logfile"
}

# ═════════════════════ 自啟動注入 ═════════════════════

render_autostart_snippet() {
    local bin="${DSND_BIN_NAME:-docker-nosystemd}"
    printf '%s\n' \
        "$AUTOSTART_BEGIN" \
        "if command -v $bin >/dev/null 2>&1; then" \
        "  $bin start --quiet >/dev/null 2>&1 || true" \
        "fi" \
        "$AUTOSTART_END"
}

inject_autostart() {
    local rc_local="${DSND_RC_LOCAL:-/etc/rc.local}"
    local profile_dir="${DSND_PROFILE_DIR:-/etc/profile.d}"
    local profile_file="$profile_dir/00-docker-nosystemd.sh"

    # 1) profile.d(登入 shell 觸發)
    mkdir -p "$profile_dir"
    if [[ ! -f "$profile_file" ]] || ! grep -qF "$AUTOSTART_BEGIN" "$profile_file" 2>/dev/null; then
        {
            echo '#!/bin/sh'
            echo '# docker-nosystemd autostart(登入時確保 daemon 運行)'
            render_autostart_snippet
        } > "$profile_file"
    fi

    # 2) rc.local(若有初始化系統會執行它)
    if [[ -f "$rc_local" ]] && grep -qF "$AUTOSTART_BEGIN" "$rc_local" 2>/dev/null; then
        :
    else
        local snippet
        snippet="$(render_autostart_snippet)"
        if [[ ! -f "$rc_local" ]]; then
            {
                echo '#!/bin/sh'
                echo "$snippet"
                echo 'exit 0'
            } > "$rc_local"
        elif grep -q '^exit 0' "$rc_local"; then
            # 插入到第一個 exit 0 之前
            local tmp
            tmp="$(mktemp)"
            awk -v snippet="$snippet" '/^exit 0/ && !done { print snippet; done = 1 } { print }' \
                "$rc_local" > "$tmp"
            mv "$tmp" "$rc_local"
        else
            printf '%s\n' "$snippet" >> "$rc_local"
        fi
    fi
    chmod +x "$rc_local" 2>/dev/null || true
    return 0
}

# ═════════════════════ 安裝 ═════════════════════

require_root() {
    if [[ "$(id -u)" -ne 0 ]]; then
        warn "此命令需要 root 權限,請加 sudo 執行"
        return 1
    fi
    return 0
}

# 偵測 Docker apt 倉庫是否已配置(docker.list / docker.sources / 任何含
# download.docker.com 的來源)— 避免重複配置造成 apt 警告
docker_apt_repo_configured() {
    local dir="${DSND_APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
    local main_list="${DSND_APT_SOURCES_LIST:-/etc/apt/sources.list}"
    if [[ -f "$dir/docker.list" || -f "$dir/docker.sources" ]]; then
        return 0
    fi
    grep -rh 'download\.docker\.com' "$main_list" "$dir" 2>/dev/null | grep -q .
}

setup_docker_apt_repo() { # distro(debian|ubuntu)
    local distro="$1" codename
    local sources_dir="${DSND_APT_SOURCES_DIR:-/etc/apt/sources.list.d}"
    if docker_apt_repo_configured; then
        log "偵測到既有 Docker apt 倉庫配置,跳過重複添加"
        apt-get update -y >/dev/null 2>&1 || true
        return 0
    fi
    # shellcheck disable=SC1091
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
    [[ -n "$codename" ]] || return 1
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y ca-certificates curl >/dev/null 2>&1 || return 1
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$distro/gpg" -o /etc/apt/keyrings/docker.asc || return 1
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$distro $codename stable" \
        > "$sources_dir/docker.list"
    apt-get update -y || return 1
}

_free_mb() { # <path> — 輸出該路徑所在掛載點的可用空間(MB);df 失敗時輸出空
    df -Pm "$1" 2>/dev/null | awk 'NR==2 {print $4; exit}'
}

# 安裝前磁碟空間預檢:apt 在半殘狀態炸開會留下 not fully installed 的
# dpkg 中間態(比不裝更糟)。不足時先 apt-get clean 自救,複查仍不足才 die。
ensure_free_space() {
    [[ "${DSND_SKIP_SPACE_CHECK:-}" == "1" ]] && return 0
    local min="${DSND_MIN_FREE_MB:-500}"
    local paths=("/")
    [[ -d /var/cache/apt ]] && paths=("/var/cache/apt" "/")
    local path mb
    for path in "${paths[@]}"; do
        mb="$(_free_mb "$path")"
        [[ "$mb" =~ ^[0-9]+$ ]] || continue   # df 不可用時不擋安裝
        if (( mb < min )); then
            if command -v apt-get >/dev/null 2>&1; then
                warn "可用空間不足($path 僅 ${mb}MB < ${min}MB),清理 apt 緩存後重試…"
                apt-get clean 2>/dev/null || true
                mb="$(_free_mb "$path")"
            fi
            if (( mb < min )); then
                die "磁碟空間不足:$path 僅剩 ${mb}MB(需要 ${min}MB)。清理建議:apt-get clean / apt-get autoremove -y / dpkg --configure -a(修復中斷安裝)/ df -h 查大檔;或以 DSND_MIN_FREE_MB=<MB> 下調閾值、DSND_SKIP_SPACE_CHECK=1 跳過檢查後重試"
            fi
        fi
    done
}

install_docker_apt() { # distro
    local distro="$1"
    if command -v dockerd >/dev/null 2>&1 && [[ -z "${DSND_FORCE_INSTALL:-}" ]]; then
        log "dockerd 已安裝,跳過 engine 安裝"
        return 0
    fi
    ensure_free_space
    export DEBIAN_FRONTEND=noninteractive
    log "配置 Docker 官方 apt 倉庫($distro)…"
    if setup_docker_apt_repo "$distro"; then
        log "安裝 docker-ce + compose plugin…"
        if apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
            return 0
        fi
        warn "官方倉庫套件安裝失敗,回退發行版套件"
    else
        warn "官方倉庫不可用,改用發行版套件"
    fi
    apt-get install -y docker.io docker-compose-v2 \
        || apt-get install -y docker.io docker-compose \
        || apt-get install -y docker.io
}

install_docker_alpine() {
    if command -v dockerd >/dev/null 2>&1 && [[ -z "${DSND_FORCE_INSTALL:-}" ]]; then
        log "dockerd 已安裝,跳過 engine 安裝"
        return 0
    fi
    ensure_free_space
    log "apk 安裝 docker + compose…"
    apk add --no-cache docker docker-cli-compose
}

ensure_compose() { # distro
    if docker compose version >/dev/null 2>&1; then
        return 0
    fi
    local distro="$1"
    log "補裝 Docker Compose v2…"
    if [[ "$distro" == "alpine" ]]; then
        apk add --no-cache docker-cli-compose >/dev/null 2>&1 || true
    else
        export DEBIAN_FRONTEND=noninteractive
        apt-get install -y docker-compose-v2 >/dev/null 2>&1 \
            || apt-get install -y docker-compose-plugin >/dev/null 2>&1 \
            || true
    fi
    if docker compose version >/dev/null 2>&1; then
        return 0
    fi
    warn "docker compose 不可用(容器建議顯式安裝)"
    return 1
}

install_self() {
    local target="${DSND_BIN_PATH:-/usr/local/bin/docker-nosystemd}"
    local src="${BASH_SOURCE[0]}"
    mkdir -p "$(dirname "$target")"
    if [[ "$src" == "$target" ]] || cmp -s "$src" "$target" 2>/dev/null; then
        return 0
    fi
    cp "$src" "$target"
    chmod +x "$target"
}

# 是否為「docker pull 會死」的環境:dockerd 需要 userns 包裝(缺 CAP_SYS_ADMIN)
# 且範圍映射不可用(層內映射外 uid/gid 會 Lchown EINVAL)— 此時 scrub 流程是唯一解。
scrub_needed() {
    userns_wrap_needed && ! probe_userns_range_map_ok
}

# 是否為「無掛載模式」環境:無 CAP_SYS_ADMIN(mount ns 不可用)且連 user namespace
# 也沒有 → dockerd 的層存儲(vfs/overlay2/containerd snapshotter)全都 EPERM,
# pull/load/run 必死;唯一解是繞過 dockerd:skopeo + umoci + chroot。
mountless_needed() {
    ! probe_unshare_mount_ok && ! userns_wrap_needed
}

# ── 本地 scrub proxy 生命週期(docker pull 透明清洗)──
# dsnd-scrub proxy 在 127.0.0.1:DSND_PROXY_PORT 提供 pull-through registry,
# 層 uid/gid 歸零重簽後回供;daemon.json registry-mirrors 指向它。
# 鉤子:DSND_PROXY_PID_FILE / DSND_PROXY_LOG_FILE / DSND_SCRUB_BIN。
proxy_pidfile() {
    echo "${DSND_PROXY_PID_FILE:-/var/run/dsnd-scrub-proxy.pid}"
}

proxy_running() {
    local pf
    pf="$(proxy_pidfile)"
    [[ -f "$pf" ]] || return 1
    local pid
    pid="$(cat "$pf" 2>/dev/null)" || return 1
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

proxy_start() {
    local scrubbin="${DSND_SCRUB_BIN:-${DSND_BIN_DIR:-/usr/local/bin}/dsnd-scrub}"
    [[ -x "$scrubbin" ]] || return 1
    proxy_running && return 0
    local pf logfile
    pf="$(proxy_pidfile)"
    logfile="${DSND_PROXY_LOG_FILE:-/var/log/dsnd-scrub-proxy.log}"
    DSND_PROXY_ADDR="${DSND_PROXY_ADDR:-127.0.0.1:${DSND_PROXY_PORT:-5200}}" \
        nohup "$scrubbin" proxy >> "$logfile" 2>&1 &
    echo "$!" > "$pf"
    return 0
}

proxy_stop() {
    local pf pid i
    pf="$(proxy_pidfile)"
    [[ -f "$pf" ]] || return 0
    pid="$(cat "$pf" 2>/dev/null)" || { rm -f "$pf"; return 0; }
    [[ -z "$pid" ]] && { rm -f "$pf"; return 0; }
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
        for i in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.5
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$pf"
    return 0
}

# 以發行版套件管理器安裝套件(apt / apk;輸出靜默);無套件管理器或安裝失敗回傳非零
dsnd_pkg_install() { # <pkg...>
    if command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq >/dev/null 2>&1 || true
        apt-get install -y -qq "$@" >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
        apk add --quiet "$@" >/dev/null 2>&1
    else
        return 1
    fi
}

_dsnd_goarch() { # uname -m → skopeo --override-arch 用的 GOARCH(其他架構原樣)
    case "$(uname -m)" in
        x86_64) echo amd64 ;;
        aarch64 | arm64) echo arm64 ;;
        *) uname -m ;;
    esac
}

_dsnd_ref_norm() { # <image[:tag]> — 無 tag 且非 @digest 時補 :latest(docker pull 語義)
    local ref="$1"
    [[ "${ref##*/}" != *:* && "$ref" != *@* ]] && ref="$ref:latest"
    printf '%s\n' "$ref"
}

_dsnd_img_safe() { # <ref> → 檔名安全形式(/ 與 : 轉 _)
    local s="${1//\//_}"
    printf '%s\n' "${s//:/_}"
}

# 成對參數 <token> <value> 依序代入 <template> 後印到 stdout。
# 不用 ${var//tok/val}:bash 5.2 起 val 內的 & 代表「符合的字串」,會弄壞 guard 的 2>&1 / &&。
_dsnd_tpl_fill() { # <template> <token> <value> [<token> <value>…]
    local tpl="$1" out rest tok val
    shift
    while [[ $# -ge 2 ]]; do
        tok="$1" val="$2"
        shift 2
        out="" rest="$tpl"
        while [[ "$rest" == *"$tok"* ]]; do
            out+="${rest%%"$tok"*}$val"
            rest="${rest#*"$tok"}"
        done
        tpl="$out$rest"
    done
    printf '%s\n' "$tpl"
}

# 寫 docker CLI 包裝(POSIX sh):`docker pull REF` 經 guard 轉發 <pull_sub>,run/ps/rm(+extra)/
# stop/logs 轉發 docker-nosystemd,其餘透傳真實 docker CLI;scrub 與無掛載模式共用,後部署者覆蓋。
_dsnd_write_docker_wrapper() { # <bindir> <pull_note> <pull_sub> <pull_guard> <extra_cmds>
    local tpl
    tpl="$(cat <<'WRAPPER'
#!/bin/sh
# BEGIN docker-nosystemd pull interceptor
# 攔 `docker pull REF`(轉發 @PULL_NOTE@)與 run/ps/rm/stop/logs(轉發 chroot
# 容器體系);其餘命令原樣透傳真實 docker CLI。路徑可由環境變量覆蓋。
REAL=${DSND_REAL_DOCKER:-/usr/bin/docker}
DSND=${DSND_BIN_DIR:-/usr/local/bin}/docker-nosystemd
SCRUB=${DSND_SCRUB_BIN:-/usr/local/bin/dsnd-scrub}
[ -x "$DSND" ] || exec "$REAL" "$@"
case "$1" in
    pull)
        if [ -n "$2" ] && [ -z "$3" ] && @PULL_GUARD@; then
            exec "$DSND" @PULL_SUB@ "$2"
        fi
        ;;
    run|ps|rm@EXTRA@)
        exec "$DSND" "$@"
        ;;
    stop)
        # 帶容器名 = chroot 容器;無參(dockerd 操作)透傳
        if [ -n "$2" ]; then
            exec "$DSND" "$@"
        fi
        ;;
    logs)
        # 帶非 -f/數字參數 = chroot 容器日誌;否則透傳(dockerd 日誌)
        if [ -n "$2" ] && [ "$2" != "-f" ] && [ "$2" != "--follow" ]; then
            case "$2" in
                *[!0-9]*) exec "$DSND" "$@" ;;
            esac
        fi
        ;;
esac
exec "$REAL" "$@"
# END docker-nosystemd pull interceptor
WRAPPER
)"
    _dsnd_tpl_fill "$tpl" @PULL_NOTE@ "$2" @PULL_SUB@ "$3" @PULL_GUARD@ "$4" @EXTRA@ "${5:-}" > "$1/docker"
    chmod +x "$1/docker"
}

# 部署映像清洗工具(僅 scrub 環境;DSND_INSTALL_SCRUB=1 強制):
#   1. dsnd-scrub 靜態二進制(GitHub Release 下載,鉤子 DSND_SCRUB_URL 覆蓋基底 URL)
#   2. skopeo(apt/apk,無 daemon 的映像下載器)
#   3. /usr/local/bin/docker 包裝:攔 `docker pull REF` 轉發 scrub-pull,其餘原樣透傳
# 任何一步失敗僅 warn 不 die(scrub 是增益功能)。
install_scrub_tools() {
    if [[ "${DSND_INSTALL_SCRUB:-0}" != "1" ]] && ! scrub_needed; then
        return 0
    fi
    # 先冪等停舊 scrub proxy,釋放其佔用的 dsnd-scrub 二進制 —
    # 否則 curl 下載覆蓋執行中的二進制會 ETXTBSY(curl: (23) write 失敗)。
    # (do_install 中本函數在 provision/do_stop 之前執行,舊 proxy 此時仍在運行)
    proxy_stop || true
    local bindir="${DSND_BIN_DIR:-/usr/local/bin}"
    local arch
    arch="$(_dsnd_goarch)"
    case "$arch" in
        amd64 | arm64) ;;
        *) warn "dsnd-scrub 未支援此架構($arch),跳過 scrub 工具部署"; return 1 ;;
    esac
    local base_url="${DSND_SCRUB_URL:-https://github.com/s12ryt/s12ryt-nosystemd-docker/releases/download/v1.1.2-scrub}"
    local scrubbin="${DSND_SCRUB_BIN:-$bindir/dsnd-scrub}"
    mkdir -p "$bindir"
    if curl -fsSL -o "$scrubbin" "$base_url/dsnd-scrub-linux-$arch"; then
        chmod +x "$scrubbin"
        log "dsnd-scrub 二進制已部署:$scrubbin"
    else
        rm -f "$scrubbin"
        warn "dsnd-scrub 下載失敗($base_url/dsnd-scrub-linux-$arch);可用 DSND_SCRUB_URL 覆蓋或手動部署"
        return 1
    fi
    if ! command -v "${DSND_SKOPEO_BIN:-skopeo}" >/dev/null 2>&1; then
        log "安裝 skopeo(無 daemon 映像下載器)…"
        dsnd_pkg_install skopeo || warn "skopeo 安裝失敗(或找不到套件管理器);scrub-pull 將不可用"
    fi
    # shellcheck disable=SC2016  # guard 內的 $SCRUB 由包裝(POSIX sh)執行期展開
    _dsnd_write_docker_wrapper "$bindir" "映像清洗 scrub-pull" scrub-pull \
        '[ -x "$SCRUB" ] && command -v skopeo >/dev/null 2>&1' ""
    log "docker 包裝已部署:$bindir/docker(pull 清洗轉發;run/ps/rm/stop/logs 轉發 chroot 容器體系)"
    log "注意:docker compose 內建的自動 pull 不經包裝;compose 環境請先 docker pull 各映像再 up"
}

# scrub-pull:skopeo 下載(不解壓)→ dsnd-scrub 歸零重簽 → docker load
# 鉤子:DSND_SKOPEO_BIN / DSND_SCRUB_BIN / DSND_DOCKER_BIN(默認 docker)
do_scrub_pull() {
    local ref="${1:?用法:docker-nosystemd scrub-pull <image>[:tag]}"
    # 無 tag 時補 :latest(docker pull 語義):否則 skopeo docker-archive 的 RepoTags
    # 為空,docker load 後映像無 tag,docker run <ref> 會觸發原生 pull 反而失敗
    ref="$(_dsnd_ref_norm "$ref")"
    local scrubbin="${DSND_SCRUB_BIN:-/usr/local/bin/dsnd-scrub}"
    local skopeobin="${DSND_SKOPEO_BIN:-skopeo}"
    local dockerbin="${DSND_DOCKER_BIN:-docker}"
    [[ -x "$scrubbin" ]] || die "dsnd-scrub 不存在($scrubbin);請重新執行 install 或手動部署"
    command -v "$skopeobin" >/dev/null 2>&1 || die "skopeo 不可用;請安裝(apt-get install -y skopeo)"
    local tmp_raw tmp_clean
    # busybox mktemp(Alpine)要求模板以 X 結尾,不支援 .tar 後綴
    tmp_raw="$(mktemp "${TMPDIR:-/tmp}/dsnd-pull-raw.XXXXXX")"
    tmp_clean="$(mktemp "${TMPDIR:-/tmp}/dsnd-pull-clean.XXXXXX")"
    # shellcheck disable=SC2064 # trap 展開此刻的變量
    trap "rm -f '$tmp_raw' '$tmp_clean'" RETURN
    log "下載映像(不經 dockerd):$ref"
    # docker-archive:file:repo:tag — 第三段 tag 讓 skopeo 把 RepoTags 寫進
    # manifest.json(load 後映像帶 tag);@digest 引用無 tag 可寫,保持無 tag
    local _dst="docker-archive:$tmp_raw"
    [[ "$ref" != *@* ]] && _dst="$_dst:$ref"
    "$skopeobin" copy "docker://$ref" "$_dst" || die "skopeo 下載失敗:$ref"
    log "清洗層 uid/gid → 0:0 並重簽 digest 鏈…"
    "$scrubbin" file "$tmp_raw" "$tmp_clean" || die "dsnd-scrub 清洗失敗"
    log "匯入本機 dockerd…"
    "$dockerbin" load -i "$tmp_clean" || die "docker load 失敗(映像:$ref)"
    log "完成:$ref 已以清洗後形式載入(屬主全為 root:root)"
}

# 解析 JSON 陣列為逐行輸出(供 mapfile):可多行縮排、元素可含逗號與轉義引號
# (skopeo inspect 的真實輸出格式);空陣列/null/非陣列輸出空。
_dsnd_json_arr_to_args() { # <[ ... ]>
    local s="${1:-}" elem ch
    s="${s#"${s%%[![:space:]]*}"}"
    [[ "$s" == \[* ]] || return 0
    s="${s:1}"
    while [[ -n "$s" ]]; do
        s="${s#"${s%%[![:space:],]*}"}"
        [[ "$s" != "]"* ]] || break
        if [[ "$s" == \"* ]]; then
            elem=""
            s="${s:1}"
            while [[ -n "$s" && "$s" != \"* ]]; do
                ch="${s:0:1}"
                s="${s:1}"
                if [[ "$ch" == \\ && -n "$s" ]]; then
                    ch="${s:0:1}"
                    s="${s:1}"
                fi
                elem+="$ch"
            done
            s="${s:1}"
        else
            elem="${s%%[,]*}"
            s="${s#*,}"
        fi
        printf '%s\n' "$elem"
    done
    return 0
}

# ═════════════════════ 容器執行核心(docker run 相容)═════════════════════
# 無掛載模式的容器 = umoci 解包的 rootfs + chroot / proot 執行。狀態目錄:
#   $DSND_CHROOT_ROOT/containers/<name>/meta.env(M_* 變數,可直接 source)與 exit(退出記錄)
#   $DSND_CHROOT_ROOT/runs/<name>/rootfs(proot)或 runs/<name>(chroot)
#   $DSND_CHROOT_ROOT/logs/<name>.log
# 背景 -d 以 setsid 獨立進程組啟動;stop/kill 對整組送信號;waiter 記錄退出碼後清組。
# 鉤子:DSND_CHROOT_ROOT / DSND_VOLUME_ROOT / DSND_EXECUTOR(proot|chroot|auto)/ DSND_DOCKER_BIN

_dsnd_cbase() { echo "${DSND_CHROOT_ROOT:-/var/lib/dsnd-chroot}"; }
_dsnd_volroot() { echo "${DSND_VOLUME_ROOT:-/var/lib/dsnd-volumes}"; }
_dsnd_now() { echo "${EPOCHSECONDS:-$(date +%s)}"; }

# 背景 waiter:容器命令結束後記錄「退出碼 時間」,再清掉同組殘餘進程。
# trap 改寫而非忽略:被忽略的信號會被子女繼承,容器就收不到 TERM。
# shellcheck disable=SC2034
read -r -d '' _DSND_WAITER <<'WAITER' || true
trap ':' TERM INT HUP
"$@" & c=$!
while :; do wait "$c"; rc=$?; if ((rc > 128)) && kill -0 "$c" 2>/dev/null; then continue; fi; break; done
printf '%s %s\n' "$rc" "$EPOCHSECONDS" > "$DSND_CR_EXIT" 2>/dev/null
kill -KILL -- "-$$" 2>/dev/null
exit 0
WAITER

_dsnd_real_cli() { # 真實 docker CLI 路徑:接管後在 $home/docker;否則 PATH 上第一個非包裝
    local home="${DSND_REAL_DOCKER_HOME:-/usr/local/lib/docker-nosystemd}" d p
    [[ -n "${DSND_REAL_CLI:-}" ]] || {
        if [[ -x "$home/docker" ]]; then
            DSND_REAL_CLI="$home/docker"
        else
            local -a _dirs=()
            IFS=':' read -r -a _dirs <<< "$PATH"
            for d in "${_dirs[@]}"; do
                [[ "$d" == "${DSND_BIN_DIR:-/usr/local/bin}" ]] && continue
                p="$d/docker"
                if [[ -f "$p" && -x "$p" ]] && ! grep -qs 'BEGIN docker-nosystemd' "$p"; then
                    DSND_REAL_CLI="$p"
                    break
                fi
            done
        fi
        DSND_REAL_CLI="${DSND_REAL_CLI:-}"
    }
    [[ -n "$DSND_REAL_CLI" ]] || { echo "[docker-nosystemd] 錯誤: 找不到真實 docker CLI(尚未接管或已被移除)" >&2; return 1; }
    echo "$DSND_REAL_CLI"
}

_dsnd_exec_real() { # <docker 參數…> — 交給真實 CLI
    local real
    real="$(_dsnd_real_cli)" || return 127
    exec "$real" "$@"
}

_dsnd_ago() { # <epoch> — docker 式相對時間
    local d
    d=$((${EPOCHSECONDS:-$(date +%s)} - $1))
    if ((d < 1)); then echo "Less than a second"
    elif ((d < 60)); then echo "$d seconds"
    elif ((d < 120)); then echo "About a minute"
    elif ((d < 3600)); then echo "$((d / 60)) minutes"
    elif ((d < 7200)); then echo "About an hour"
    elif ((d < 86400)); then echo "$((d / 3600)) hours"
    elif ((d < 172800)); then echo "About a day"
    elif ((d < 604800)); then echo "$((d / 86400)) days"
    elif ((d < 1209600)); then echo "About a week"
    elif ((d < 2592000)); then echo "$((d / 604800)) weeks"
    elif ((d < 5184000)); then echo "About a month"
    elif ((d < 31536000)); then echo "$((d / 2592000)) months"
    elif ((d < 63072000)); then echo "About a year"
    else echo "$((d / 31536000)) years"; fi
}

_dsnd_iso() { # <epoch> — RFC3339 UTC
    date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "1970-01-01T00:00:00Z"
}

_dsnd_epoch() { # <RFC3339 時間> — epoch;解析失敗回 0
    date -u -d "$1" +%s 2>/dev/null || echo 0
}

_dsnd_json_str() { # <字串> — JSON 字串字面值(含引號)
    local s="${1//\\/\\\\}" o='"' ch i
    s="${s//\"/\\\"}"
    for ((i = 0; i < ${#s}; i++)); do
        ch="${s:i:1}"
        case "$ch" in
            $'\n') o+='\n' ;;
            $'\r') o+='\r' ;;
            $'\t') o+='\t' ;;
            *) o+="$ch" ;;
        esac
    done
    printf '%s"\n' "$o"
}

_dsnd_json_arr() { # <項目…> — JSON 陣列(各項以字串處理)
    local o='[' f=0 x
    for x in "$@"; do
        ((f)) && o+=','
        o+="$(_dsnd_json_str "$x")"
        f=1
    done
    printf '%s]\n' "$o"
}

_dsnd_human_kb() { # <KB> — docker 風格大小(容忍空值與非數字)
    local k="${1:-0}"
    k="${k//[^0-9]/}"
    k="${k:-0}"
    if (( k < 1024)); then echo "${k}kB"
    elif (( k < 1048576)); then echo "$(( k / 1024)).$(( (k % 1024) * 10 / 1024))MB"
    else echo "$(( k / 1048576)).$(( (k % 1048576) * 10 / 1048576))GB"; fi
}

_dsnd_print_table() { # <表頭欄位…>;stdin = 資料列(TAB 分隔)
    { printf '%s\n' "$(IFS=$'\t'; echo "$*")"; cat; } | _dsnd_table_tab
}

# docker --format 的 Go template → jq 運算式。支援:字面文字、{{.}}、{{.A.B}}、{{json .X}}、
# {{println .X}}、{{range .X}}…{{end}}、{{if .X}}…{{else}}…{{end}}、{{- -}} 修剪;其餘回傳 1。
_dsnd_tpl_expr() { # <template 片段> — 輸出等價 jq 字串運算式
    local t="$1" out='' chunk act field inner els rest
    local open='{{' close='}}'
    while [[ "$t" == *"$open"* ]]; do
        chunk="${t%%"$open"*}"
        t="${t#*"$open"}"
        if [[ "$t" != *"$close"* ]]; then out+="$(_dsnd_json_str "$chunk")+"; t="$open$t"; break; fi
        act="${t%%"$close"*}"
        t="${t#*"$close"}"
        if [[ "$act" == -* ]]; then chunk="${chunk%"${chunk##*[![:space:]]}"}"; act="${act#-}"; fi
        if [[ "$act" == *- ]]; then act="${act%-}"; t="${t#"${t%%[![:space:]]*}"}"; fi
        act="${act#"${act%%[![:space:]]*}"}"
        act="${act%"${act##*[![:space:]]}"}"
        out+="$(_dsnd_json_str "$chunk")+"
        case "$act" in
            '') ;;
            .) out+='.' ;;
            .*) out+="($act|nv|tostring)" ;;
            'json '*) out+="(${act#json }|nv|tojson)" ;;
            'println '*) out+="(${act#println }|nv|tostring)+\"\n\"" ;;
            'range '*)
                field="${act#range }"
                inner="${t%%"$open"end*}"
                t="${t#*"$open"end}"
                t="${t#*"$close"}"
                out+="((($field)//[])|map($(_dsnd_tpl_expr "$inner")))|join(\"\"))"
                ;;
            'if '*)
                field="${act#if }"
                rest="${t%%"$open"end*}"
                t="${t#*"$open"end}"
                t="${t#*"$close"}"
                if [[ "$rest" == *"$open"else* ]]; then
                    inner="${rest%%"$open"else*}"
                    els="${rest#*"$open"else}"
                    els="${els#"${els%%[![:space:]]*}"}"
                    els="${els#*"$close"}"
                else inner="$rest"; els=''; fi
                out+="(if ($field) then ($(_dsnd_tpl_expr "$inner")) else ($(_dsnd_tpl_expr "$els")) end)"
                ;;
            *) return 1 ;;
        esac
        out+='+'
    done
    [[ -n "$t" ]] && out+="$(_dsnd_json_str "$t")+"
    out="${out%+}"
    [[ -n "$out" ]] || out='""'
    printf '%s' "$out"
}

_dsnd_fmt_output() { # <ID 欄標題> <JSON 陣列> <Go template> — 以 jq 套用 docker --format;無法處理回傳 1
    local idtitle="$1" json="$2" tpl="$3" prog hdr='' f t pat
    command -v jq >/dev/null 2>&1 || { warn "找不到 jq:--format 改用預設輸出"; return 1; }
    tpl="${tpl//\\t/$'\t'}"
    tpl="${tpl//\\n/$'\n'}"
    if [[ "$tpl" == 'table '* ]]; then
        tpl="${tpl#table }"
        hdr="$tpl"
        while [[ "$hdr" == *'{{.'* ]]; do
            f="${hdr#*{{.}"; f="${f%%\}\}*}"
            [[ -n "$f" ]] || break
            if [[ "$f" == ID ]]; then t="$idtitle"; else
                t="$(printf '%s' "$f" | sed -E 's/([a-z0-9])([A-Z])/\1 \2/g')"
                t="${t^^}"
            fi
            pat="{{.$f}}"
            hdr="${hdr//"$pat"/$t}"
        done
    fi
    prog="$(_dsnd_tpl_expr "$tpl")" || { warn "不支援的 --format 語法:$tpl(改用預設輸出)"; return 1; }
    if [[ -z "$hdr" ]]; then
        jq -r 'def nv: if . == null then "<no value>" else . end; .[] | ('"$prog"')' <<<"$json"
        return 0
    fi
    {
        printf '%s\n' "$hdr"
        jq -r 'def nv: if . == null then "<no value>" else . end; .[] | ('"$prog"')' <<<"$json"
    } | _dsnd_table_tab
    return 0
}

_dsnd_table_tab() { # stdin 各行(TAB 分隔)以表格式對齊輸出;首行為表頭
    local -a lines row
    local line i n=0 cell
    mapfile -t lines
    [[ ${#lines[@]} -gt 0 ]] || return 0
    IFS=$'\t' read -r -a row <<<"${lines[0]}"
    n=${#row[@]}
    local -a w=()
    for ((i = 0; i < n; i++)); do w[i]=0; done
    for line in "${lines[@]}"; do
        IFS=$'\t' read -r -a row <<<"$line"
        for ((i = 0; i < n; i++)); do cell="${row[i]:-}"; (( ${#cell} > w[i] )) && w[i]=${#cell}; done
    done
    for line in "${lines[@]}"; do
        IFS=$'\t' read -r -a row <<<"$line"
        for ((i = 0; i < n; i++)); do printf '%-*s' "$((w[i] + 3))" "${row[i]:-}"; done
        printf '\n'
    done
    return 0
}

_dsnd_bg_spawn() { # <logfile> <exitfile> <cmd…> — 以獨立進程組在後台執行;DSND_BG_PID = 組長 PID
    local logfile="$1" exitfile="$2"
    shift 2
    DSND_CR_EXIT="$exitfile" nohup setsid bash -c "$_DSND_WAITER" dsnd "$@" >>"$logfile" 2>&1 </dev/null &
    DSND_BG_PID=$!
}

_dsnd_user_ids() { # <user[:group]> <rootfs> — 輸出 uid:gid(名稱查 rootfs 的 passwd/group)
    local u="${1%%:*}" g='' r="$2" line
    [[ "$1" == *:* ]] && g="${1#*:}"
    [[ "$u" =~ ^[0-9]+$ ]] || {
        line="$(grep -m1 "^$u:" "$r/etc/passwd" 2>/dev/null)" || true
        [[ -n "$line" ]] || die "unable to find user $u: no matching entries in passwd file"
        u="${line#*:}"; u="${u%%:*}"
        [[ -z "$g" ]] && { g="${line#*:*:*:}"; g="${g%%:*}"; }
    }
    [[ -z "$g" ]] && g=0
    if [[ ! "$g" =~ ^[0-9]+$ ]]; then
        line="$(grep -m1 "^$g:" "$r/etc/group" 2>/dev/null)" || true
        [[ -n "$line" ]] || die "unable to find group $g: no matching entries in group file"
        g="${line#*:}"; g="${g%%:*}"
    fi
    echo "$u:$g"
}

_dsnd_user_home() { grep -m1 "^$1:" "$2/etc/passwd" 2>/dev/null | cut -d: -f6; }

_dsnd_proot_ok() { command -v proot >/dev/null 2>&1 && proot -r / /bin/true >/dev/null 2>&1; }

_dsnd_proot_koe() { proot -r / --kill-on-exit /bin/true >/dev/null 2>&1; } # proot 5.1 以前無此選項

_dsnd_chroot_probe_dir() { mktemp -d 2>/dev/null; } # 可覆寫以便測試
_dsnd_chroot_ok() { # 受限容器常缺 CAP_SYS_CHROOT;chroot / 可能被當無操作而假成功,必須用真實子目錄探測
    local d out
    command -v chroot >/dev/null 2>&1 || return 1
    d="$(_dsnd_chroot_probe_dir)" || return 1
    [[ -n "$d" ]] || return 1
    out="$(LC_ALL=C chroot "$d" /bin/true 2>&1)"
    rmdir "$d" 2>/dev/null
    case "$out" in *ermitted*|*"annot chroot"*|*"hange root"*) return 1 ;; esac
    return 0
}

_dsnd_executor_pick() { # 輸出 proot|chroot|direct(DSND_EXECUTOR=proot|chroot|direct|auto;auto 實測 proot → chroot → direct)
    local ex="${DSND_EXECUTOR:-auto}"
    if [[ "$ex" == auto ]]; then
        if _dsnd_proot_ok; then ex=proot
        elif _dsnd_chroot_ok; then ex=chroot
        else ex=direct; fi
    fi
    echo "$ex"
}

# shellcheck disable=SC2016  # 內嵌腳本於容器執行時才展開
_DSND_DIRECT_SH='R=$1; W=$2; LD=$3; LP=$4; shift 4
OLDPATH=${PATH:-}
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH
if ! cd "$R$W" 2>/dev/null; then cd "$R" || exit 1; fi
p=$1; shift
prog=
case "$p" in
    */*) if [ -x "$R$p" ]; then prog=$R$p; elif [ -x "$p" ]; then prog=$p; fi ;;
    *) for d in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
            if [ -x "$R$d/$p" ]; then prog=$R$d/$p; break; fi
        done ;;
esac
if [ -z "$prog" ]; then echo "docker-nosystemd: 找不到可執行檔:$p" >&2; exit 127; fi
if [ "$(head -c 2 "$prog" 2>/dev/null)" = "#!" ]; then
    line=$(head -n 1 "$prog"); line=${line#\#!}
    set -- $line "$prog" "$@"
    p=$1; shift
    if [ -x "$R$p" ]; then prog=$R$p; else prog=$p; fi
fi
if [ -n "$OLDPATH" ]; then PATH=$OLDPATH; export PATH; fi
if [ -n "$LD" ]; then exec "$LD" --library-path "$LP" "$prog" "$@"; fi
exec "$prog" "$@"'

_dsnd_direct_ld() { # <rootfs> — 輸出映像內的動態載入器(找不到 return 1)
    local r="$1" c
    for c in lib64/ld-linux-x86-64.so.2 lib/ld-linux-x86-64.so.2 lib/ld-linux-aarch64.so.1 lib64/ld-linux-aarch64.so.1; do
        if [[ -e "$r/$c" ]]; then printf '%s\n' "$r/$c"; return 0; fi
    done
    for c in "$r"/lib/ld-musl-*.so.1; do
        if [[ -e "$c" ]]; then printf '%s\n' "$c"; return 0; fi
    done
    return 1
}

_dsnd_direct_libpath() { # <rootfs> — 輸出映像內的函式庫搜尋路徑(以 : 分隔)
    local r="$1" d out=""
    for d in lib64 usr/lib64 lib usr/lib usr/local/lib lib/x86_64-linux-gnu usr/lib/x86_64-linux-gnu; do
        if [[ -d "$r/$d" ]]; then out="${out:+$out:}$r/$d"; fi
    done
    printf '%s\n' "$out"
}

_dsnd_direct_link() { # <容器內絕對路徑> <實體目標> [容器目錄] — 宿主根建 symlink(不覆蓋既有檔案)
    local p="$1" tgt="$2" crdir="${3:-}" host="${DSND_DIRECT_ROOT:-}" link
    link="$host$p"
    if [[ -L "$link" ]]; then
        if [[ "$(readlink "$link")" == "$tgt" ]]; then return 0; fi
        warn "$p 已是其他 symlink:不覆蓋(direct 執行器可能找不到容器檔案)"
        return 0
    fi
    if [[ -e "$link" ]]; then
        warn "$p 已存在於宿主:不覆蓋(direct 執行器可能找不到容器檔案)"
        return 0
    fi
    mkdir -p "$(dirname "$link")" 2>/dev/null || true
    if ln -s "$tgt" "$link" 2>/dev/null; then
        if [[ -n "$crdir" ]]; then mkdir -p "$crdir"; printf '%s\n' "$p" >>"$crdir/links"; fi
        return 0
    fi
    warn "無法建立 $p symlink:direct 執行器可能找不到容器檔案"
    return 0
}

_dsnd_direct_unlink() { # <容器目錄> — 移除該容器建立的宿主 symlink
    local crdir="$1" host="${DSND_DIRECT_ROOT:-}" p
    if [[ ! -f "$crdir/links" ]]; then return 0; fi
    while IFS= read -r p; do
        if [[ -L "$host$p" ]]; then rm -f "$host$p"; fi
    done <"$crdir/links"
    rm -f "$crdir/links"
    return 0
}

_dsnd_no_executor_msg() { # 無可用執行器時的說明(區分未安裝 proot 與 proot 無法執行)
    if command -v proot >/dev/null 2>&1; then
        echo "此環境不允許 chroot(缺 CAP_SYS_CHROOT),且 proot 無法執行(平台多半禁止 ptrace):請改用允許 chroot 或 ptrace 的環境"
    else
        echo "此環境不允許 chroot(缺 CAP_SYS_CHROOT),且找不到可用的 proot:請執行 apt-get install -y proot(或自備靜態 proot 置於 PATH)後重試"
    fi
}

_dsnd_exec_prefix() { # <rootfs> <執行器> <uid:gid> <src dst>… — 組 EXEC_CMD(執行器前綴 + 掛載)
    local r="$1" ex="$2" ids="$3"
    local uid="${ids%%:*}" gid="${ids#*:}"
    shift 3
    EXEC_CMD=()
    if [[ "$ex" == proot ]]; then
        command -v proot >/dev/null 2>&1 || die "找不到 proot:請安裝 proot 或設 DSND_EXECUTOR=chroot"
        if [[ "$uid" != 0 ]]; then
            if command -v setpriv >/dev/null 2>&1; then
                EXEC_CMD+=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
            else
                warn "找不到 setpriv:容器以 root 執行(--user 未生效)"
            fi
        fi
        EXEC_CMD+=(proot -r "$r" -b /dev -b /proc -b /sys -b /tmp)
        while [[ $# -ge 2 ]]; do EXEC_CMD+=(-b "$1:$2"); shift 2; done
        EXEC_CMD+=(-w "${RUN_WD:-/}")
        if _dsnd_proot_koe; then EXEC_CMD+=(--kill-on-exit); fi
    elif [[ "$ex" == direct ]]; then
        local ld libs
        ld="$(_dsnd_direct_ld "$r")" || ld=""
        if [[ -z "$ld" ]]; then warn "映像內找不到動態載入器:假設為靜態連結程式(direct 執行器)"; fi
        libs="$(_dsnd_direct_libpath "$r")"
        if [[ "$uid" != 0 ]]; then
            if command -v setpriv >/dev/null 2>&1; then
                EXEC_CMD+=(setpriv --reuid="$uid" --regid="$gid" --clear-groups)
            else
                warn "找不到 setpriv:容器以 root 執行(--user 未生效)"
            fi
        fi
        while [[ $# -ge 2 ]]; do _dsnd_direct_link "$2" "$1" "${RUN_CRDIR:-}"; shift 2; done
        EXEC_CMD+=(/bin/sh -c "$_DSND_DIRECT_SH" sh "$r" "${RUN_WD:-/}" "$ld" "$libs")
    else
        if [[ "$uid" != 0 ]]; then EXEC_CMD+=(chroot "--userspec=$uid:$gid" "$r"); else EXEC_CMD+=(chroot "$r"); fi
        # shellcheck disable=SC2016  # sh -c 內的 $0/$@ 於容器內展開
        [[ -n "${RUN_WD:-}" ]] && EXEC_CMD+=(/bin/sh -c 'cd "$0" >/dev/null 2>&1 || exit 1; exec "$@"' "$RUN_WD")
    fi
    return 0
}

_dsnd_opt_kind() { # <長選項> — value|bool|unknown
    case "$1" in
        --attach | --blkio-weight | --blkio-weight-device | --cap-add | --cap-drop | --cgroup-parent | --cgroupns | --cidfile | --cpu-period | --cpu-quota | --cpu-rt-period | --cpu-rt-runtime | --cpu-shares | --cpus | --cpuset-cpus | --cpuset-mems | --detach-keys | --device | --device-cgroup-rule | --device-read-bps | --device-read-iops | --device-write-bps | --device-write-iops | --dns | --dns-option | --dns-search | --domainname | --entrypoint | --env | --env-file | --expose | --gpus | --group-add | --health-cmd | --health-interval | --health-retries | --health-start-period | --health-timeout | --hostname | --ip | --ip6 | --ipc | --isolation | --label | --label-file | --link | --link-local-ips | --log-driver | --log-opt | --mac-address | --memory | --memory-reservation | --memory-swap | --memory-swappiness | --mount | --name | --net | --network | --network-alias | --alias | --oom-score-adj | --pid | --pids-limit | --platform | --publish | --pull | --restart | --runtime | --security-opt | --shm-size | --stop-signal | --stop-timeout | --storage-opt | --sysctl | --tmpfs | --ulimit | --user | --userns | --uts | --volume | --volume-from | --volumes-from | --workdir | --add-host)
            echo value ;;
        --detach | --init | --interactive | --no-healthcheck | --privileged | --publish-all | --read-only | --read-only-tmpfs | --rm | --sig-proxy | --tty)
            echo bool ;;
        *) echo unknown ;;
    esac
}

_dsnd_env_file() { # <file> — 逐行 KEY=VAL(略過空行與註解)加入 RUN_ENV
    local line
    [[ -f "$1" ]] || die "unable to read env file '$1': open $1: no such file or directory"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == '' || "$line" == \#* ]] && continue
        RUN_ENV+=("$line")
    done <"$1"
    return 0
}

_dsnd_label_file() { # <file> — 逐行 k=v 加入 RUN_LABELS
    local line
    [[ -f "$1" ]] || die "unable to read label file '$1': open $1: no such file or directory"
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == '' || "$line" == \#* ]] && continue
        RUN_LABELS+=("$line")
    done <"$1"
    return 0
}

_dsnd_add_bind() { # <src> <dst> — 具名卷轉宿主路徑;相對路徑補 $PWD
    local src="$1" dst="$2"
    [[ "$dst" == /* ]] || die "invalid mount config for type \"bind\": invalid path: $dst"
    case "$src" in
        /*) ;;
        . | ./* | .. | ../*) src="$PWD/$src" ;;
        *) src="$(_dsnd_volroot)/$src" ;;
    esac
    RUN_BINDS+=("$src" "$dst")
}

_dsnd_add_volume() { # <-v 語法> [name|path:]dst[:ro]
    local src dst
    case "$1" in
        *:*) src="${1%%:*}"; dst="${1#*:}"; dst="${dst%%:*}" ;;
        *) src=''; dst="$1" ;;
    esac
    [[ "$dst" == /* ]] || die "invalid volume specification: '$1'"
    if [[ -z "$src" ]]; then
        src="$(_dsnd_volroot)/anon-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    fi
    _dsnd_add_bind "$src" "$dst"
}

_dsnd_add_mount() { # <--mount 語法> type=bind|volume,src=,dst=|target=
    local kv src='' dst='' type='volume'
    local IFS=','
    for kv in $1; do
        case "$kv" in
            type=*) type="${kv#type=}" ;;
            src=* | source=*) src="${kv#*=}" ;;
            dst=* | destination=* | target=*) dst="${kv#*=}" ;;
        esac
    done
    [[ "$type" == tmpfs ]] && return 0
    _dsnd_add_bind "${src:-}" "${dst:?"invalid mount config: $1"}"
}

_dsnd_run_set() { # <長選項> <值> — 套用一個 docker run 選項
    case "$1" in
        --detach) RUN_DETACH=1 ;;
        --rm) RUN_RM=1 ;;
        --interactive) RUN_INTERACTIVE=1 ;;
        --tty) RUN_TTY=1 ;;
        --name) RUN_NAME="$2" ;;
        --workdir) RUN_WD="$2" ;;
        --user) RUN_USER="$2" ;;
        --entrypoint) RUN_ENTRYPOINT="$2"; RUN_EP_SET=1 ;;
        --restart) RUN_RESTART="$2" ;;
        --pull) RUN_PULL="$2" ;;
        --hostname) RUN_HOSTNAME="$2" ;;
        --network) RUN_NETWORK="$2" ;;
        --cidfile) RUN_CIDFILE="$2" ;;
        --env) RUN_ENV+=("$2") ;;
        --env-file) _dsnd_env_file "$2" ;;
        --label) RUN_LABELS+=("$2") ;;
        --label-file) _dsnd_label_file "$2" ;;
        --volume) _dsnd_add_volume "$2" ;;
        --mount) _dsnd_add_mount "$2" ;;
        --add-host) RUN_ADDHOST+=("$2") ;;
        --dns) RUN_DNS+=("$2") ;;
        --publish | --publish-all) RUN_PUBLISH=1 ;;
        --privileged | --cap-add | --cap-drop | --device | --gpus | --device-cgroup-rule) RUN_PRIV=1 ;;
    esac
}

_dsnd_run_parse() { # <docker run 參數…> — 填 RUN_*;回傳 2 = 應交真實 CLI(--help)
    RUN_DETACH=0 RUN_RM=0 RUN_INTERACTIVE=0 RUN_TTY=0 RUN_PUBLISH=0 RUN_PRIV=0 RUN_EP_SET=0
    RUN_NAME='' RUN_WD='' RUN_USER='' RUN_ENTRYPOINT='' RUN_RESTART='' RUN_PULL=missing
    RUN_HOSTNAME='' RUN_NETWORK='' RUN_CIDFILE='' RUN_IMAGE=''
    RUN_ENV=() RUN_LABELS=() RUN_BINDS=() RUN_ADDHOST=() RUN_DNS=() RUN_CMD=()
    local arg opt val rest short kind
    while [[ $# -gt 0 ]]; do
        arg="$1"
        case "$arg" in
            --) shift; break ;;
            --help) return 2 ;;
            --*=*) opt="${arg%%=*}"; val="${arg#*=}"; kind="$(_dsnd_opt_kind "$opt")"; shift ;;
            --*)
                opt="$arg"; val=''; shift
                kind="$(_dsnd_opt_kind "$opt")"
                if [[ "$kind" == value ]]; then
                    [[ $# -gt 0 ]] || die "unknown flag: $opt"
                    val="$1"; shift
                fi ;;
            -*)
                rest="${arg#-}"; shift
                while [[ -n "$rest" ]]; do
                    short="${rest:0:1}"; rest="${rest:1}"
                    case "$short" in
                        d) _dsnd_run_set --detach '' ;;
                        i) _dsnd_run_set --interactive '' ;;
                        t) _dsnd_run_set --tty '' ;;
                        P) _dsnd_run_set --publish-all '' ;;
                        a | c | e | h | m | p | u | v | w)
                            if [[ -n "$rest" ]]; then val="${rest#=}"; rest=''; else [[ $# -gt 0 ]] || die "unknown flag: -$short"; val="$1"; shift; fi
                            case "$short" in
                                a) opt=--attach ;;
                                c) opt=--cpu-shares ;;
                                e) opt=--env ;;
                                h) opt=--hostname ;;
                                m) opt=--memory ;;
                                p) opt=--publish ;;
                                u) opt=--user ;;
                                v) opt=--volume ;;
                                w) opt=--workdir ;;
                            esac
                            _dsnd_run_set "$opt" "$val" ;;
                        *) die "unknown flag: -$short" ;;
                    esac
                done
                continue ;;
            *) break ;;
        esac
        [[ "$kind" == unknown ]] && die "unknown flag: $opt"
        [[ "$kind" == bool ]] && { [[ "$arg" == --*=* ]] && die "unknown flag: $opt"; val=''; }
        _dsnd_run_set "$opt" "$val"
    done
    RUN_IMAGE="${1:-}"
    [[ $# -gt 0 ]] && shift
    RUN_CMD=("$@")
    return 0
}

_dsnd_gen_name() { # docker 風格隨機容器名
    local -a adj=(happy sleepy brave quick quiet bright calm eager fuzzy gentle jolly lucky mighty proud swift)
    local -a nau=(einstein tesla newton darwin curie galileo bohr euler fermi turing hopper hertz kepler)
    echo "${adj[RANDOM % ${#adj[@]}]}_${nau[RANDOM % ${#nau[@]}]}"
}

_dsnd_cr_valid_name() { [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; }

_dsnd_cr_names() { # 列出全部容器名
    local d
    [[ -d "$(_dsnd_cbase)/containers" ]] || return 0
    for d in "$(_dsnd_cbase)"/containers/*/; do
        [[ -d "$d" ]] || continue
        d="${d%/}"
        echo "${d##*/}"
    done
    return 0
}

_dsnd_cr_resolve() { # <名稱或 ID 前綴> — 輸出容器名
    local q="$1" n found='' hits=0 f
    if [[ -d "$(_dsnd_cbase)/containers/$q" ]]; then echo "$q"; return 0; fi
    for n in $(_dsnd_cr_names); do
        f="$(_dsnd_cbase)/containers/$n/meta.env"
        if [[ -f "$f" ]] && grep -qs "^M_ID=$q" "$f"; then found="$n"; hits=$((hits + 1)); fi
    done
    case "$hits" in
        0) echo "Error: No such container: $q" >&2; return 1 ;;
        1) echo "$found" ;;
        *) echo "Error: Multiple IDs found with provided prefix: $q" >&2; return 1 ;;
    esac
}

_dsnd_cr_load() { # <name> — 把 meta.env 載入 M_*;未登記回傳 1
    local f
    f="$(_dsnd_cbase)/containers/$1/meta.env"
    M_ID='' M_NAME='' M_IMAGE='' M_PID='' M_CREATED_EPOCH=0 M_CREATED='' M_LOG='' M_EXECUTOR=chroot
    M_COMMAND=() M_ENV=() M_ARGV=() M_RESTART='' M_LABELS=() M_BINDS=() M_WD='' M_USER='' M_HOSTNAME=''
    M_ADDHOST=() M_DNS=() M_AUTOREMOVE=0 M_MANUALLY_STOPPED=0 M_COMPOSE_PROJECT='' M_COMPOSE_SERVICE=''
    [[ -f "$f" ]] || return 1
    # shellcheck disable=SC1090
    . "$f"
    return 0
}

_dsnd_cr_save() { # <name> — 由 M_* 寫回 meta.env(陣列以 %q 序列化,可直接 source)
    local d
    d="$(_dsnd_cbase)/containers/$1"
    mkdir -p "$d"
    {
        printf 'M_ID=%q\nM_NAME=%q\nM_IMAGE=%q\nM_PID=%q\nM_CREATED_EPOCH=%q\nM_CREATED=%q\nM_LOG=%q\n' \
        "$M_ID" "$M_NAME" "$M_IMAGE" "$M_PID" "$M_CREATED_EPOCH" "$M_CREATED" "$M_LOG"
        printf 'M_EXECUTOR=%q\nM_RESTART=%q\nM_WD=%q\nM_USER=%q\nM_HOSTNAME=%q\n' "$M_EXECUTOR" "$M_RESTART" "$M_WD" "$M_USER" "$M_HOSTNAME"
        printf 'M_AUTOREMOVE=%q\nM_MANUALLY_STOPPED=%q\nM_COMPOSE_PROJECT=%q\nM_COMPOSE_SERVICE=%q\n' \
            "$M_AUTOREMOVE" "$M_MANUALLY_STOPPED" "$M_COMPOSE_PROJECT" "$M_COMPOSE_SERVICE"
        printf 'M_COMMAND=('; printf '%q ' "${M_COMMAND[@]}"; printf ')\n'
        printf 'M_ENV=('; printf '%q ' "${M_ENV[@]}"; printf ')\n'
        printf 'M_ARGV=('; printf '%q ' "${M_ARGV[@]}"; printf ')\n'
        printf 'M_LABELS=('; printf '%q ' "${M_LABELS[@]}"; printf ')\n'
        printf 'M_BINDS=('; printf '%q ' "${M_BINDS[@]}"; printf ')\n'
        printf 'M_ADDHOST=('; printf '%q ' "${M_ADDHOST[@]}"; printf ')\n'
        printf 'M_DNS=('; printf '%q ' "${M_DNS[@]}"; printf ')\n'
    } >"$d/meta.env.tmp"
    mv -f "$d/meta.env.tmp" "$d/meta.env"
}

_dsnd_cr_exit_code() { # <name> — 退出碼(退出記錄檔)
    local code=''
    [[ -r "$(_dsnd_cbase)/containers/$1/exit" ]] && read -r code _ <"$(_dsnd_cbase)/containers/$1/exit"
    echo "${code:-0}"
}

_dsnd_cr_status() { # <name> — 輸出 created|running|paused|exited(須先 _dsnd_cr_load)
    [[ -n "$M_PID" ]] || { echo created; return 0; }
    [[ ! -e "$(_dsnd_cbase)/containers/$1/exit" ]] || { echo exited; return 0; }
    local st=''
    if [[ -r "/proc/$M_PID/stat" ]]; then
        st="$(</proc/"$M_PID"/stat)"
        st="${st##*\) }"
        st="${st%% *}"
    fi
    case "$st" in
        '' | Z | X | x) echo exited ;; # 父進程未收屍的 zombie 等同已退出
        T | t) echo paused ;;
        *) echo running ;;
    esac
}

_dsnd_cr_write_exit() { # <name> <code> — waiter 來不及記錄時(被 KILL/TERM 波及)補寫退出記錄
    local f
    f="$(_dsnd_cbase)/containers/$1/exit"
    [[ -e "$f" ]] || printf '%s %s\n' "$2" "$(_dsnd_now)" >"$f"
}

_dsnd_cr_rootfs() { # <name> — 容器 rootfs 路徑
    local dir
    dir="$(_dsnd_cbase)/runs/$1"
    echo "$dir/rootfs"
}

_dsnd_cr_remove() { # <name> — 刪除容器記錄、rootfs 與日誌
    local base
    base="$(_dsnd_cbase)"
    _dsnd_direct_unlink "$base/containers/$1"
    rm -rf "$base/containers/$1" "$base/runs/$1" "$base/logs/$1.log"
}

_dsnd_vol_prepare() { # <name> <rootfs> — 建立卷來源目錄;chroot 模式 copy-in(空卷以映像內容初始化)
    local i=0 src dst
    while ((i + 1 < ${#M_BINDS[@]})); do
        src="${M_BINDS[i]}" dst="${M_BINDS[i + 1]}"
        mkdir -p "$src" "$rootfs$dst"
        if [[ "$M_EXECUTOR" != proot ]]; then
            if [[ -z "$(ls -A "$src" 2>/dev/null)" ]]; then
                cp -a "$rootfs$dst/." "$src/" 2>/dev/null || true
            else
                cp -a "$src/." "$rootfs$dst/" 2>/dev/null || true
            fi
        fi
        i=$((i + 2))
    done
    return 0
}

_dsnd_vol_sync_out() { # <name> <rootfs> — chroot 模式:容器停止後把掛載點內容回寫卷
    local i=0 src dst
    local rootfs="$2"
    [[ "$M_EXECUTOR" == proot ]] && return 0
    while ((i + 1 < ${#M_BINDS[@]})); do
        src="${M_BINDS[i]}" dst="${M_BINDS[i + 1]}"
        if [[ -d "$rootfs$dst" ]]; then
            mkdir -p "$src"
            if command -v rsync >/dev/null 2>&1; then rsync -a --delete "$rootfs$dst/" "$src/"; else cp -a "$rootfs$dst/." "$src/" 2>/dev/null || true; fi
        fi
        i=$((i + 2))
    done
    return 0
}

_dsnd_runtime_etc() { # <name> — proot 模式:每容器私有的 hosts/resolv.conf/hostname(綁入 /etc)
    local d n h
    d="$(_dsnd_cbase)/containers/$1"
    mkdir -p "$d"
    if [[ -f "${DSND_RESOLV_CONF:-/etc/resolv.conf}" ]]; then cp "${DSND_RESOLV_CONF:-/etc/resolv.conf}" "$d/resolv.conf"; else : >"$d/resolv.conf"; fi
    for n in "${RUN_DNS[@]}"; do echo "nameserver $n" >>"$d/resolv.conf"; done
    if [[ -f /etc/hosts ]]; then cp /etc/hosts "$d/hosts"; else printf '127.0.0.1\tlocalhost\n::1\tlocalhost\n' >"$d/hosts"; fi
    for h in "${RUN_ADDHOST[@]}"; do printf '%s\t%s\n' "${h%%:*}" "${h#*:}" >>"$d/hosts"; done
    if [[ -n "${RUN_HOSTNAME:-}" ]]; then printf '%s\n' "$RUN_HOSTNAME" >"$d/hostname"
    elif [[ -f /etc/hostname ]]; then cp /etc/hostname "$d/hostname"
    else hostname >"$d/hostname" 2>/dev/null || echo localhost >"$d/hostname"; fi
}

# 準備容器的執行環境檔(依 M_* 重放 --hostname/--dns/--add-host)
_dsnd_runtime_prepare() { # <name> <rootfs>
    RUN_HOSTNAME="$M_HOSTNAME"; RUN_ADDHOST=("${M_ADDHOST[@]}"); RUN_DNS=("${M_DNS[@]}"); RUN_WD="$M_WD"
    if [[ "$M_EXECUTOR" == proot ]]; then _dsnd_runtime_etc "$1"; else _dsnd_inject_runtime_files "$2"; fi
    _dsnd_vol_prepare "$1" "$2"
}

_dsnd_materialize_one() { # <name> — 依 M_IMAGE 重新解包 rootfs 並準備執行環境檔
    local dir rootfs
    dir="$(_dsnd_cbase)/runs/$1"
    rootfs="$(_dsnd_materialize "$M_IMAGE" "$dir")" || { echo "Error: 無法取得映像 rootfs:$M_IMAGE(請先 docker pull)" >&2; return 1; }
    _dsnd_runtime_prepare "$1" "$rootfs"
}

_dsnd_cr_exec_args() { # <name> — 依 M_* 組 EXEC_CMD(執行器 + 掛載)與 EXEC_ENV
    local name="$1" dir rootfs crdir ids hm
    dir="$(_dsnd_cbase)/runs/$name"; crdir="$(_dsnd_cbase)/containers/$name"
    rootfs="$dir/rootfs"
    ids="$(_dsnd_user_ids "${M_USER:-0}" "$rootfs")"
    RUN_WD="$M_WD"
    EXEC_ENV=("${M_ENV[@]}")
    if [[ "$ids" != 0:* && "${M_ENV[*]}" != *HOME=* ]]; then hm="$(_dsnd_user_home "${ids%%:*}" "$rootfs")"; EXEC_ENV+=("HOME=${hm:-/}"); fi
    if [[ "$M_EXECUTOR" == proot ]]; then
        _dsnd_exec_prefix "$rootfs" proot "$ids" "$crdir/hosts" /etc/hosts "$crdir/resolv.conf" /etc/resolv.conf "$crdir/hostname" /etc/hostname ${M_BINDS[@]+"${M_BINDS[@]}"}
    elif [[ "$M_EXECUTOR" == direct ]]; then
        RUN_CRDIR="$crdir"
        if [[ -n "${M_WD:-}" && "$M_WD" != / ]]; then _dsnd_direct_link "$M_WD" "$rootfs$M_WD" "$crdir"; fi
        _dsnd_exec_prefix "$rootfs" direct "$ids" ${M_BINDS[@]+"${M_BINDS[@]}"}
        EXEC_ENV+=("LD_LIBRARY_PATH=$(_dsnd_direct_libpath "$rootfs")")
    else
        _dsnd_exec_prefix "$rootfs" chroot "$ids" ${M_BINDS[@]+"${M_BINDS[@]}"}
    fi
}

_dsnd_cr_spawn_bg() { # <name> — 以獨立進程組啟動容器並登記 PID
    local base
    base="$(_dsnd_cbase)"
    mkdir -p "$base/logs"
    rm -f "$base/containers/$1/exit"
    printf '%s\n' "$(_dsnd_now)" >"$base/containers/$1/started"
    _dsnd_cr_exec_args "$1"
    _dsnd_bg_spawn "$M_LOG" "$base/containers/$1/exit" env -i "${EXEC_ENV[@]}" "${EXEC_CMD[@]}" ${M_COMMAND[@]+"${M_COMMAND[@]}"}
    M_PID="$DSND_BG_PID"
    M_MANUALLY_STOPPED=0
    _dsnd_cr_save "$1"
}

# 映像來源:無掛載映像庫 / dockerd(scrub 模式)/ 皆無
_dsnd_image_source() { # <ref> — 輸出 store|docker|none
    if _dsnd_ml_has "$1"; then echo store; return 0; fi
    if [[ "${DSND_MOUNTLESS_ACTIVE:-0}" != "1" ]] && docker image inspect "$1" >/dev/null 2>&1; then echo docker; return 0; fi
    echo none
    return 0
}

_dsnd_run_prepare() { # <docker run 原始參數…> — 拉 → 解包 → 組態 → 寫 meta;stdout 輸出容器名
    local ref="$RUN_IMAGE" base name dir rootfs src
    local -a img_ep=() img_cmd=() img_env=()
    local img_wd='' img_user=''
    base="$(_dsnd_cbase)"
    src="$(_dsnd_image_source "$ref")"
    if [[ "$RUN_PULL" == always || "$src" == none ]]; then
        [[ "$RUN_PULL" != never ]] || die "Unable to find image '$ref' locally"
        if [[ "$src" == none ]]; then echo "Unable to find image '$ref' locally" >&2; fi
        dsnd_ml_pull "$ref" >&2 || return 1
    fi
    if [[ -n "$RUN_NAME" ]]; then
        name="$RUN_NAME"
        _dsnd_cr_valid_name "$name" || die "Invalid container name ($name): only [a-zA-Z0-9][a-zA-Z0-9_.-] are allowed"
        [[ ! -e "$base/containers/$name" ]] || die "Error: 容器名已存在:/$name(以 docker rm $name 刪除後重試)"
    else
        name="$(_dsnd_gen_name)"
        while [[ -e "$base/containers/$name" ]]; do name="$(_dsnd_gen_name)"; done
    fi
    M_NAME="$name"
    M_CREATED_EPOCH="$(_dsnd_now)"
    M_CREATED="$(date -u -d "@$M_CREATED_EPOCH" '+%Y-%m-%d %H:%M:%S +0000 UTC' 2>/dev/null || date -u '+%Y-%m-%d %H:%M:%S +0000 UTC')"
    M_ID="$(printf '%s' "$name $M_CREATED_EPOCH" | sha256sum | cut -c1-64)"
    M_IMAGE="$ref"
    M_LOG="$base/logs/$name.log"
    M_EXECUTOR="$(_dsnd_executor_pick)"
    if [[ "$M_EXECUTOR" == direct ]]; then warn "此環境不允許 chroot/proot:改用 direct 執行器(無隔離,與宿主共用檔案系統與網路)"; fi
    if [[ "$M_EXECUTOR" == none ]]; then
        die "$(_dsnd_no_executor_msg)"
    fi
    M_PID=''
    M_AUTOREMOVE=0 M_MANUALLY_STOPPED=0
    M_RESTART="$RUN_RESTART" M_LABELS=("${RUN_LABELS[@]}") M_BINDS=("${RUN_BINDS[@]}")
    M_WD="$RUN_WD" M_USER="$RUN_USER" M_HOSTNAME="$RUN_HOSTNAME" M_ADDHOST=("${RUN_ADDHOST[@]}") M_DNS=("${RUN_DNS[@]}")
    M_COMPOSE_PROJECT='' M_COMPOSE_SERVICE=''
    M_ARGV=("$@")
    _dsnd_load_image_config "$ref" img_ep img_cmd img_env img_wd img_user
    [[ -n "$M_WD" ]] || M_WD="$img_wd"
    [[ -n "$M_USER" ]] || M_USER="$img_user"
    M_ENV=("PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" "HOME=/")
    M_ENV+=("${img_env[@]}")
    M_ENV+=("${RUN_ENV[@]}")
    M_COMMAND=()
    if [[ "$RUN_EP_SET" == 1 ]]; then
        [[ -n "$RUN_ENTRYPOINT" ]] && M_COMMAND=("$RUN_ENTRYPOINT")
    else
        M_COMMAND=("${img_ep[@]}")
    fi
    if [[ ${#RUN_CMD[@]} -gt 0 ]]; then
        M_COMMAND+=("${RUN_CMD[@]}")
    elif [[ "$RUN_EP_SET" != 1 ]]; then
        M_COMMAND+=("${img_cmd[@]}")
    fi
    [[ ${#M_COMMAND[@]} -gt 0 ]] || die "No command specified"
    dir="$base/runs/$name"
    rootfs="$(_dsnd_materialize "$ref" "$dir")" || die "無法取得映像 rootfs:$ref(請先 docker pull;若 pull 亦失敗,此環境需宿主以特權模式運行容器)"
    _dsnd_runtime_prepare "$name" "$rootfs"
    _dsnd_cr_save "$name"
    [[ -n "$RUN_CIDFILE" ]] && printf '%s\n' "$M_ID" >"$RUN_CIDFILE"
    echo "$name"
}

dsnd_cmd_run() { # <docker run 參數…>
    local prc=0 rc=0 name rootfs
    _dsnd_run_parse "$@" || prc=$?
    if [[ "$prc" == 2 ]]; then _dsnd_exec_real run "$@"; return $?; fi
    [[ -n "$RUN_IMAGE" ]] || die '"docker run" requires at least 1 argument'
    name="$(_dsnd_run_prepare "$@")" || return 1
    _dsnd_cr_load "$name"
    if [[ "$RUN_DETACH" == 1 ]]; then
        _dsnd_cr_spawn_bg "$name" || return 1
        if [[ "$RUN_RM" == 1 ]]; then M_AUTOREMOVE=1; _dsnd_cr_save "$name"; fi
        [[ "$RUN_PRIV" == 1 ]] && warn "--privileged/--cap-add/--device 不生效(無掛載模式共用宿主權限)"
        [[ -n "$RUN_NETWORK" && "$RUN_NETWORK" != host && "$RUN_NETWORK" != none ]] && warn "--network 不生效(無掛載模式共用宿主網路)"
        (( RUN_INTERACTIVE || RUN_TTY )) && warn "-i/-t 僅前台可用;本次已忽略"
        [[ "$RUN_PUBLISH" == 1 ]] && warn "端口映射不生效(無掛載模式共用宿主網路;容器埠即宿主埠),-p 已忽略"
        echo "$M_ID"
        return 0
    fi
    _dsnd_cr_exec_args "$name"
    env -i "${EXEC_ENV[@]}" "${EXEC_CMD[@]}" "${M_COMMAND[@]}"
    rc=$?
    rootfs="$(_dsnd_cr_rootfs "$name")"
    _dsnd_vol_sync_out "$name" "$rootfs"
    rm -rf "$(_dsnd_cbase)/runs/$name"
    if [[ "$RUN_RM" == 1 ]]; then _dsnd_cr_remove "$name"; else M_PID=""; _dsnd_cr_save "$name"; fi
    return $rc
}

dsnd_cmd_create() { # <docker create 參數…>
    local prc=0 name
    _dsnd_run_parse "$@" || prc=$?
    if [[ "$prc" == 2 ]]; then _dsnd_exec_real create "$@"; return $?; fi
    [[ -n "$RUN_IMAGE" ]] || die '"docker create" requires at least 1 argument'
    name="$(_dsnd_run_prepare "$@")" || return 1
    _dsnd_cr_load "$name"
    echo "$M_ID"
}

dsnd_cmd_start() { # <name…>
    local name st rc=0
    [[ $# -gt 0 ]] || die '"docker start" requires at least 1 argument'
    for name in "$@"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        st="$(_dsnd_cr_status "$name")"
        if [[ "$st" == running ]]; then echo "Error: container $name is already running" >&2; rc=1; continue; fi
        if [[ "$st" == created || ! -d "$(_dsnd_cr_rootfs "$name")" ]]; then _dsnd_materialize_one "$name" || { rc=1; continue; }; fi
        _dsnd_cr_spawn_bg "$name" || { rc=1; continue; }
        echo "$name"
    done
    return $rc
}

_dsnd_cr_stop_one() { # <name> <等待秒數> <手動停止 0|1> — 對整組 TERM → 等待 → KILL;chroot 模式回寫卷
    local name="$1" t="$2" i=0
    kill -CONT -- "-$M_PID" 2>/dev/null || true
    if ((t > 0)); then
        kill -TERM -- "-$M_PID" 2>/dev/null || true
        while ((i < t * 10)) && kill -0 "$M_PID" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
    fi
    if kill -0 "$M_PID" 2>/dev/null; then
        kill -KILL -- "-$M_PID" 2>/dev/null
        _dsnd_cr_write_exit "$name" 137
    else
        _dsnd_cr_write_exit "$name" 143
    fi
    M_MANUALLY_STOPPED="${3:-1}"
    _dsnd_vol_sync_out "$name" "$(_dsnd_cr_rootfs "$name")"
    if [[ "$M_AUTOREMOVE" == 1 ]]; then _dsnd_cr_remove "$name"; else _dsnd_cr_save "$name"; fi
}

dsnd_cmd_stop() { # docker stop [-t SECONDS] <name…>
    local t=10 name st rc=0
    local -a items=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t | --time) t="$2"; shift ;;
            -t?*) t="${1#-t}" ;;
            --time=*) t="${1#*=}" ;;
            -*) ;;
            *) items+=("$1") ;;
        esac
        shift
    done
    [[ ${#items[@]} -gt 0 ]] || die '"docker stop" requires at least 1 argument'
    for name in "${items[@]}"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        st="$(_dsnd_cr_status "$name")"
        [[ "$st" == running || "$st" == paused ]] && _dsnd_cr_stop_one "$name" "$t" 1
        echo "$name"
    done
    return $rc
}

dsnd_cmd_kill() { # docker kill [-s SIGNAL] <name…>
    local sig=KILL name rc=0 num
    local -a items=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -s | --signal) sig="$2"; shift ;;
            --signal=*) sig="${1#*=}" ;;
            -*) ;;
            *) items+=("$1") ;;
        esac
        shift
    done
    [[ ${#items[@]} -gt 0 ]] || die '"docker kill" requires at least 1 argument'
    for name in "${items[@]}"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        if [[ "$(_dsnd_cr_status "$name")" != running && "$(_dsnd_cr_status "$name")" != paused ]]; then
            echo "Error: cannot kill container: $name: Container $name is not running" >&2
            rc=1
            continue
        fi
        kill -"$sig" -- "-$M_PID" 2>/dev/null || true
        if [[ "$sig" =~ ^[0-9]+$ ]]; then num="$sig"; else num="$(kill -l "$sig" 2>/dev/null || echo 9)"; fi
        _dsnd_cr_write_exit "$name" "$((128 + num))"
    done
    return $rc
}

dsnd_cmd_restart() { # docker restart [-t SECONDS] <name…>
    local name rc=0
    local -a names=()
    dsnd_cmd_stop "$@" || rc=$?
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t | --time) shift 2; continue ;;
            -*) ;;
            *) names+=("$1") ;;
        esac
        shift
    done
    for name in "${names[@]}"; do dsnd_cmd_start "$name" >/dev/null || rc=1; done
    return $rc
}

dsnd_cmd_rm() { # docker rm [-f] [-v] <name…>
    local force=0 name st rc=0 q
    local -a items=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --force) force=1 ;;
            -*) ;;
            *) items+=("$1") ;;
        esac
        shift
    done
    [[ ${#items[@]} -gt 0 ]] || die '"docker rm" requires at least 1 argument'
    for q in "${items[@]}"; do
        name="$(_dsnd_cr_resolve "$q")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        st="$(_dsnd_cr_status "$name")"
        if [[ "$st" == running || "$st" == paused ]]; then
            if [[ "$force" == 1 ]]; then
                _dsnd_cr_stop_one "$name" 0 1
            else
                echo "Error: cannot remove container \"/$name\": container is running: stop the container before removing or force remove" >&2
                rc=1
                continue
            fi
        fi
        if [[ -d "$(_dsnd_cr_rootfs "$name")" ]]; then _dsnd_vol_sync_out "$name" "$(_dsnd_cr_rootfs "$name")"; fi
        _dsnd_cr_remove "$name"
        echo "$name"
    done
    return $rc
}

_dsnd_ps_match() { # <name> <status> <filter k=v…>
    local name="$1" status="$2" f k v l hit
    shift 2
    for f in "$@"; do
        k="${f%%=*}" v="${f#*=}"
        case "$k" in
            name) [[ "$name" == *"$v"* ]] || return 1 ;;
            status) [[ "$status" == "$v" ]] || return 1 ;;
            id) [[ "$M_ID" == "$v"* ]] || return 1 ;;
            label)
                hit=0
                for l in ${M_LABELS[@]+"${M_LABELS[@]}"}; do [[ "$l" == "$v" || "$l" == "$v="* ]] && { hit=1; break; }; done
                [[ "$hit" == 1 ]] || return 1
                ;;
            *) return 1 ;;
        esac
    done
    return 0
}

_dsnd_ps_cmd() { # <no-trunc 0|1> <argv…> — docker ps 的 COMMAND 欄
    local trunc="$1" s
    shift
    s="$*"
    if [[ "$trunc" == 0 && ${#s} -gt 19 ]]; then printf '"%s…' "$s"; else printf '"%s"' "$s"; fi
}

_dsnd_ps_names() { # <all 0|1> <filter…> — 符合條件的容器名(依建立時間降冪)
    local all="$1" name status line
    local -a rows=()
    shift
    for name in $(_dsnd_cr_names); do
        _dsnd_cr_load "$name" || continue
        status="$(_dsnd_cr_status "$name")"
        [[ "$all" == 1 || "$status" == running ]] || continue
        _dsnd_ps_match "$name" "$status" "$@" || continue
        rows+=("$M_CREATED_EPOCH $name")
    done
    (( ${#rows[@]} )) || return 0
    while IFS= read -r line; do echo "${line#* }"; done < <(printf '%s\n' "${rows[@]}" | sort -rn)
    return 0
}

_dsnd_ps_json() { # <name…> — docker ps --format 用的 JSON 陣列
    local name status o l first
    printf '['
    first=1
    for name in "$@"; do
        _dsnd_cr_load "$name"
        status="$(_dsnd_cr_status "$name")"
        ((first)) || printf ','
        first=0
        o="{\"ID\":\"${M_ID:0:12}\",\"Names\":$(_dsnd_json_str "$name"),\"Image\":$(_dsnd_json_str "$M_IMAGE"),\"Command\":$(_dsnd_json_str "$(_dsnd_ps_cmd 0 "${M_COMMAND[@]}")"),\"CreatedAt\":$(_dsnd_json_str "$M_CREATED"),\"Status\":$(_dsnd_json_str "$(_dsnd_status_text "$name" "$status")"),\"State\":$(_dsnd_json_str "$status"),\"Ports\":\"\",\"Mounts\":\"\",\"Networks\":\"host\",\"Size\":\"0B\""
        if [[ ${#M_LABELS[@]} -gt 0 ]]; then
            o+=",\"Labels\":$(_dsnd_json_str "${M_LABELS[*]%,}")"
            for l in "${M_LABELS[@]}"; do o+=",\"Label_${l%%=*}\":$(_dsnd_json_str "${l#*=}")"; done
        else
            o+=",\"Labels\":\"\""
        fi
        printf '%s}' "$o"
    done
    printf ']\n'
}

_dsnd_status_text() { # <name> <status> — docker ps 的 STATUS 欄
    local name="$1" status="$2" code
    case "$status" in
        running) echo "Up $(_dsnd_ago "$(_dsnd_start_epoch "$name")")" ;;
        paused) echo "Up $(_dsnd_ago "$(_dsnd_start_epoch "$name")") (Paused)" ;;
        exited)
            code="$(_dsnd_cr_exit_code "$name")"
            echo "Exited ($code) $(_dsnd_ago "$(_dsnd_exit_epoch "$name")") ago"
            ;;
        *) echo "Created" ;;
    esac
}

_dsnd_start_epoch() { # <name> — 容器本次啟動時間(退出記錄的時間或 meta 建立時間)
    local f
    f="$(_dsnd_cbase)/containers/$1/started"
    [[ -r "$f" ]] && cut -d' ' -f1 "$f" || echo "$M_CREATED_EPOCH"
}

_dsnd_exit_epoch() { # <name> — 容器退出時間
    local f e=''
    f="$(_dsnd_cbase)/containers/$1/exit"
    [[ -r "$f" ]] && read -r _ e <"$f"
    echo "${e:-$M_CREATED_EPOCH}"
}

_dsnd_cr_json() { # <name> — docker inspect 形狀的 JSON 物件
    local name="$1" status labels='{' k v
    status="$(_dsnd_cr_status "$name")"
    for k in ${M_LABELS[@]+"${M_LABELS[@]}"}; do
        v="${k#*=}"; k="${k%%=*}"
        labels+="$(_dsnd_json_str "$k"): $(_dsnd_json_str "$v"),"
    done
    [[ "$labels" == '{' ]] || labels="${labels%,}}"
    printf '{"Id":"sha256:%s","Created":"%s","Path":%s,"Args":%s,"State":{"Status":"%s","Running":%s,"ExitCode":%s,"Pid":%s,"StartedAt":"%s","FinishedAt":"%s"},"Image":%s,"Name":%s,"RestartCount":0,"Driver":"dsnd-%s","Platform":"linux","Config":{"Hostname":%s,"Env":%s,"Image":%s,"Cmd":%s,"Entrypoint":[],"WorkingDir":%s,"User":%s,"Labels":%s},"HostConfig":{"NetworkMode":"host","RestartPolicy":{"Name":"%s","MaximumRetryCount":0},"Binds":%s,"Privileged":false},"NetworkSettings":{"Ports":{}},"Mounts":[]}\n' \
        "$M_ID" "$M_CREATED" "$(_dsnd_json_str "${M_COMMAND[0]:-}")" "$(_dsnd_json_arr "${M_COMMAND[@]:1}")" \
        "$status" "$([[ "$status" == running ]] && echo true || echo false)" "$([[ "$status" == exited ]] && _dsnd_cr_exit_code "$name" || echo 0)" \
        "${M_PID:-0}" "$(_dsnd_iso "$(_dsnd_start_epoch "$name")")" "$([[ "$status" == exited ]] && _dsnd_iso "$(_dsnd_exit_epoch "$name")" || echo 0001-01-01T00:00:00Z)" \
        "$(_dsnd_json_str "$M_IMAGE")" "$(_dsnd_json_str "/$name")" "$M_EXECUTOR" "$(_dsnd_json_str "$M_HOSTNAME")" "$(_dsnd_json_arr "${M_ENV[@]}")" \
        "$(_dsnd_json_str "$M_IMAGE")" "$(_dsnd_json_arr "${M_COMMAND[@]}")" "$(_dsnd_json_str "$M_WD")" "$(_dsnd_json_str "$M_USER")" "$labels" \
        "${M_RESTART:-no}" "$(_dsnd_json_binds)"
}

_dsnd_json_binds() { # 由 M_BINDS 組 "src:dst" JSON 陣列
    local -a b=()
    local i=0
    while ((i + 1 < ${#M_BINDS[@]})); do b+=("${M_BINDS[i]}:${M_BINDS[i + 1]}"); i=$((i + 2)); done
    _dsnd_json_arr ${b[@]+"${b[@]}"}
}

# shellcheck disable=SC2190  # 呼叫端(dsnd_compose)的關聯陣列 sel 造成誤判
dsnd_cmd_ps() { # docker ps [-a] [-q] [-n N] [--no-trunc] [--filter k=v] [--format T]
    local all=0 quiet=0 last=-1 trunc=0 fmt='' json
    local -a filters=() sel=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -a | --all) all=1 ;;
            -q | --quiet) quiet=1 ;;
            -n | --last | -l | --latest)
                if [[ "$1" == -l || "$1" == --latest ]]; then last=1; else last="$2"; shift; fi ;;
            --last=*) last="${1#*=}" ;;
            --no-trunc) trunc=1 ;;
            -s | --size) ;;
            --filter | -f) filters+=("$2"); shift ;;
            --filter=*) filters+=("${1#*=}") ;;
            --format) fmt="$2"; shift ;;
            --format=*) fmt="${1#*=}" ;;
            *) die "unknown flag: $1" ;;
        esac
        shift
    done
    mapfile -t sel < <(_dsnd_ps_names "$all" ${filters[@]+"${filters[@]}"})
    if [[ "$last" -ge 0 ]]; then sel=("${sel[@]:0:last}"); fi
    [[ ${#sel[@]} -gt 0 ]] || sel=()
    if [[ "$quiet" == 1 ]]; then
        local name
        for name in "${sel[@]}"; do _dsnd_cr_load "$name"; echo "$M_ID"; done
        return 0
    fi
    if [[ -n "$fmt" ]]; then
        json="$(_dsnd_ps_json ${sel[@]+"${sel[@]}"})"
        _dsnd_fmt_output 'CONTAINER ID' "$json" "$fmt" && return 0
    fi
    {
        local name line id
        for name in "${sel[@]}"; do
            _dsnd_cr_load "$name"
            if [[ "$trunc" == 1 ]]; then id="$M_ID"; else id="${M_ID:0:12}"; fi
            printf '%s\t%s\t%s\t%s\t%s\t\t%s\n' "$id" "$M_IMAGE" "$(_dsnd_ps_cmd "$trunc" "${M_COMMAND[@]}")" "$(_dsnd_ago "$M_CREATED_EPOCH")" "$(_dsnd_status_text "$name" "$(_dsnd_cr_status "$name")")" "$name"
        done
    } | _dsnd_print_table 'CONTAINER ID' IMAGE COMMAND CREATED STATUS PORTS NAMES
    return 0
}

dsnd_cmd_inspect() { # docker inspect [-f T] [--type T] <name|image|volume…>
    local fmt='' type='' o rc=0 real found name
    local -a objs=() out=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --format) fmt="$2"; shift ;;
            --format=*) fmt="${1#*=}" ;;
            --type) type="$2"; shift ;;
            --type=*) type="${1#*=}" ;;
            -s | --size) ;;
            --*) ;;
            *) objs+=("$1") ;;
        esac
        shift
    done
    [[ ${#objs[@]} -gt 0 ]] || die '"docker inspect" requires at least 1 argument'
    real="$(_dsnd_real_cli)" || real=''
    for o in "${objs[@]}"; do
        found=0
        if [[ -z "$type" || "$type" == container ]]; then
            if name="$(_dsnd_cr_resolve "$o" 2>/dev/null)"; then
                _dsnd_cr_load "$name"
                out+=("$(_dsnd_cr_json "$name")")
                found=1
            fi
        fi
        if [[ "$found" == 0 && ( -z "$type" || "$type" == image ) ]]; then
            if [[ -n "$(dsnd_ml_find "$o" 2>/dev/null)" ]]; then
                out+=("$(dsnd_ml_inspect_json "$(dsnd_ml_find "$o")")")
                found=1
            fi
        fi
        if [[ "$found" == 0 && ( -z "$type" || "$type" == volume ) ]]; then
            if [[ -d "$(_dsnd_volroot)/$o" ]]; then
                out+=("$(dsnd_vol_json "$o")")
                found=1
            fi
        fi
        if [[ "$found" == 0 ]]; then
            if [[ -n "$real" ]]; then
                "$real" inspect ${fmt:+--format "$fmt"} -- "$o" || rc=1
            else
                echo "Error: No such object: $o" >&2
                rc=1
            fi
        fi
    done
    [[ ${#out[@]} -gt 0 ]] || return $rc
    if [[ -n "$fmt" ]]; then
        _dsnd_fmt_output 'ID' "[$(IFS=,; echo "${out[*]}")]" "$fmt" || rc=1
    else
        printf '[%s]\n' "$(IFS=,; echo "${out[*]}")" | jq . 2>/dev/null || printf '[%s]\n' "$(IFS=,; echo "${out[*]}")"
    fi
    return $rc
}

dsnd_cmd_logs() { # docker logs [-f] [--tail N] <name>
    local follow=0 n=-1 name='' tp
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --follow) follow=1 ;;
            --tail) n="$2"; shift ;;
            --tail=*) n="${1#*=}" ;;
            -n) n="$2"; shift ;;
            -n?*) n="${1#-n}" ;;
            -t | --timestamps | --details) ;;
            --since | --until) warn "docker logs:--since/--until 不支援,已忽略"; shift ;;
            --since=* | --until=*) warn "docker logs:--since/--until 不支援,已忽略" ;;
            --*) ;;
            *) name="$1" ;;
        esac
        shift
    done
    [[ -n "$name" ]] || die '"docker logs" requires exactly 1 argument'
    name="$(_dsnd_cr_resolve "$name")" || return 1
    _dsnd_cr_load "$name"
    [[ -f "$M_LOG" ]] || { echo "Error: 容器 $name 尚無日誌(尚未啟動)" >&2; return 1; }
    ((n >= 0)) || n=all
    local -a na=()
    [[ "$n" == all ]] || na=(-n "$n")
    if [[ "$follow" == 1 ]] && [[ "$(_dsnd_cr_status "$name")" == running ]]; then
        if tail --help 2>&1 | grep -q -- '--pid'; then
            tail "${na[@]}" --pid="$M_PID" -f "$M_LOG"
        else
            tail "${na[@]}" -f "$M_LOG" &
            tp=$!
            while kill -0 "$M_PID" 2>/dev/null; do sleep 1; done
            kill "$tp" 2>/dev/null || true
        fi
    else
        tail "${na[@]}" "$M_LOG"
    fi
    return 0
}

# shellcheck disable=SC2178,SC2128  # 呼叫端同名區域陣列造成的誤判
dsnd_cmd_exec() { # docker exec [-d] [-e K=V] [-u USER] [-w DIR] <name> <cmd…>
    local detach=0 name='' u='' w=''
    local -a envs=() cmd=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d | --detach) detach=1 ;;
            -e | --env) envs+=("$2"); shift ;;
            --env=*) envs+=("${1#*=}") ;;
            -u | --user) u="$2"; shift ;;
            --user=*) u="${1#*=}" ;;
            -w | --workdir) w="$2"; shift ;;
            --workdir=*) w="${1#*=}" ;;
            -*) ;;
            *) if [[ -z "$name" ]]; then name="$1"; else cmd=("$@"); break; fi ;;
        esac
        shift
    done
    [[ -n "$name" && ${#cmd[@]} -gt 0 ]] || die '"docker exec" requires at least 2 arguments'
    _dsnd_cr_load "$(_dsnd_cr_resolve "$name")" || die "Error: No such container: $name"
    [[ "$(_dsnd_cr_status "$name")" == running ]] || die "Error: container $name is not running"
    [[ -n "$u" ]] && M_USER="$u"
    [[ -n "$w" ]] && M_WD="$w"
    M_ENV+=("${envs[@]}")
    _dsnd_cr_exec_args "$name"
    if [[ "$detach" == 1 ]]; then
        _dsnd_bg_spawn "$M_LOG" /dev/null env -i "${EXEC_ENV[@]}" "${EXEC_CMD[@]}" "${cmd[@]}"
    else
        env -i "${EXEC_ENV[@]}" "${EXEC_CMD[@]}" "${cmd[@]}"
    fi
}

dsnd_cmd_top() { # docker top <name>
    local name p f pgrp
    local -a pids=()
    name="$(_dsnd_cr_resolve "${1:?}")" || return 1
    _dsnd_cr_load "$name"
    [[ "$(_dsnd_cr_status "$name")" == running ]] || die "Error: container $name is not running"
    for p in /proc/[0-9]*; do
        f="$(cat "$p/stat" 2>/dev/null)" || continue
        f="${f##*) }"
        read -r _ _ pgrp _ <<<"$f"
        [[ "$pgrp" == "$M_PID" ]] && pids+=("${p#/proc/}")
    done
    printf '%-8s %-6s %-6s %-2s %-6s %-8s %-8s %s\n' UID PID PPID C STIME TTY TIME CMD
    [[ ${#pids[@]} -gt 0 ]] && ps -o user,pid,ppid,c,stime,tty,time,args --no-headers -p "$(IFS=,; echo "${pids[*]}")"
    return 0
}

# shellcheck disable=SC2178,SC2128  # 呼叫端同名區域陣列造成的誤判
dsnd_cmd_cp() { # docker cp <src> <dst> — name:/path ↔ 宿主路徑;'-' = stdin/stdout
    local a="${1:?}" b="${2:?}" name cpath hpath toc=0 real hdir
    if [[ "$a" == *:* ]]; then name="${a%%:*}"; cpath="/${a#*:}"; hpath="$b"; else toc=1; name="${b%%:*}"; cpath="/${b#*:}"; hpath="$a"; fi
    name="$(_dsnd_cr_resolve "$name")" || return 1
    _dsnd_cr_load "$name"
    real="$(_dsnd_cp_resolve "$(_dsnd_cr_rootfs "$name")" "$cpath")"
    [[ -e "$real" ]] || die "Error: could not find $a in container $name"
    if [[ "$toc" == 0 ]]; then
        hdir="$(dirname "$hpath")"
        if [[ "$hpath" == - ]]; then tar -C "$(dirname "$real")" -cf - "$(basename "$real")"
        else mkdir -p "$hdir"; cp -a "$real" "$hpath"; fi
    else
        if [[ "$a" == - ]]; then tar -C "$(dirname "$real")" -xf -
        else mkdir -p "$real"; cp -a "$hpath/." "$real/"; fi
    fi
    return 0
}

_dsnd_cp_resolve() { # <rootfs> <容器內路徑> — proot 模式依掛載轉址,否則 rootfs + 路徑
    local r="$1" c="$2" i=0 src dst best='' bsrc=''
    while ((i + 1 < ${#M_BINDS[@]})); do
        src="${M_BINDS[i]}" dst="${M_BINDS[i + 1]}"
        if [[ "$c" == "$dst" || "$c" == "$dst"/* ]]; then
            if [[ ${#dst} -gt ${#best} ]]; then best="$dst"; bsrc="$src"; fi
        fi
        i=$((i + 2))
    done
    if [[ -n "$best" ]]; then echo "$bsrc${c#"$best"}"; else echo "$r$c"; fi
}

_dsnd_cp_resolve_chroot() { _dsnd_cp_resolve "$@"; }

dsnd_cmd_wait() { # docker wait <name…>
    local name rc=0
    for name in "$@"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        while [[ "$(_dsnd_cr_status "$name")" == running || "$(_dsnd_cr_status "$name")" == paused ]]; do sleep 1; done
        _dsnd_cr_exit_code "$name"
    done
    return $rc
}

dsnd_cmd_pause() { # docker pause <name…>
    local name rc=0
    for name in "$@"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        kill -STOP -- "-$M_PID" 2>/dev/null || { echo "Error: container $name is not running" >&2; rc=1; continue; }
        echo "$name"
    done
    return $rc
}

dsnd_cmd_unpause() { # docker unpause <name…>
    local name rc=0
    for name in "$@"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        kill -CONT -- "-$M_PID" 2>/dev/null || { echo "Error: container $name is not running" >&2; rc=1; continue; }
        echo "$name"
    done
    return $rc
}

dsnd_cmd_update() { # docker update [--restart 策略] <name…>
    local name rc=0 policy=''
    local -a names=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --restart) policy="$2"; shift ;;
            --restart=*) policy="${1#*=}" ;;
            -*) ;;
            *) names+=("$1") ;;
        esac
        shift
    done
    for name in "${names[@]}"; do
        name="$(_dsnd_cr_resolve "$name")" || { rc=1; continue; }
        _dsnd_cr_load "$name"
        [[ -n "$policy" ]] && M_RESTART="$policy"
        _dsnd_cr_save "$name"
        echo "$name"
    done
    return $rc
}

# shellcheck disable=SC2178,SC2128  # 呼叫端同名區域陣列造成的誤判
dsnd_cmd_export() { # docker export [-o FILE] <name>
    local out='' name
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o | --output) out="$2"; shift ;;
            --output=*) out="${1#*=}" ;;
            *) name="$1" ;;
        esac
        shift
    done
    name="$(_dsnd_cr_resolve "${name:?}")" || return 1
    _dsnd_cr_load "$name"
    if [[ -n "$out" ]]; then tar -C "$(_dsnd_cr_rootfs "$name")" -cf "$out" .; else tar -C "$(_dsnd_cr_rootfs "$name")" -cf - .; fi
}

dsnd_cmd_prune() { # docker container prune [-f]
    local f=0 name rc=0 ans
    [[ "${1:-}" == -f || "${1:-}" == --force ]] && f=1
    local -a dead=()
    for name in $(_dsnd_cr_names); do
        _dsnd_cr_load "$name"
        [[ "$(_dsnd_cr_status "$name")" == exited ]] && dead+=("$name")
    done
    [[ ${#dead[@]} -gt 0 ]] || { echo "Total reclaimed space: 0B"; return 0; }
    if [[ "$f" != 1 ]]; then
        printf 'WARNING! This will remove all stopped containers.\nAre you sure you want to continue? [y/N] '
        read -r ans
        [[ "$ans" == y || "$ans" == Y ]] || return 1
    fi
    printf 'Deleted Containers:\n'
    for name in "${dead[@]}"; do _dsnd_cr_remove "$name"; echo "(id) $name"; done
    echo "Total reclaimed space: 0B"
    return 0
}

dsnd_cmd_stats() { # docker stats [--no-stream] [name…]
    local stream=1 name rss pids t1 t2 cpu memt
    local -a names=() rows=()
    [[ "${1:-}" == --no-stream ]] && { stream=0; shift; }
    if [[ $# -gt 0 ]]; then
        for name in "$@"; do names+=("$(_dsnd_cr_resolve "$name")"); done
    else
        mapfile -t names < <(_dsnd_ps_names 0)
    fi
    memt="$(awk '/^MemTotal/ {print $2}' /proc/meminfo 2>/dev/null)" || true
    while :; do
        rows=()
        for name in "${names[@]}"; do
            _dsnd_cr_load "$name"
            if [[ "$(_dsnd_cr_status "$name")" == running ]]; then
                read -r rss pids t1 < <(_dsnd_stat_group "$M_PID")
                if [[ "$stream" == 1 ]]; then sleep 1; read -r _ _ t2 < <(_dsnd_stat_group "$M_PID"); else t2="$t1"; fi
                cpu="$(awk -v a="$t1" -v b="$t2" -v c="$(getconf CLK_TCK 2>/dev/null || echo 100)" 'BEGIN {printf "%.2f", (b - a) * 100 / c}')"
            else
                rss=0 pids=0 cpu=0
            fi
            rows+=("$(printf '%s\t%s\t%s%%\t%s / %s\t%s%%\t0B / 0B\t0B / 0B\t%s' "${M_ID:0:12}" "$name" "$cpu" \
                "$(_dsnd_human_kb $((rss / 1024)))" "$(_dsnd_human_kb $((${memt:-0} / 1024)))" \
                "$(awk -v m="$rss" -v t="${memt:-0}" 'BEGIN {printf "%.2f", t ? m * 100 / t : 0}')" "$pids")")
        done
        { printf 'CONTAINER ID\tNAME\tCPU %%\tMEM USAGE / LIMIT\tMEM %%\tNET I/O\tBLOCK I/O\tPIDS\n'; printf '%s\n' "${rows[@]}"; } | _dsnd_table_tab
        [[ "$stream" == 1 ]] || break
    done
    return 0
}

_dsnd_stat_group() { # <pgid> — 進程組的 RSS 總和(kB)、進程數、CPU tick 總和
    local p f pgrp v rss=0 n=0 tick=0
    for p in /proc/[0-9]*; do
        f="$(cat "$p/stat" 2>/dev/null)" || continue
        f="${f##*) }"
        read -r _ _ pgrp _ _ _ _ _ _ _ _ utime stime _ <<<"$f"
        [[ "$pgrp" == "$1" ]] || continue
        n=$((n + 1))
        v="$(awk '/^VmRSS/ {print $2}' "$p/status" 2>/dev/null)" || true
        rss=$((rss + ${v:-0}))
        tick=$((tick + ${utime:-0} + ${stime:-0}))
    done
    echo "$rss $n $tick"
}

dsnd_cmd_rename() { # docker rename <old> <new>
    local base old new
    old="$(_dsnd_cr_resolve "${1:?}")" || return 1
    new="${2:?}"
    _dsnd_cr_valid_name "$new" || die "Error: invalid container name $new"
    base="$(_dsnd_cbase)"
    [[ ! -e "$base/containers/$new" ]] || die "Error: 容器名已存在:/$new"
    _dsnd_cr_load "$old"
    mv "$base/containers/$old" "$base/containers/$new"
    [[ -d "$base/runs/$old" ]] && mv "$base/runs/$old" "$base/runs/$new"
    [[ -f "$base/logs/$old.log" ]] && mv -f "$base/logs/$old.log" "$base/logs/$new.log"
    M_NAME="$new"
    M_LOG="$base/logs/$new.log"
    _dsnd_cr_save "$new"
    return 0
}

_dsnd_cr_autostart() { # 依 --restart 策略重放未運行的容器(always / unless-stopped)
    local name st
    for name in $(_dsnd_cr_names); do
        _dsnd_cr_load "$name" || continue
        case "$M_RESTART" in always | unless-stopped) ;; *) continue ;; esac
        [[ "$M_RESTART" == unless-stopped && "$M_MANUALLY_STOPPED" == 1 ]] && continue
        st="$(_dsnd_cr_status "$name")"
        [[ "$st" == running ]] && continue
        dsnd_cmd_start "$name" >/dev/null 2>&1 || warn "自動重啟容器失敗:$name"
    done
    return 0
}

# 舊名稱相容(內部與既有呼叫端沿用)
do_scrub_run() { dsnd_cmd_run "$@"; }
dsnd_cr_ps() { dsnd_cmd_ps "$@"; }
dsnd_cr_stop() { dsnd_cmd_stop "$@"; }
dsnd_cr_rm() { dsnd_cmd_rm "$@"; }
dsnd_cr_logs() { dsnd_cmd_logs "$@"; }

# ── 無掛載模式(mountless):skopeo + umoci + chroot,繞過 dockerd 層存儲 ──
# 適用於無 CAP_SYS_ADMIN 且無 user namespace 的容器:graphdriver(chrootarchive unshare)與
# containerd snapshotter(bind 臨時掛載)解層皆 EPERM,pull/load/run 必死。
# 映像庫:$DSND_MOUNTLESS_ROOT/images/<ref>(OCI layout)+ refs/<ref>(已安裝清單)
_dsnd_ml_root() { echo "${DSND_MOUNTLESS_ROOT:-/var/lib/dsnd-images}"; }

dsnd_ml_imgdir() { # <ref> — 映像在庫內的 OCI layout 目錄
    echo "$(_dsnd_ml_root)/images/$(_dsnd_img_safe "$(_dsnd_ref_norm "$1")")"
}

_dsnd_ml_has() { # <ref> — 庫內是否有此映像(refs 有記錄才算)
    [[ -f "$(_dsnd_ml_root)/refs/$(_dsnd_img_safe "$(_dsnd_ref_norm "$1")")" ]]
}

# 部署無掛載模式(DSND_INSTALL_MOUNTLESS=1 強制):裝 skopeo/umoci(必要)、proot/jq(選配),接管 docker 指令;
# 失敗僅 warn 並回傳非零(增益功能,不得讓 install 失敗)
install_mountless_tools() {
    if [[ "${DSND_INSTALL_MOUNTLESS:-0}" != "1" ]] && ! mountless_needed; then
        return 0
    fi
    local -a missing=() opt=()
    command -v "${DSND_SKOPEO_BIN:-skopeo}" >/dev/null 2>&1 || missing+=(skopeo)
    command -v "${DSND_UMOCI_BIN:-umoci}" >/dev/null 2>&1 || missing+=(umoci)
    if ! _dsnd_proot_ok; then
        if _dsnd_chroot_ok; then opt+=(proot); else missing+=(proot); fi
    fi
    command -v jq >/dev/null 2>&1 || opt+=(jq)
    if (( ${#missing[@]} > 0 )); then
        log "安裝無掛載模式工具:${missing[*]}"
        dsnd_pkg_install "${missing[@]}" || true
    fi
    if (( ${#opt[@]} > 0 )); then
        log "安裝選配工具(失敗僅降級):${opt[*]}"
        dsnd_pkg_install "${opt[@]}" || warn "選配工具安裝失敗:${opt[*]}(改用 chroot 執行器;docker compose 需 jq)"
    fi
    if ! command -v "${DSND_SKOPEO_BIN:-skopeo}" >/dev/null 2>&1 \
        || ! command -v "${DSND_UMOCI_BIN:-umoci}" >/dev/null 2>&1; then
        warn "skopeo/umoci 安裝失敗,無掛載模式未部署(此環境 docker pull/run 仍不可用)"
        return 1
    fi
    if [[ "$(unset DSND_EXECUTOR; _dsnd_executor_pick)" == direct ]]; then
        warn "此環境不允許 chroot/proot:docker run 將以 direct 執行器(無隔離)執行 — $(_dsnd_no_executor_msg)"
    fi
    local bindir="${DSND_BIN_DIR:-/usr/local/bin}"
    mkdir -p "$bindir"
    DSND_MOUNTLESS_ACTIVE=1
    _dsnd_docker_takeover "$bindir" || true
    log "docker 指令已接管:pull/run/create/ps/stop/rm/logs/images/volume/compose 由無掛載模式處理,其餘交真實 docker"
    _dsnd_takeover_verify || true
}

# 寫 docker CLI 包裝(POSIX sh):docker 相容子命令轉發 docker-nosystemd,其餘交真實 CLI。
# 標記行供接管、自癒與 doctor 判別;不設工具 guard(缺工具由 docker-nosystemd 回報)。
_dsnd_write_mountless_wrapper() { # <path> <real_cli> <bindir>
    cat >"$1" <<WRAPPER
#!/bin/sh
# BEGIN docker-nosystemd
# DSND-MODE: mountless
REAL=\${DSND_REAL_DOCKER:-$2}
DSND=\${DSND_BIN_DIR:-$3}/docker-nosystemd
[ -x "\$DSND" ] || exec "\$REAL" "\$@"
case "\$1" in
    pull|run|create|ps|rm|start|restart|kill|exec|inspect|logs|stop|top|cp|rename|wait|port|stats|pause|unpause|update|export|events|diff|commit|attach|images|rmi|image|save|load|tag|system|container|volume|compose)
        exec "\$DSND" "\$@" ;;
esac
exec "\$REAL" "\$@"
WRAPPER
    chmod +x "$1"
}

# 找 PATH 上第一個「非包裝」的 docker(真實 CLI);找不到回傳 1
_dsnd_find_real_docker() { # <bindir>
    local IFS=':' d p
    for d in $PATH; do
        [[ "$d" == "$1" ]] && continue
        p="$d/docker"
        [[ -f "$p" && -x "$p" ]] || continue
        grep -qs 'BEGIN docker-nosystemd' "$p" && continue
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

# 真實 docker CLI 搬到 $home/docker,原路徑與 $bindir/docker 都換成包裝:
# bash 指令快取與 PATH 順序從此都不影響(冪等;套件升級把真實檔回復時重跑即可)
_dsnd_docker_takeover() { # <bindir>
    local bindir="${1:-${DSND_BIN_DIR:-/usr/local/bin}}"
    local home="${DSND_REAL_DOCKER_HOME:-/usr/local/lib/docker-nosystemd}"
    local real target
    if real="$(_dsnd_find_real_docker "$bindir")"; then
        target="$real"
        command -v realpath >/dev/null 2>&1 && target="$(realpath "$real")"
        mkdir -p "$home"
        mv -f "$target" "$home/docker" || { warn "無法搬移真實 docker CLI($target),略過接管"; return 1; }
        [[ "$target" == "$real" ]] || rm -f "$real"
        printf '%s\n' "$real" >"$home/takenover"
    elif [[ -x "$home/docker" ]]; then
        real="$(head -n 1 "$home/takenover" 2>/dev/null)"
        real="${real:-$bindir/docker}"
    else
        warn "找不到真實 docker CLI:只部署相容層包裝(需要真實 CLI 的子命令會失敗)"
        real=""
    fi
    [[ -z "$real" || "$real" == "$bindir/docker" ]] || _dsnd_write_mountless_wrapper "$real" "$home/docker" "$bindir"
    _dsnd_write_mountless_wrapper "$bindir/docker" "$home/docker" "$bindir"
    log "docker 指令接管:$bindir/docker 改為包裝${real:+;真實 CLI 移至 $home/docker($real)}"
}

# 以預設 PATH 驗證 docker 指令會解析到包裝(DSND_VERIFY_PATH 可覆寫供測試)
_dsnd_takeover_verify() {
    local p
    p="$(env -i PATH="${DSND_VERIFY_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}" \
        sh -c 'command -v docker' 2>/dev/null)" || true
    if [[ -n "$p" ]] && grep -qs 'DSND-MODE: mountless' "$p"; then
        log "docker 指令攔截已生效:$p(同一 shell 先前執行過 docker 者,請先執行 hash -r)"
        return 0
    fi
    warn "docker 指令攔截未生效:預設 PATH 下 docker 解析為 '${p:-找不到}'"
    return 1
}

# do_start 尾端掛鉤:包裝被套件升級蓋掉時重新接管;依 --restart 策略重放容器
_dsnd_start_hooks() {
    local bindir="${DSND_BIN_DIR:-/usr/local/bin}"
    grep -qs 'DSND-MODE: mountless' "$bindir/docker" 2>/dev/null || return 0
    DSND_MOUNTLESS_ACTIVE=1
    _dsnd_docker_takeover "$bindir" || true
    _dsnd_cr_autostart || true
}

# <image>[:tag] [quiet] — skopeo 下載到無掛載映像庫(不經 dockerd),輸出仿 docker pull
dsnd_ml_pull() {
    [[ $# -ge 1 && -n "$1" ]] || die "用法:docker pull <image>[:tag]"
    local ref arch quiet="${2:-0}" skopeobin="${DSND_SKOPEO_BIN:-skopeo}"
    local dir tmp repo tag path old new
    local -a qflag=()
    ref="$(_dsnd_ref_norm "$1")"
    arch="$(_dsnd_goarch)"
    if ! command -v "$skopeobin" >/dev/null 2>&1 || ! command -v "${DSND_UMOCI_BIN:-umoci}" >/dev/null 2>&1; then
        die "skopeo/umoci 不可用;請重新執行 docker-nosystemd install(或手動安裝 skopeo umoci)"
    fi
    dir="$(dsnd_ml_imgdir "$ref")"
    tmp="$dir.tmp"
    repo="${ref%:*}"
    tag="${ref##*:}"
    (( quiet )) && qflag=(--quiet)
    mkdir -p "$(_dsnd_ml_root)/images"
    rm -rf "$tmp"
    old="$(_dsnd_oci_digests "$dir" 2>/dev/null)" || true
    if (( ! quiet )); then
        [[ "$1" == "$ref" ]] || printf 'Using default tag: latest\n'
        path="$repo"
        [[ "$path" == */* ]] && case "${path%%/*}" in *.* | *:* | localhost) path="${path#*/}" ;; esac
        [[ "$path" == */* ]] || path="library/$path"
        printf '%s: Pulling from %s\n' "$tag" "$path"
    fi
    # 僅取本機平台(否則多架構 manifest 會整份下載);先落 .tmp,成功才取代舊映像
    if ! "$skopeobin" copy "${qflag[@]}" --override-arch "$arch" --override-os linux \
        "docker://$ref" "oci:$tmp:img"; then
        rm -rf "$tmp"
        die "skopeo 下載失敗:$ref(庫內舊映像未更動)"
    fi
    rm -rf "$dir"
    mv "$tmp" "$dir"
    mkdir -p "$(_dsnd_ml_root)/refs"
    printf '%s\n' "$ref" >"$(_dsnd_ml_root)/refs/$(_dsnd_img_safe "$ref")"
    new="$(_dsnd_oci_digests "$dir")" || true
    if (( quiet )); then
        printf '%s\n' "${new%% *}"
    else
        printf 'Digest: %s\n' "${new%% *}"
        if [[ -n "$old" && "$old" == "$new" ]]; then
            printf 'Status: Image is up to date for %s\n' "$ref"
        else
            printf 'Status: Downloaded newer image for %s\n' "$ref"
        fi
    fi
}

# <imgdir> — 輸出 <manifest digest> <config digest>;任一缺則回傳 1
_dsnd_oci_digests() {
    local m c
    m="$(grep -oE 'sha256:[0-9a-f]{64}' "$1/index.json" 2>/dev/null | head -n 1)"
    [[ -n "$m" ]] || return 1
    c="$(sed -n '/"config"/,$p' "$1/blobs/sha256/${m#sha256:}" 2>/dev/null | grep -oE 'sha256:[0-9a-f]{64}' | head -n 1)"
    [[ -n "$c" ]] || return 1
    printf '%s %s\n' "$m" "$c"
}

dsnd_cmd_pull() { # docker pull [-q] [--platform …] <image>…
    local quiet=0 ref
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -q | --quiet) quiet=1 ;;
            --platform) shift ;;
            --platform=*) ;;
            -a | --all-tags) die "docker pull:無掛載模式不支援 --all-tags" ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    [[ $# -ge 1 ]] || die "docker pull requires at least 1 argument"
    for ref in "$@"; do
        dsnd_ml_pull "$ref" "$quiet"
    done
}

# <ref|ID 前綴> — 解析成映像庫 ref;找不到輸出空、回傳 1
dsnd_ml_find() {
    local q="$1" f ref d
    local root
    root="$(_dsnd_ml_root)"
    [[ -d "$root/refs" ]] || return 1
    q="$(_dsnd_ref_norm "$q")"
    for f in "$root"/refs/*; do
        [[ -e "$f" ]] || continue
        ref="$(head -n 1 "$f")"
        [[ "$ref" == "$q" ]] && {
            printf '%s\n' "$ref"
            return 0
        }
    done
    for f in "$root"/refs/*; do
        [[ -e "$f" ]] || continue
        d="$(_dsnd_oci_digests "$root/images/$(basename "$f")")" || continue
        d="${d##* }"
        [[ "${d#sha256:}" == "$1"* || "$d" == "$1"* ]] || continue
        printf '%s\n' "$(head -n 1 "$f")"
        return 0
    done
    return 1
}

# <ref> — 引用此映像的容器名(每行一個)
_dsnd_ml_users() {
    local n
    for n in $(_dsnd_cr_names); do
        _dsnd_cr_load "$n" || continue
        [[ "${M_IMAGE:-}" == "$1" ]] && printf '%s\n' "$n"
    done
    return 0
}

# <safe> — 真實目錄被刪時改掛到其他仍存在的 tag(其餘符號連結一併轉向)
_dsnd_ml_promote() {
    local safe="$1" imgdir f new='' b
    imgdir="$(_dsnd_ml_root)/images"
    for f in "$imgdir"/*; do
        [[ -L "$f" && "$(readlink "$f")" == "$safe" ]] && {
            new="${f##*/}"
            break
        }
    done
    if [[ -n "$new" ]]; then
        mv -f "$imgdir/$safe" "$imgdir/$new"
        for f in "$imgdir"/*; do
            [[ -L "$f" ]] || continue
            b="$(readlink "$f")"
            [[ "$b" == "$safe" ]] && ln -sfn "$new" "$f"
        done
    else
        rm -rf -- "${imgdir:?}/${safe:?}"
    fi
}

dsnd_cmd_rmi() { # docker rmi [-f] <image>… — 仿 docker rmi(Untagged:/Deleted:)
    local force=0 q ref safe real d
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f | --force) force=1 ;;
            --no-prune) ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    [[ $# -ge 1 ]] || die "docker rmi requires at least 1 argument"
    for q in "$@"; do
        ref="$(dsnd_ml_find "$q")" || die "Error: No such image: $q"
        if (( ! force )) && [[ -n "$(_dsnd_ml_users "$ref")" ]]; then
            die "Error: conflict: unable to remove repository reference \"$ref\" (must force) - container $(_dsnd_ml_users "$ref" | head -n 1) is using its referenced image"
        fi
        safe="$(_dsnd_img_safe "$ref")"
        real="$(_dsnd_ml_root)/images/$safe"
        printf 'Untagged: %s\n' "$ref"
        rm -f "$(_dsnd_ml_root)/refs/$safe"
        if [[ -L "$real" ]]; then
            rm -f "$real"
        else
            d="$(_dsnd_oci_digests "$real")" || d=''
            printf 'Deleted: %s\n' "${d##* }"
            _dsnd_ml_promote "$safe"
        fi
    done
}

dsnd_cmd_tag() { # docker tag SRC DST — 別名 ref 指向同一份 OCI layout
    [[ $# -eq 2 ]] || die "docker tag requires exactly 2 arguments"
    local ref dst real
    ref="$(dsnd_ml_find "$1")" || die "Error: No such image: $1"
    dst="$(_dsnd_ref_norm "$2")"
    printf '%s\n' "$dst" >"$(_dsnd_ml_root)/refs/$(_dsnd_img_safe "$dst")"
    real="$(_dsnd_ml_root)/images/$(_dsnd_img_safe "$ref")"
    [[ -L "$real" ]] && real="$(_dsnd_ml_root)/images/$(readlink "$real")"
    ln -sfn "${real##*/}" "$(_dsnd_ml_root)/images/$(_dsnd_img_safe "$dst")"
}

# <ref> — 同一映像的全部 ref(JSON 字串陣列)
_dsnd_ml_repotags_json() {
    local dir f
    dir="$(_dsnd_ml_root)/images/$(_dsnd_img_safe "$1")"
    local -a out=()
    for f in "$(_dsnd_ml_root)"/refs/*; do
        [[ -e "$f" ]] || continue
        [[ "$(readlink -f "$(_dsnd_ml_root)/images/$(basename "$f")" 2>/dev/null)" == "$(readlink -f "$dir" 2>/dev/null)" ]] || continue
        out+=("$(head -n 1 "$f")")
    done
    _dsnd_json_arr "${out[@]}"
}

# <ref> — 仿 docker image inspect 的 JSON(單一物件)
dsnd_ml_inspect_json() {
    local ref="$1" dir cfg cd created kb
    dir="$(dsnd_ml_imgdir "$ref")"
    read -r _md cd <<<"$(_dsnd_oci_digests "$dir")" || true
    cfg="$(_dsnd_oci_config "$dir")" || cfg='{}'
    created="$(_dsnd_epoch "$(_dsnd_json_field "$(cat "$dir/blobs/sha256/${cd#sha256:}" 2>/dev/null)" created)")"
    kb="$(du -sk "$dir" 2>/dev/null | cut -f1)" || kb=0
    printf '{"Id":"sha256:%s","RepoTags":%s,"RepoDigests":[],"Created":"%s","Container":"","ContainerConfig":%s,"DockerVersion":"","Author":"","Config":%s,"Architecture":"%s","Os":"%s","Size":%s,"GraphDriver":{"Data":{},"Name":"dsnd-mountless"},"RootFS":{"Type":"layers","Layers":[]},"Metadata":{"LastTagTime":"0001-01-01T00:00:00Z"}}\n' \
        "${cd#sha256:}" "$(_dsnd_ml_repotags_json "$ref")" "$(_dsnd_iso "$created")" "$cfg" "$cfg" \
        "$(_dsnd_json_field "$cfg" architecture)" "$(_dsnd_json_field "$cfg" os)" "${kb}000"
}

dsnd_cmd_images() { # docker images [REPO[:TAG]] [-a] [-q] [--digests] [--no-trunc] [-f reference=] [--format T]
    local quiet=0 digests=0 fmt='' ref_filter='' repo='' row created ref cid kb
    local -a rows=() js=() hdr=(REPOSITORY TAG)
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -a | --all | -s | --size | --no-trunc) ;;
            -q | --quiet) quiet=1 ;;
            --digests) digests=1 ;;
            -f | --filter) [[ "$2" == reference=* ]] && ref_filter="${2#reference=}"; shift ;;
            --filter=*) [[ "${1#*=}" == reference=* ]] && ref_filter="${1#*=reference=}" ;;
            --format) fmt="$2"; shift ;;
            --format=*) fmt="${1#*=}" ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    [[ $# -le 1 ]] || die "docker images requires at most 1 argument"
    repo="${1:-}"
    local refs_dir f dir d cfg
    refs_dir="$(_dsnd_ml_root)/refs"
    for f in "$refs_dir"/*; do
        [[ -e "$f" ]] || continue
        ref="$(head -n 1 "$f" 2>/dev/null)"
        [[ -n "$ref" ]] || continue
        [[ -z "$repo" || "$ref" == "$repo" || "${ref%:*}" == "$repo" ]] || continue
        [[ -z "$ref_filter" || "$ref" == "$ref_filter" || "$ref" == $ref_filter:* ]] || continue
        dir="$(dsnd_ml_imgdir "$ref")"
        d=()
        read -r -a d <<<"$(_dsnd_oci_digests "$dir")" || true
        cfg="$(_dsnd_oci_config "$dir")" || cfg=''
        created="$(date -u -d "$(_dsnd_json_field "$(cat "$(dsnd_ml_imgdir "$ref")/blobs/sha256/${d[1]#sha256:}" 2>/dev/null)" created)" +%s 2>/dev/null)" || created=0
        kb="$(du -sk "$dir" 2>/dev/null | cut -f1)" || kb=0
        rows+=("$created	$ref	${d[1]:-}	$kb")
    done
    (( ${#rows[@]} )) || rows=()
    if (( ${#rows[@]} )); then
        mapfile -t rows < <(printf '%s\n' "${rows[@]}" | sort -rn)
        if [[ -n "$fmt" ]]; then
            for row in "${rows[@]}"; do
                IFS=$'\t' read -r created ref cid kb <<<"$row"
                js+=("$(printf '{"Repository":%s,"Tag":%s,"ID":%s,"CreatedAt":%s,"CreatedSince":%s,"Size":%s}' \
                    "$(_dsnd_json_str "${ref%:*}")" "$(_dsnd_json_str "${ref##*:}")" "$(_dsnd_json_str "${cid:7:12}")" \
                    "$(_dsnd_json_str "$(_dsnd_iso "$created")")" "$(_dsnd_json_str "$(_dsnd_ago "$created")")" \
                    "$(_dsnd_json_str "$(_dsnd_human_kb "$kb")")")")
            done
            _dsnd_fmt_output "IMAGE ID" "[$(IFS=,; echo "${js[*]}")]" "$fmt" && return 0
        fi
        if (( quiet )); then
            for row in "${rows[@]}"; do
                IFS=$'\t' read -r _ _ cid _ <<<"$row"
                printf '%s\n' "${cid:7:12}"
            done
            return 0
        fi
    fi
    (( digests )) && hdr+=(DIGEST)
    hdr+=(IMAGE ID CREATED SIZE)
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r created ref cid kb <<<"$row"
        printf '%s\t%s' "${ref%:*}" "${ref##*:}"
        (( digests )) && printf '\t<none>'
        printf '\t%s\t%s\t%s\n' "${cid:7:12}" "$(_dsnd_ago "$created")" "$(_dsnd_human_kb "$kb")"
    done | _dsnd_print_table "${hdr[@]}"
}

dsnd_cmd_history() { # docker history <image> — 映像層歷史(來自 OCI config 的 history)
    local ref cfg
    [[ $# -eq 1 ]] || die "docker history requires exactly 1 argument"
    command -v jq >/dev/null 2>&1 || die "docker history 需要 jq(請安裝 jq 後重試)"
    ref="$(dsnd_ml_find "$1")" || die "Error: No such image: $1"
    cfg="$(_dsnd_oci_config "$(dsnd_ml_imgdir "$ref")")" || cfg='{}'
    printf 'IMAGE               CREATED         CREATED BY                                      SIZE      COMMENT\n'
    _dsnd_json_field "$cfg" history | jq -r --arg img "$ref" '
        to_entries[] | [ (if .key == 0 then $img else "<missing>" end),
            ((.value.Created // "") + "\t" + (.value.CreatedBy // "") + "\t"
                + ((.value.Size // 0 | floor) | tostring) + "\t" + (.value.Comment // "")) ] | @tsv' 2>/dev/null \
        | while IFS=$'\t' read -r img created by size comment; do
            printf '%-19s %-15s %-47s %-9s %s\n' "$img" "$(_dsnd_ago "$(_dsnd_epoch "$created")")" "$by" \
                "$(_dsnd_human_kb $((size / 1024)))" "$comment"
        done
}

dsnd_cmd_image_prune() { # docker image prune [-a] [-f] — 無 dangling 概念:-a 刪未被任何容器引用的映像
    local all=0 force=0 n ref f before after
    local -a del=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -a | --all) all=1 ;;
            -f | --force) force=1 ;;
            --filter) shift ;;
            --filter=*) ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    if (( ! force )); then
        printf 'WARNING! This will remove all %s images. Are you sure you want to continue? [y/N] ' \
            "$([[ $all == 1 ]] && echo unused || echo dangling)"
        IFS= read -r n || n=''
        [[ "$n" == [yY] ]] || {
            echo "cancelled"
            return 1
        }
    fi
    (( all )) || {
        printf 'Total reclaimed space: 0B\n'
        return 0
    }
    for f in "$(_dsnd_ml_root)"/refs/*; do
        [[ -e "$f" ]] || continue
        ref="$(head -n 1 "$f")"
        [[ -z "$(_dsnd_ml_users "$ref")" ]] || continue
        del+=("$ref")
    done
    before="$(du -sk "$(_dsnd_ml_root)/images" 2>/dev/null | cut -f1)" || before=0
    for ref in "${del[@]}"; do
        dsnd_cmd_rmi "$ref"
    done
    after="$(du -sk "$(_dsnd_ml_root)/images" 2>/dev/null | cut -f1)" || after=0
    printf 'Total reclaimed space: %s\n' "$(_dsnd_human_kb $((before - after)))"
}

# shellcheck disable=SC2178,SC2128  # 呼叫端同名區域陣列造成的誤判
dsnd_cmd_save() { # docker save [-o FILE] <image> — 匯出為 docker-archive(一次一個映像)
    local out='' ref tmp
    local skopeobin="${DSND_SKOPEO_BIN:-skopeo}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o | --output) out="$2"; shift ;;
            --output=*) out="${1#*=}" ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    [[ $# -eq 1 ]] || die "docker save:無掛載模式一次僅支援一個映像"
    ref="$(dsnd_ml_find "$1")" || die "Error: No such image: $1"
    if [[ -n "$out" ]]; then
        "$skopeobin" copy "oci:$(dsnd_ml_imgdir "$ref"):img" "docker-archive:$out:$ref"
        return $?
    fi
    tmp="$(mktemp)" || die "docker save:無法建立暫存檔"
    if "$skopeobin" copy "oci:$(dsnd_ml_imgdir "$ref"):img" "docker-archive:$tmp:$ref"; then
        cat "$tmp"
        rm -f "$tmp"
    else
        rm -f "$tmp"
        die "docker save 失敗:$ref"
    fi
}

dsnd_cmd_load() { # docker load [-i FILE] — 匯入 docker-archive 到無掛載映像庫
    local in='' tmp='' ref dir
    local skopeobin="${DSND_SKOPEO_BIN:-skopeo}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i | --input) in="$2"; shift ;;
            --input=*) in="${1#*=}" ;;
            -q | --quiet) ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    if [[ -z "$in" ]]; then
        tmp="$(mktemp)" || die "docker load:無法建立暫存檔"
        cat >"$tmp"
        in="$tmp"
    fi
    ref="$(_dsnd_json_arr_to_args <<<"$(_dsnd_json_field "$(tar -xOf "$in" manifest.json 2>/dev/null | head -c 65536)" RepoTags)" | head -n 1)"
    ref="$(_dsnd_ref_norm "${ref:-}")"
    [[ -n "$ref" ]] || {
        [[ -z "$tmp" ]] || rm -f "$tmp"
        die "docker load:封存檔內沒有映像標籤(RepoTags)"
    }
    dir="$(dsnd_ml_imgdir "$ref")"
    rm -rf "$dir.tmp"
    if ! "$skopeobin" copy "docker-archive:$in" "oci:$dir.tmp:img"; then
        [[ -z "$tmp" ]] || rm -f "$tmp"
        rm -rf "$dir.tmp"
        die "docker load 失敗(封存檔格式不支援)"
    fi
    [[ -z "$tmp" ]] || rm -f "$tmp"
    rm -rf "$dir"
    mv "$dir.tmp" "$dir"
    mkdir -p "$(_dsnd_ml_root)/refs"
    printf '%s\n' "$ref" >"$(_dsnd_ml_root)/refs/$(_dsnd_img_safe "$ref")"
    printf 'Loaded image: %s\n' "$ref"
}

dsnd_docker_image() { # docker image <sub> …
    local sub="${1:-ls}"
    [[ $# -gt 0 ]] && shift
    case "$sub" in
        ls | list) dsnd_cmd_images "$@" ;;
        pull) dsnd_cmd_pull "$@" ;;
        rm | remove) dsnd_cmd_rmi "$@" ;;
        tag) dsnd_cmd_tag "$@" ;;
        inspect) dsnd_cmd_inspect --type image "$@" ;;
        history) dsnd_cmd_history "$@" ;;
        prune) dsnd_cmd_image_prune "$@" ;;
        push) die "docker push:無掛載模式不支援(可用 docker save 匯出後在他處載入)" ;;
        *) _dsnd_exec_real image "$sub" "$@" ;;
    esac
}

dsnd_ml_images() { dsnd_cmd_images "$@"; }
dsnd_ml_rmi() { dsnd_cmd_rmi "$@"; }
# 自 <text>(已去掉最外層的 [ 或 {)掃描到配對的關閉符(同類括號計深度、略過字串內者),輸出中間內容。
_dsnd_json_until_close() { # <text> <close> <open>
    local rest="$1" depth=1 out="" ch quoted=0
    while [[ -n "$rest" ]]; do
        ch="${rest:0:1}"
        rest="${rest:1}"
        if [[ $quoted -eq 1 ]]; then
            case "$ch" in
                \\) out+="$ch${rest:0:1}"; rest="${rest:1}" ;;
                \") out+="$ch"; quoted=0 ;;
                *) out+="$ch" ;;
            esac
            continue
        fi
        case "$ch" in
            "$2") depth=$((depth - 1)); [[ $depth -eq 0 ]] && break ;;
            "$3") depth=$((depth + 1)) ;;
            \") quoted=1 ;;
        esac
        out+="$ch"
    done
    printf '%s\n' "$out"
}

# 從 JSON(單行或多行縮排)取 <key> 的值:陣列 → [ ... ]、物件 → { ... }(皆至配對的關閉符);
# 字串 → 去引號並解跳脫;null/缺鍵 → null。鍵須後接冒號(字串值內的同名文字不算)。
_dsnd_json_field() { # <json> <key>
    local j s rest="" out="" ch needle
    j="${1//$'\n'/ }"
    needle="\"$2\""
    s="$j"
    while [[ "$s" == *"$needle"* ]]; do
        s="${s#*"$needle"}"
        rest="${s#"${s%%[![:space:]]*}"}"
        [[ "$rest" == ":"* ]] && break
        s="$rest"
    done
    [[ "$rest" == ":"* ]] || { echo null; return 0; }
    s="${rest#:}"
    s="${s#"${s%%[![:space:]]*}"}"
    case "$s" in
        \[*) printf '[%s]\n' "$(_dsnd_json_until_close "${s#\[}" ] '[')" ;;
        \{*) printf '{%s}\n' "$(_dsnd_json_until_close "${s#\{}" '}' '{')" ;;
        null*) echo null ;;
        \"*)
            rest="${s#\"}"
            out=""
            while [[ -n "$rest" && "${rest:0:1}" != '"' ]]; do
                ch="${rest:0:1}"
                rest="${rest:1}"
                if [[ "$ch" == \\ && -n "$rest" ]]; then
                    ch="${rest:0:1}"
                    rest="${rest:1}"
                fi
                out+="$ch"
            done
            printf '%s\n' "$out" ;;
        *) printf '%s\n' "${s%%[,]*}" ;;
    esac
}

# 自 OCI layout 取映像 config blob 的頂層 "config" 物件:index.json → manifest blob → config blob。
# 不用 skopeo inspect:其輸出不含 Cmd / Entrypoint / WorkingDir。
_dsnd_oci_config() { # <imgdir>
    local dir="$1" digest
    digest="$(grep -oE 'sha256:[0-9a-f]{64}' "$dir/index.json" 2>/dev/null | head -n 1 || true)"
    [[ -n "$digest" ]] || return 1
    digest="$(sed -n '/"config"/,$p' "$dir/blobs/sha256/${digest#sha256:}" 2>/dev/null | grep -oE 'sha256:[0-9a-f]{64}' | head -n 1 || true)"
    [[ -n "$digest" ]] || return 1
    _dsnd_json_field "$(cat "$dir/blobs/sha256/${digest#sha256:}" 2>/dev/null)" config
}

# 載入映像 config 到呼叫端的陣列/變數(nameref):ENTRYPOINT / CMD / ENV / WORKDIR。
# 無掛載映像庫有該映像 → 直接讀 OCI layout 的 config blob;否則 docker image inspect .Config。
_dsnd_load_image_config() { # <image> <ep_arr> <cmd_arr> <env_arr> <wd_var> [<user_var>]
    local image="$1" cfg field
    local -n _ep="$2" _cmd="$3" _env="$4" _wd="$5"
    local _user_ref="${6:-}"
    if _dsnd_ml_has "$image"; then
        cfg="$(_dsnd_oci_config "$(dsnd_ml_imgdir "$image")" || true)"
    else
        local _db="${DSND_DOCKER_BIN:-docker}"
        if [[ "${DSND_MOUNTLESS_ACTIVE:-0}" == "1" ]]; then
            _db="$(_dsnd_real_cli 2>/dev/null || echo "${DSND_DOCKER_BIN:-docker}")"
        fi
        cfg="$("$_db" image inspect --format '{{json .Config}}' "$image" 2>/dev/null || true)"
    fi
    local -a _arr=()
    field="$(_dsnd_json_field "$cfg" Entrypoint)"
    mapfile -t _arr < <(_dsnd_json_arr_to_args "$field")
    _ep=("${_arr[@]}")
    field="$(_dsnd_json_field "$cfg" Cmd)"
    mapfile -t _arr < <(_dsnd_json_arr_to_args "$field")
    _cmd=("${_arr[@]}")
    field="$(_dsnd_json_field "$cfg" Env)"
    mapfile -t _arr < <(_dsnd_json_arr_to_args "$field")
    _env=("${_arr[@]}")
    _wd="$(_dsnd_json_field "$cfg" WorkingDir)"
    [[ "$_wd" != "null" ]] || _wd=""
    if [[ -n "$_user_ref" ]]; then
        local -n _user="$_user_ref"
        _user="$(_dsnd_json_field "$cfg" User)"
        [[ "$_user" != "null" ]] || _user=""
    fi
    return 0
}

# 把映像解成可 chroot 的 rootfs;stdout 輸出 rootfs 路徑,失敗回傳非零(目錄已清)。
# 庫內有映像 → umoci unpack(rootfs 在 <dir>/rootfs);否則 docker create → export。
_dsnd_materialize() { # <image> <dir>
    local image="$1" dir="$2" cid
    rm -rf "$dir"
    mkdir -p "$(dirname "$dir")"
    if _dsnd_ml_has "$image"; then
        if ! "${DSND_UMOCI_BIN:-umoci}" unpack --image "$(dsnd_ml_imgdir "$image"):img" "$dir" >/dev/null; then
            rm -rf "$dir"
            return 1
        fi
        echo "$dir/rootfs"
        return 0
    fi
    mkdir -p "$dir/rootfs"
    cid="$(docker create "$image" 2>/dev/null)" || { rm -rf "$dir"; return 1; }
    if ! docker export "$cid" | tar -x -C "$dir/rootfs"; then
        docker rm "$cid" >/dev/null 2>&1 || true
        rm -rf "$dir"
        return 1
    fi
    docker rm "$cid" >/dev/null 2>&1 || true
    echo "$dir/rootfs"
}

# 路徑已存在(含懸空符號連結)即不補:-e 對懸空符號連結為假(如 Alpine 的 /etc/mtab -> /proc/mounts,
# chroot 內無 /proc),需再檢查 -L
_dsnd_present() { [[ -e "$1" || -L "$1" ]]; }

# 補 chroot 執行期檔案(docker create 會注入、映像層裡不一定有):resolv.conf(複製宿主保 DNS)、
# hosts / hostname / mtab / dev(pts、shm、基本設備節);已存在者不覆蓋(resolv.conf 除外:docker 一律覆蓋)。

# <rootfs> — chroot 執行器的執行期檔案:網路同宿主(沿用宿主 DNS),套用 --dns / --add-host / --hostname
_dsnd_inject_runtime_files() {
    local r="$1" src="${DSND_RESOLV_CONF:-/etc/resolv.conf}" dns h spec
    mkdir -p "$r/etc" "$r/dev/pts" "$r/dev/shm"
    if [[ ${RUN_DNS[*]+x} ]]; then
        : >"$r/etc/resolv.conf"
        for dns in "${RUN_DNS[@]}"; do
            printf 'nameserver %s\n' "$dns" >>"$r/etc/resolv.conf"
        done
    elif [[ -f "$src" ]]; then
        rm -f "$r/etc/resolv.conf"
        cp "$src" "$r/etc/resolv.conf"
    fi
    _dsnd_present "$r/etc/hosts" || printf '127.0.0.1\tlocalhost\n::1\tlocalhost\n' >"$r/etc/hosts"
    for h in "${RUN_ADDHOST[@]}"; do
        printf '%s %s\n' "${h#*:}" "${h%:*}" >>"$r/etc/hosts"
    done
    if [[ -n "${RUN_HOSTNAME:-}" ]]; then
        rm -f "$r/etc/hostname"
        printf '%s\n' "$RUN_HOSTNAME" >"$r/etc/hostname"
    elif ! _dsnd_present "$r/etc/hostname"; then
        { hostname || echo localhost; } >"$r/etc/hostname"
    fi
    _dsnd_present "$r/etc/mtab" || ln -s /proc/mounts "$r/etc/mtab"
    for spec in 'null c 1 3' 'zero c 1 5' 'random c 1 8' 'urandom c 1 9' 'tty c 5 0'; do
        read -r -a p <<< "$spec"
        _dsnd_present "$r/dev/${p[0]}" || mknod -m 666 "$r/dev/${p[0]}" "${p[1]}" "${p[2]}" "${p[3]}" 2>/dev/null || true
    done
    return 0
}

# <volume name> — 引用此卷的容器名(每行一個;M_BINDS 來源等於卷目錄)
_dsnd_vol_users() {
    local n i
    for n in $(_dsnd_cr_names); do
        _dsnd_cr_load "$n" || continue
        for ((i = 0; i < ${#M_BINDS[@]}; i += 2)); do
            [[ "${M_BINDS[$i]}" == "$(_dsnd_volroot)/$1" ]] && {
                printf '%s\n' "$n"
                break
            }
        done
    done
    return 0
}

# <name> — 仿 docker volume inspect 的 JSON(單一物件)
# shellcheck disable=SC2178,SC2128  # 呼叫端同名區域陣列造成的誤判
dsnd_vol_json() {
    local n="$1" d created labels='{}'
    d="$(_dsnd_volroot)/$1"
    created="$(_dsnd_iso "$(stat -c %Y "$d" 2>/dev/null || echo 0)")"
    [[ -f "$(_dsnd_volroot)/.meta/$n" ]] && labels="$(cat "$(_dsnd_volroot)/.meta/$n")"
    printf '{"CreatedAt":"%s","Driver":"local","Labels":%s,"Mountpoint":"%s","Name":%s,"Options":{},"Scope":"local"}\n' \
        "$created" "${labels:-{\}}" "$d" "$(_dsnd_json_str "$n")"
}

dsnd_docker_volume() { # docker volume <sub> …
    local sub="${1:-ls}"
    if [[ $# -gt 0 ]]; then shift; fi
    local root name quiet=0 fmt='' nf='' d ans force=0
    root="$(_dsnd_volroot)"
    local -a labels=() names=() js=() out=()
    case "$sub" in
        create)
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -d | --driver | -o | --opt) shift ;;
                    --driver=* | --opt=*) ;;
                    --label=*) labels+=("${1#*=}") ;;
                    --label | -l) labels+=("$2"); shift ;;
                    --) shift; break ;;
                    -*) die "unknown flag: $1" ;;
                    *) break ;;
                esac
                shift
            done
            [[ $# -eq 1 ]] || die "docker volume create requires exactly 1 argument"
            name="$1"
            [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "create $name: \"$name\" includes invalid characters for a local volume name, only \"[a-zA-Z0-9][a-zA-Z0-9_.-]\" are allowed"
            mkdir -p "$root/$name" "$root/.meta"
            if (( ${#labels[@]} )); then
                local lb='' kv
                for kv in "${labels[@]}"; do
                    lb+="${lb:+,}$(printf '%s:%s' "$(_dsnd_json_str "${kv%%=*}")" "$(_dsnd_json_str "${kv#*=}")")"
                done
                printf '{%s}' "$lb" >"$root/.meta/$name"
            fi
            printf '%s\n' "$name"
            ;;
        ls | list)
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -q | --quiet) quiet=1 ;;
                    --filter) [[ "$2" == name=* ]] && nf="${2#name=}"; shift ;;
                    --filter=*) [[ "${1#*=}" == name=* ]] && nf="${1#*=name=}" ;;
                    --format) fmt="$2"; shift ;;
                    --format=*) fmt="${1#*=}" ;;
                    --) shift; break ;;
                    -*) die "unknown flag: $1" ;;
                    *) break ;;
                esac
                shift
            done
            for d in "$root"/*/; do
                [[ -d "$d" ]] || continue
                name="${d%/}"
                name="${name##*/}"
                [[ "$name" == .* || (-n "$nf" && "$name" != *"$nf"*) ]] && continue
                names+=("$name")
            done
            (( ${#names[@]} )) || {
                (( quiet )) || printf 'DRIVER    VOLUME NAME\n'
                return 0
            }
            if [[ -n "$fmt" ]]; then
                for name in "${names[@]}"; do
                    js+=("$(printf '{"Name":%s,"Driver":"local"}' "$(_dsnd_json_str "$name")")")
                done
                _dsnd_fmt_output "VOLUME NAME" "[$(IFS=,; echo "${js[*]}")]" "$fmt" && return 0
            fi
            if (( quiet )); then
                printf '%s\n' "${names[@]}"
                return 0
            fi
            printf '%s\n' "${names[@]}" | while read -r name; do printf 'local\t%s\n' "$name"; done \
                | _dsnd_print_table DRIVER "VOLUME NAME"
            ;;
        inspect)
            [[ $# -ge 1 ]] || die "docker volume inspect requires at least 1 argument"
            for name in "$@"; do
                [[ -d "$root/$name" ]] || die "Error: No such volume: $name"
                out+=("$(dsnd_vol_json "$name")")
            done
            printf '[%s]\n' "$(IFS=,; echo "${out[*]}")"
            ;;
        rm | remove)
            [[ "${1:-}" == -f || "${1:-}" == --force ]] && {
                force=1
                shift
            }
            [[ $# -ge 1 ]] || die "docker volume rm requires at least 1 argument"
            for name in "$@"; do
                [[ -d "$root/$name" ]] || die "Error: No such volume: $name"
                (( force )) || [[ -z "$(_dsnd_vol_users "$name")" ]] \
                    || die "Error: remove $name: volume is in use - [$(_dsnd_vol_users "$name" | head -n 1)]"
                rm -rf -- "${root:?}/${name:?}" "${root:?}/.meta/${name:?}"
                printf '%s\n' "$name"
            done
            ;;
        prune)
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -f | --force) force=1 ;;
                    --filter) shift ;;
                    --filter=*) ;;
                    --) shift; break ;;
                    -*) die "unknown flag: $1" ;;
                    *) break ;;
                esac
                shift
            done
            if (( ! force )); then
                printf 'WARNING! This will remove all local volumes not used by at least one container. Are you sure you want to continue? [y/N] '
                IFS= read -r ans || ans=''
                [[ "$ans" == [yY] ]] || {
                    echo "cancelled"
                    return 1
                }
            fi
            for d in "$root"/*/; do
                [[ -d "$d" ]] || continue
                name="${d%/}"
                name="${name##*/}"
                [[ "$name" == .* ]] && continue
                [[ -z "$(_dsnd_vol_users "$name")" ]] || continue
                printf '%s\n' "$name"
                rm -rf -- "${root:?}/${name:?}" "${root:?}/.meta/${name:?}"
            done
            ;;
        *) _dsnd_exec_real volume "$sub" "$@" ;;
    esac
}

dsnd_cmd_system_df() { # docker system df
    local img_root vol_root
    img_root="$(_dsnd_ml_root)"
    vol_root="$(_dsnd_volroot)"
    local img_total=0 img_active=0 reclaim_kb=0 img_kb=0 k f ref n
    local c_total=0 c_active=0 vol_total=0 vol_active=0 vol_kb=0 d
    img_kb="$(du -sk "$img_root/images" 2>/dev/null | cut -f1)" || img_kb=0
    for f in "$img_root"/refs/*; do
        [[ -e "$f" ]] || continue
        ref="$(head -n 1 "$f")"
        img_total=$((img_total + 1))
        if [[ -n "$(_dsnd_ml_users "$ref")" ]]; then
            img_active=$((img_active + 1))
        else
            k="$(du -sk "$img_root/images/$(basename "$f")" 2>/dev/null | cut -f1)" || k=0
            reclaim_kb=$((reclaim_kb + ${k:-0}))
        fi
    done
    for n in $(_dsnd_cr_names); do
        c_total=$((c_total + 1))
        [[ "$(_dsnd_cr_status "$n")" == running ]] && c_active=$((c_active + 1))
    done
    vol_kb="$(du -sk "$vol_root" 2>/dev/null | cut -f1)" || vol_kb=0
    for d in "$vol_root"/*/; do
        [[ -d "$d" ]] || continue
        n="${d%/}"
        n="${n##*/}"
        [[ "$n" == .* ]] && continue
        vol_total=$((vol_total + 1))
        [[ -z "$(_dsnd_vol_users "$n")" ]] || vol_active=$((vol_active + 1))
    done
    printf 'TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE\n'
    printf 'Images          %-9s %-9s %-9s %s\n' "$img_total" "$img_active" "$(_dsnd_human_kb "$img_kb")" \
        "$(_dsnd_human_kb "$reclaim_kb")$(
            (( img_kb > 0 )) && printf ' (%d%%)' $((reclaim_kb * 100 / img_kb))
        )"
    printf 'Containers      %-9s %-9s %-9s %s\n' "$c_total" "$c_active" 0B 0B
    printf 'Local Volumes   %-9s %-9s %-9s %s\n' "$vol_total" "$vol_active" "$(_dsnd_human_kb "$vol_kb")" 0B
    printf 'Build Cache     %-9s %-9s %-9s %s\n' 0 0 0B 0B
}

dsnd_cmd_system_prune() { # docker system prune [-a] [-f] [--volumes]
    local all=0 force=0 vols=0 ans
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -a | --all) all=1 ;;
            -f | --force) force=1 ;;
            --volumes) vols=1 ;;
            --filter) shift ;;
            --filter=*) ;;
            --) shift; break ;;
            -*) die "unknown flag: $1" ;;
            *) break ;;
        esac
        shift
    done
    if (( ! force )); then
        local vline=''
        if (( vols )); then vline='\n  - all volumes not used by at least one container'; fi
        printf 'WARNING! This will remove:\n  - all stopped containers\n  - all unused images%s\nAre you sure you want to continue? [y/N] ' "$vline"
        IFS= read -r ans || ans=''
        [[ "$ans" == [yY] ]] || {
            echo "cancelled"
            return 1
        }
    fi
    dsnd_cmd_prune -f
    (( all )) && dsnd_cmd_image_prune -a -f
    (( vols )) && dsnd_docker_volume prune -f
    return 0
}

dsnd_docker_system() { # docker system <sub> …
    local sub="${1:-info}"
    [[ $# -gt 0 ]] && shift
    case "$sub" in
        df) dsnd_cmd_system_df ;;
        prune) dsnd_cmd_system_prune "$@" ;;
        *) _dsnd_exec_real system "$sub" "$@" ;;
    esac
}

# ── compose 子集(設定正規化交真實 compose 插件;需 jq)───────────────────────

# compose 設定 → 行協定:每行「KEY<TAB>值…」,SVC 行開始一個服務;同服務的 KEY 可重複。
# shellcheck disable=SC2016  # jq 程式內的 $ 變數
_DSND_COMPOSE_JQ='
. as $top
| .services
| to_entries[]
| .key as $s
| .value as $v
| "SVC\t" + $s,
  "NAME\t" + ($v.container_name // ($proj + "-" + $s + "-1")),
  "IMG\t" + ($v.image // ""),
  "PROFILE\t" + ((($v.profiles // []) | map(tostring) | join(","))),
  (if ($v | has("build")) then "BUILD\t1" else empty end),
  (if ($v.command | type) == "string" then "CMDSH\t" + $v.command
   elif ($v.command | type) == "array" then $v.command[] | "CMD\t" + tostring
   else empty end),
  (if ($v.entrypoint | type) == "string" then ($v.entrypoint | [splits(" +")] | if length > 0 then .[] | "EP\t" + . else "EPEMPTY\t1" end)
   elif ($v.entrypoint | type) == "array" then (if ($v.entrypoint | length) == 0 then "EPEMPTY\t1" else $v.entrypoint[] | "EP\t" + tostring end)
   else empty end),
  (if ($v.environment | type) == "object" then $v.environment | to_entries[] | (if .value == null then "ENV\t" + .key else "ENV\t" + .key + "=" + (.value | tostring) end)
   elif ($v.environment | type) == "array" then $v.environment[] | "ENV\t" + tostring
   else empty end),
  (if ($v.labels | type) == "object" then $v.labels | to_entries[] | "LABEL\t" + .key + "=" + (.value | tostring)
   elif ($v.labels | type) == "array" then $v.labels[] | "LABEL\t" + tostring
   else empty end),
  (($v.volumes // [])[] | if type == "object" then "VOL\t" + (.type // "volume") + "\t" + (if .source then (.source | tostring) else "-" end) + "\t" + (.target // "") else "VOLS\t" + . end),
  (if ($v.depends_on | type) == "array" then $v.depends_on[] | if type == "object" then "DEP\t" + .service + "\t" + (.condition // "") else "DEP\t" + tostring + "\t" end
   elif ($v.depends_on | type) == "object" then $v.depends_on | to_entries[] | "DEP\t" + .key + "\t" + (.value.condition // "")
   else empty end),
  "USER\t" + (($v.user // "") | tostring),
  "WD\t" + (($v.working_dir // "") | tostring),
  "RESTART\t" + (($v.restart // "") | tostring),
  "HOSTNAME\t" + (($v.hostname // "") | tostring),
  "NET\t" + (($v.network_mode // "") | tostring),
  (($v.extra_hosts // [])[] | "ADDHOST\t" + tostring),
  (($v.dns // [])[] | if type == "array" then .[] | "DNS\t" + tostring else "DNS\t" + tostring end),
  (($v.ports // [])[] | "PORT\t" + tostring),
  (if ($v | has("healthcheck")) then "WARN\thealthcheck" else empty end),
  (if (($v.secrets // []) | length) > 0 then "WARN\tsecrets" else empty end),
  (if (($v.configs // []) | length) > 0 then "WARN\tconfigs" else empty end)
'

_dsnd_svc_lines() { # <服務> <KEY> — dsnd_compose 的 svc 關聯陣列中該服務指定 KEY 的所有值
    local line
    while IFS= read -r line; do
        [[ "$line" == "$2"$'\t'* ]] && printf '%s\n' "${line#"$2"$'\t'}"
    done <<< "${svc[$1]}"
    return 0
}

_dsnd_wanted() { # <服務> — 未指名服務 → 含全部無 profiles 的服務;否則須在指名清單內
    local w
    if [[ ${#wanted[@]} -eq 0 ]]; then
        [[ -z "$(_dsnd_svc_lines "$1" PROFILE)" ]]
        return $?
    fi
    for w in "${wanted[@]}"; do
        if [[ "$w" == "$1" ]]; then return 0; fi
    done
    return 1
}

_dsnd_compose_sort() { # <輸出陣列名> — 選取的服務依 depends_on 排序(循環依賴時依宣告順序)
    local -n _sorted="$1"
    local -A pend=()
    local a line d ok changed=1
    for a in "${!sel[@]}"; do pend["$a"]=1; done
    while ((${#pend[@]} > 0)) && ((changed)); do
        changed=0
        for a in "${order[@]}"; do
            [[ -n "${pend[$a]:-}" ]] || continue
            ok=1
            while IFS= read -r line; do
                [[ "$line" == "DEP"$'\t'* ]] || continue
                IFS=$'\t' read -r _ d <<< "$line"
                d="${d%%$'\t'*}"
                [[ -n "${pend[$d]:-}" ]] && ok=0
            done <<< "${svc[$a]}"
            if ((ok)); then _sorted+=("$a"); unset "pend[$a]"; changed=1; fi
        done
    done
    for a in "${order[@]}"; do
        if [[ -n "${pend[$a]:-}" ]]; then _sorted+=("$a"); fi
    done
    return 0
}

_dsnd_compose_vol() { # <pd> <專案> <VOL/VOLS 值> — 輸出 -v 用的「src:dst」;tmpfs 或無來源的匿名卷輸出空行
    local pd="$1" proj="$2" val="$3" ty='' src='' dst='' real=''
    if [[ "$val" == VOL$'\t'* ]]; then
        IFS=$'\t' read -r ty src dst <<< "${val#VOL}"
        [[ "$ty" == volume || "$ty" == bind ]] || return 0
        if [[ "$ty" == volume ]]; then
            [[ -n "${volmap[$src]:-}" ]] && printf '%s:%s\n' "${volmap[$src]}" "$dst" || printf '%s:%s\n' "${proj}_$src" "$dst"
            return 0
        fi
    else
        val="${val#VOLS}"
        val="${val#$'\t'}"
        if [[ "$val" == *:* ]]; then
            src="${val%%:*}"; val="${val#*:}"; dst="${val%%:*}"
        else
            dst="$val"
        fi
        if [[ -z "$src" ]]; then return 0; fi
        if [[ "$src" != /* && "$src" != .* && "$src" != ~* && "$src" != */* ]]; then
            [[ -n "${volmap[$src]:-}" ]] && printf '%s:%s\n' "${volmap[$src]}" "$dst" || printf '%s:%s\n' "${proj}_$src" "$dst"
            return 0
        fi
    fi
    # 綁定路徑:~ 與相對路徑(相對專案目錄)轉絕對路徑
    [[ "$src" == ~* ]] && src="$HOME${src#\~}"
    if [[ "$src" == /* ]]; then real="$src"; else real="$pd/${src#./}"; fi
    if [[ -d "$real" ]]; then real="$(cd -- "$real" 2>/dev/null && pwd)"; fi
    printf '%s:%s\n' "$real" "$dst"
}

dsnd_compose() { # <docker compose 參數…>
    local -a orig=("$@") files=() wanted=() cargs=() pargs=() names=()
    local sub='' pname="${COMPOSE_PROJECT_NAME:-}" pd='' envf='' real cfg fmt=''
    local det=0 force=0 nodeps=0 downv=0 logf=0 lognp=0 logtail='all' quiet=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p | --project-name) pname="${2:?}"; shift 2 ;;
            --project-name=*) pname="${1#*=}"; shift ;;
            -f | --file) files+=("${2:?}"); shift 2 ;;
            --file=*) files+=("${1#*=}"); shift ;;
            --project-directory) pd="${2:?}"; shift 2 ;;
            --project-directory=*) pd="${1#*=}"; shift ;;
            --env-file) envf="${2:?}"; shift 2 ;;
            --env-file=*) envf="${1#*=}"; shift ;;
            -*) _dsnd_exec_real compose "${orig[@]}" ;;
            *) sub="$1"; shift; break ;;
        esac
    done
    case "$sub" in
        up | ps | logs | stop | start | restart | kill | rm | down | pull) ;;
        *) _dsnd_exec_real compose "${orig[@]}" ;;
    esac
    command -v jq >/dev/null 2>&1 || die "無掛載模式的 docker compose 需要 jq(請安裝 jq 後重試)"
    local a
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d | --detach) det=1 ;;
            --force-recreate) force=1 ;;
            --no-deps) nodeps=1 ;;
            -v | --volumes) downv=1 ;;
            -f | --follow) logf=1 ;;
            --no-log-prefix) lognp=1 ;;
            --tail) logtail="${2:?}"; shift ;;
            --tail=*) logtail="${1#*=}" ;;
            -q | --quiet) quiet=1 ;;
            --format) fmt="$2"; shift ;;
            --format=*) fmt="${1#*=}" ;;
            --pull | --timeout | -t) shift ;;
            --pull=* | --wait | --wait-timeout=* | --timeout=* | -a | --all | --no-color | --no-build | --quiet-pull | --remove-orphans | --menu) ;;
            --abort-on-container-exit | --exit-code-from | --scale | --scale=*) die "無掛載模式不支援 docker compose $1" ;;
            -*) warn "忽略不支援的 docker compose 選項:$1" ;;
            *) wanted+=("$1") ;;
        esac
        shift
    done
    [[ "$logtail" != all ]] || logtail='+1'
    if [[ -z "$pd" ]]; then
        if [[ ${#files[@]} -gt 0 ]]; then
            pd="$(cd -- "$(dirname -- "${files[0]}")" 2>/dev/null && pwd || echo "$PWD")"
        else
            pd="$PWD"
        fi
    fi
    if [[ ${#files[@]} -eq 0 ]]; then
        if [[ -n "${COMPOSE_FILE:-}" ]]; then
            IFS=':' read -r -a files <<< "$COMPOSE_FILE"
        else
            for a in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do
                if [[ -f "$pd/$a" ]]; then files=("$pd/$a"); break; fi
            done
        fi
    fi
    [[ ${#files[@]} -gt 0 ]] || die "找不到 compose 檔(請以 -f 指定)"
    if [[ -z "$pname" ]]; then
        pname="$(basename -- "$pd" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
        [[ -n "$pname" ]] || pname='default'
    fi
    real="$(_dsnd_real_cli)" || die "找不到真實 docker CLI(無掛載模式的 compose 需要它正規化設定)"
    cargs=("$real" compose -p "$pname")
    for a in "${files[@]}"; do cargs+=(-f "$a"); done
    cargs+=(--project-directory "$pd")
    [[ -z "$envf" ]] || cargs+=(--env-file "$envf")
    cfg="$("${cargs[@]}" config --format json 2>/dev/null)" || die "docker compose config 失敗(請檢查 compose 檔與 .env)"
    # 服務定義(svc)與頂層具名卷(volmap)
    local -A svc=() volmap=() sel=()
    local -a order=() sorted=()
    local key rest line cur='' k v n img st d pre='' portwarn=0
    while IFS=$'\t' read -r key rest; do
        [[ -n "$key" ]] || continue
        if [[ "$key" == SVC ]]; then cur="$rest"; order+=("$cur"); svc["$cur"]=''; continue; fi
        svc["$cur"]+="$key"$'\t'"$rest"$'\n'
    done < <(printf '%s\n' "$cfg" | jq -r --arg proj "$pname" "$_DSND_COMPOSE_JQ")
    while IFS=$'\t' read -r k v; do
        [[ -n "$k" ]] && volmap["$k"]="$v"
    done < <(printf '%s\n' "$cfg" | jq -r --arg proj "$pname" '(.volumes // {}) | to_entries[] | "\(.key)\t\(.value.name // ($proj + "_" + .key))"')
    [[ ${#order[@]} -gt 0 ]] || die "compose 檔內沒有服務"
    for a in "${wanted[@]}"; do
        [[ -n "${svc[$a]:-}" ]] || die "no such service: $a"
    done
    case "$sub" in
        pull)
            for a in "${order[@]}"; do
                if _dsnd_wanted "$a"; then
                    img="$(_dsnd_svc_lines "$a" IMG)"
                    [[ -n "$img" ]] || continue
                    dsnd_cmd_pull ${quiet+-q} "$img" || return 1
                fi
            done
            ;;
        ps)
            pargs=(-a --filter "label=com.docker.compose.project=$pname")
            [[ -z "$fmt" ]] || pargs+=(--format "$fmt")
            dsnd_cmd_ps "${pargs[@]}"
            ;;
        logs)
            for a in "${order[@]}"; do
                _dsnd_wanted "$a" || continue
                n="$(_dsnd_svc_lines "$a" NAME)"
                _dsnd_cr_load "$n" || continue
                [[ -f "$M_LOG" ]] || continue
                if ((lognp)); then pre=''; else pre="$n  | "; fi
                if ((logf)); then
                    tail -n "$logtail" -F -- "$M_LOG" 2>/dev/null | while IFS= read -r line; do printf '%s%s\n' "$pre" "$line"; done
                else
                    tail -n "$logtail" -- "$M_LOG" 2>/dev/null | while IFS= read -r line; do printf '%s%s\n' "$pre" "$line"; done
                fi
            done
            ;;
        stop | start | restart | kill | rm | down)
            if [[ "$sub" == down ]]; then
                mapfile -t names < <(_dsnd_ps_names 1 "label=com.docker.compose.project=$pname")
            else
                for a in "${order[@]}"; do
                    if _dsnd_wanted "$a"; then
                        n="$(_dsnd_svc_lines "$a" NAME)"
                        _dsnd_cr_load "$n" && names+=("$n")
                    fi
                done
            fi
            if [[ ${#names[@]} -gt 0 ]]; then
                if [[ "$sub" == rm ]]; then dsnd_cmd_stop "${names[@]}" >/dev/null 2>&1; dsnd_cmd_rm "${names[@]}"
                else "dsnd_cmd_$sub" "${names[@]}"; fi
            fi
            if [[ "$sub" == down && $downv -eq 1 ]]; then
                local _vr
                _vr="$(_dsnd_volroot)"
                for a in "${!volmap[@]}"; do rm -rf -- "${_vr:?}/$a" "${_vr:?}/.meta/$a"; done
            fi
            ;;
        up)
            ((det)) || die "無掛載模式僅支援 docker compose up -d(前台請改用 docker compose run 或 docker run)"
            for a in "${order[@]}"; do
                if _dsnd_wanted "$a"; then sel["$a"]=1; fi
            done
            if [[ ${#wanted[@]} -gt 0 && $nodeps -eq 0 ]]; then
                # 一併啟動被指名服務的依賴(循環至不再增加)
                local changed=1
                while ((changed)); do
                    changed=0
                    for a in "${!sel[@]}"; do
                        while IFS=$'\t' read -r key rest; do
                            [[ "$key" == DEP ]] || continue
                            d="${rest%%$'\t'*}"
                            if [[ -z "${sel[$d]:-}" ]]; then sel["$d"]=1; changed=1; fi
                        done <<< "${svc[$a]}"
                    done
                done
            fi
            _dsnd_compose_sort sorted
            local -a rargs=() cmd=() ep=() vols=() eargs=()
            local entry='' vol
            for a in "${sorted[@]}"; do
                n="$(_dsnd_svc_lines "$a" NAME)"
                img="$(_dsnd_svc_lines "$a" IMG)"
                if [[ -z "$img" ]]; then die "compose 服務 $a 未指定 image(無掛載模式不支援 build;請改用現成映像)"; fi
                if _dsnd_cr_load "$n"; then
                    st="$(_dsnd_cr_status "$n")"
                    if [[ "$st" == running ]]; then
                        if ((force)); then dsnd_cmd_rm -f "$n" >/dev/null; else continue; fi
                    elif ((force)); then
                        dsnd_cmd_rm "$n" >/dev/null
                    else
                        dsnd_cmd_start "$n" >/dev/null
                        printf ' Container %s  Started\n' "$n"
                        continue
                    fi
                fi
                rargs=(-d --name "$n" --label "com.docker.compose.project=$pname" --label "com.docker.compose.service=$a")
                cmd=() ep=() vols=()
                while IFS=$'\t' read -r key rest; do
                    case "$key" in
                        CMD) cmd+=("$rest") ;;
                        CMDSH) cmd=(sh -c "$rest") ;;
                        EP) ep+=("$rest") ;;
                        EPEMPTY) rargs+=(--entrypoint=) ;;
                        ENV) [[ "$rest" == -* ]] || [[ "$rest" != *=* ]] || rargs+=(--env "$rest") ;;
                        LABEL) rargs+=(--label "$rest") ;;
                        VOL | VOLS)
                            vol="$(_dsnd_compose_vol "$pd" "$pname" "$key"$'\t'"$rest")"
                            [[ -z "$vol" ]] || vols+=(-v "$vol")
                            ;;
                        USER) [[ -z "$rest" ]] || rargs+=(-u "$rest") ;;
                        WD) [[ -z "$rest" ]] || rargs+=(-w "$rest") ;;
                        RESTART) [[ -z "$rest" ]] || rargs+=(--restart "$rest") ;;
                        HOSTNAME) [[ -z "$rest" ]] || rargs+=(--hostname "$rest") ;;
                        NET) [[ -z "$rest" ]] || rargs+=(--network "$rest") ;;
                        ADDHOST) rargs+=(--add-host "$rest") ;;
                        DNS) rargs+=(--dns "$rest") ;;
                        PORT) portwarn=1 ;;
                        WARN) warn "compose 服務 $a 的 $rest 未實作(忽略)" ;;
                    esac
                done <<< "${svc[$a]}"
                entry="${ep[0]:-}"
                if [[ ${#ep[@]} -gt 1 ]]; then cmd=("${ep[@]:1}" ${cmd[@]+"${cmd[@]}"}); fi
                eargs=()
                [[ -z "$entry" ]] || eargs=(--entrypoint "$entry")
                dsnd_cmd_run "${rargs[@]}" "${eargs[@]}" "${vols[@]}" "$img" ${cmd[@]+"${cmd[@]}"} || return 1
                printf ' Container %s  Started\n' "$n"
            done
            if ((portwarn)); then warn "compose 的 ports 不生效(無掛載模式共用宿主網路);請以宿主端口直接連線"; fi
            ;;
    esac
    return $?
}

# ── docker 子命令總分派 ────────────────────────────────────────────────────

# 無掛載體系的物件自己處理,其餘交真實 docker;子命令內部不受 set -e 影響(回傳碼照常傳出)。
dsnd_docker_dispatch() { # <sub> <args…>
    local sub="$1"
    shift
    case "$sub" in
        pull | run | create | ps | rm | start | restart | kill | exec | inspect | logs | stop | top | cp | rename | wait | stats | pause | unpause | update | export | images | rmi | tag | save | load) "dsnd_cmd_$sub" "$@" ;;
        image) dsnd_docker_image "$@" ;;
        volume) dsnd_docker_volume "$@" ;;
        system) dsnd_docker_system "$@" ;;
        compose) dsnd_compose "$@" ;;
        port)
            [[ $# -gt 0 ]] || die "docker port 需要容器名"
            _dsnd_cr_resolve "${1:?}" >/dev/null
            ;;
        events | diff | commit | attach) die "無掛載模式不支援 docker $sub" ;;
        *) _dsnd_exec_real "$sub" "$@" ;;
    esac
}

dsnd_docker_container() { # <sub> <args…>
    local sub="${1:-ls}"
    [[ $# -gt 0 ]] && shift
    case "$sub" in
        ls | list) dsnd_cmd_ps "$@" ;;
        prune) dsnd_cmd_prune "$@" ;;
        port) dsnd_docker_dispatch port "$@" ;;
        start | stop | restart | kill | rm | pause | unpause | update | export | wait | rename | exec | logs | top | cp | stats | inspect | attach | diff | commit) dsnd_docker_dispatch "$sub" "$@" ;;
        *) _dsnd_exec_real container "$sub" "$@" ;;
    esac
}

dsnd_docker() { # <sub> <args…> — 包裝轉來的 docker 指令入口
    local sub="$1"
    shift
    if [[ "$sub" == container ]]; then dsnd_docker_container "$@"; return $?; fi
    (set +e +o pipefail; dsnd_docker_dispatch "$sub" "$@")
}

# 探測 + 生成 daemon.json + 啟動,失敗自動降級重試
provision_with_fallback() {
    local net="${DSND_FORCE_NET_MODE:-}"
    if [[ -z "$net" ]]; then
        if probe_iptables_ok && probe_bridge_ok; then
            net="full"
        elif probe_bridge_ok; then
            net="noiptables"
        else
            net="none"
        fi
    fi
    # 起始存儲驅動:核心支援 + 實測掛載成功才用 overlay2;
    # 無特權容器掛載會 EPERM,直接以 vfs 起始省一輪失敗(DSND_FORCE_STORAGE 可覆蓋)
    local storage="${DSND_FORCE_STORAGE:-}"
    if [[ -z "$storage" ]]; then
        if probe_overlay_fs && probe_overlay_mount_ok; then
            storage="overlay2"
        else
            storage="vfs"
            warn "overlay 不可用(核心不支援或無掛載權限),存儲驅動直接使用 vfs"
        fi
    fi
    local attempt=0
    local prev_net prev_storage
    while ((attempt < 4)); do
        log "嘗試啟動 dockerd(網路模式:$net / 存儲:$storage)"
        write_daemon_config "$(netmode_iptables "$net")" "$(netmode_bridge "$net")" "$storage"
        do_stop >/dev/null 2>&1 || true
        rm -f "${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
        if DSND_READY_TIMEOUT="${DSND_INSTALL_READY_TIMEOUT:-20}" do_start; then
            DSND_NET_MODE_RESULT="$net"
            DSND_STORAGE_RESULT="$storage"
            [[ "$net" != "full" ]] && warn "已降級網路模式:$net(端口映射不可用;Cloudflare Tunnel 不受影響)"
            [[ "$storage" == "vfs" ]] && warn "存儲驅動降級為 vfs(效能較低,但相容性最好)"
            # dockerd 起來 ≠ 可用:映像層註冊需要 unshare(CLONE_NEWNS);
            # 無 CAP_SYS_ADMIN 的容器會在 pull/load 時才爆 EPERM,提前點破
            if ! probe_unshare_mount_ok; then
                if userns_wrap_needed; then
                    if probe_userns_range_map_ok; then
                        log "dockerd 以 user namespace 範圍映射模式運行:層內任意 uid/gid chown 均在映射內,docker pull 可正常註冊映像層"
                    else
                        log "dockerd 以 user namespace 單映射模式運行:映像層註冊的 unshare 將放行,但 tar 內映射外 gid 檔案(如 /etc/shadow,gid 42)chown 仍會 EINVAL(範圍映射不可用:${_DSND_RANGE_FAIL_REASON:-原因未知})"
                        warn "docker pull 可能部分失敗(lchown: invalid argument);宿主以特權模式運行容器可徹底解決"
                    fi
                elif [[ "${DSND_MOUNTLESS_ACTIVE:-0}" == "1" ]]; then
                    log "無掛載模式已啟用:docker pull/run/images/rmi 由包裝轉為 skopeo + umoci + chroot(不經 dockerd 層存儲);不支援 compose/端口映射"
                    warn "此容器缺少 CAP_SYS_ADMIN 且無 user namespace:dockerd 原生 pull/load/run 在任何存儲驅動下都會失敗(failed to register layer: unshare: operation not permitted)"
                    warn "需要完整 Docker(含 compose)時,宿主須以特權模式運行容器:docker run --privileged,或 --cap-add SYS_ADMIN --security-opt seccomp=unconfined"
                else
                    warn "unshare(CLONE_NEWNS)不可用:dockerd 已啟動,但拉取/載入/執行映像都會失敗(任何存儲驅動皆同:failed to register layer: unshare: operation not permitted)"
                    warn "此容器缺少 CAP_SYS_ADMIN;宿主以特權模式運行容器(docker run --privileged,或 --cap-add SYS_ADMIN --security-opt seccomp=unconfined)才能完整使用 Docker,或重新執行 install 部署無掛載模式"
                fi
            fi
            return 0
        fi
        # 記住本輪剛嘗試過的組合,再計算降級目標
        prev_net="$net"
        prev_storage="$storage"
        local hint
        hint="$(analyze_log_hint)"
        case "$hint" in
            storage) storage="vfs" ;;
            *) net="$(next_net_mode "$net")" ;;
        esac
        # 只有「降級前後組合不變」= 本輪已是 none/vfs 且剛試過,才允許放棄;
        # 直接檢查新組合會導致 vfs 輪從未執行(無特權容器 net 起始即 none 時必現)
        if [[ "$net" == "$prev_net" && "$storage" == "$prev_storage" ]]; then
            break
        fi
        attempt=$((attempt + 1))
    done
    if ! probe_cgroup; then
        warn "偵測到 cgroup 未掛載:無特權容器通常無法運行 dockerd(需宿主提供 cgroup 掛載或特權模式)"
    fi
    dump_log_tail 25
    die "dockerd 在所有降級組合下均啟動失敗,請執行 docker-nosystemd doctor 診斷"
}

do_install() {
    local distro init
    distro="$(detect_distro)" || die "不支援的發行版(僅支援 Debian/Ubuntu/Alpine)"
    init="$(detect_init)"
    log "偵測結果:發行版=$distro / init=$init"

    # 1) 安裝 engine + compose
    if [[ "$distro" == "alpine" ]]; then
        install_docker_alpine || die "apk 安裝 docker 失敗"
    else
        install_docker_apt "$distro" || die "apt 安裝 docker 失敗"
    fi
    command -v dockerd >/dev/null 2>&1 || die "dockerd 安裝後仍不存在"
    ensure_compose "$distro" || true

    # 2) 安裝管理腳本自身
    install_self || warn "無法複製自身到 ${DSND_BIN_PATH:-/usr/local/bin/docker-nosystemd}"

    # 3) 啟動 + 自啟配置
    if [[ "$init" == "systemd" ]]; then
        log "檢測到 systemd,使用 systemctl 啟用…"
        # K8s unprivileged pod 常見:/run/systemd 殘留 + apt postinst 已建
        # unit symlink → systemctl enable 靜默返回 0 但 daemon 從未運行。
        # 必須等 daemon 真的 ready 才算成功(短超時,避免失敗場景等滿默認值)。
        if systemctl enable --now docker >/dev/null 2>&1 \
            && DSND_READY_TIMEOUT="${DSND_SYSTEMD_WAIT:-8}" wait_daemon_ready; then
            print_summary "$distro" "systemd"
            return 0
        fi
        warn "systemctl 未能在本環境啟動 dockerd(K8s 容器常見:/run/systemd 殘留但 bus 不可用),改用手動模式"
    fi
    # 單映射(pull 會死)環境:先部署映像清洗工具鏈(dsnd-scrub + skopeo + docker 包裝),
    # 並啟動本地 scrub proxy + 注入 registry-mirrors — 讓 docker pull 透明走清洗
    install_scrub_tools || true
    local scrubbin="${DSND_SCRUB_BIN:-${DSND_BIN_DIR:-/usr/local/bin}/dsnd-scrub}"
    if [[ -x "$scrubbin" ]] && scrub_needed; then
        export DSND_PROXY_PORT="${DSND_PROXY_PORT:-5200}"
        proxy_start || true
    fi
    # 無 CAP_SYS_ADMIN 且無 user namespace(dockerd 層存儲必死)的環境:部署無掛載
    # 模式(skopeo + umoci + chroot)。包裝後寫 → 覆蓋 scrub 包裝,pull 走可用的路線
    install_mountless_tools || true
    provision_with_fallback
    inject_autostart
    print_summary "$distro" "rc.local+profile.d"
}

print_summary() { # distro autostart_method
    local distro="$1" method="$2"
    local dver cver
    dver="$(docker -v 2>/dev/null || echo '未知')"
    cver="$(docker compose version 2>/dev/null || echo '未安裝')"
    printf '\n'
    printf '═════════ 安裝摘要 ═════════\n'
    printf '  發行版      : %s\n' "$distro"
    printf '  Docker     : %s\n' "$dver"
    printf '  Compose    : %s\n' "$cver"
    printf '  daemon 狀態: %s\n' "$(is_running && echo '運行中' || echo '未運行')"
    printf '  網路模式   : %s\n' "${DSND_NET_MODE_RESULT:-N/A}"
    printf '  存儲驅動   : %s\n' "${DSND_STORAGE_RESULT:-N/A}"
    [[ "${DSND_MOUNTLESS_ACTIVE:-0}" == "1" ]] && printf '  執行模式   : %s\n' "無掛載(skopeo+umoci;執行器=$(unset DSND_EXECUTOR; _dsnd_executor_pick);不支援端口映射)"
    printf '  自啟配置   : %s\n' "$method"
    printf '  配置檔     : %s\n' "${DSND_CONF_FILE:-/etc/docker/daemon.json}"
    printf '  日誌       : %s\n' "${DSND_LOG_FILE:-/var/log/docker-nosystemd.log}"
    printf '════════════════════════════\n'
    return 0
}

# ═════════════════════ 診斷 ═════════════════════

do_doctor() {
    local distro="?" init="?" rc=0
    distro="$(detect_distro 2>/dev/null)" || { distro="unsupported"; rc=1; }
    init="$(detect_init)"
    printf '── docker-nosystemd 環境診斷 ──\n'
    printf '發行版        : %s\n' "$distro"
    printf 'init 系統     : %s\n' "$init"
    printf '當前用戶      : %s(uid=%s)\n' "$(id -un)" "$(id -u)"
    printf 'dockerd       : %s\n' "$(command -v dockerd || echo '未安裝')"
    printf 'docker CLI    : %s\n' "$(command -v docker || echo '未安裝')"
    if command -v docker >/dev/null 2>&1; then
        printf 'docker compose: %s\n' "$(docker compose version 2>/dev/null || echo '不可用')"
    fi
    printf 'iptables 可用 : %s\n' "$(probe_iptables_ok && echo '是' || echo '否(將降級 iptables=false)')"
    printf 'bridge 可用   : %s\n' "$(probe_bridge_ok && echo '是' || echo '否(將降級 bridge=none)')"
    local cg
    cg="$(cgroup_flavor)"
    case "$cg" in
        v2) printf 'cgroup 掛載   : 是(v2 unified)\n' ;;
        v1) printf 'cgroup 掛載   : 是(v1)\n' ;;
        *) printf 'cgroup 掛載   : 否(無特權容器將無法運行 dockerd)\n' ;;
    esac
    printf 'overlay 支援  : %s\n' "$(probe_overlay_fs && echo '是' || echo '否(將使用 vfs)')"
    printf 'overlay 掛載實測: %s\n' "$(probe_overlay_mount_ok && echo '是' || echo '否(核心支援但掛載被拒,將使用 vfs;常見於無特權容器)')"
    local sec cap sec_desc cap_desc
    sec="$(proc_status_field Seccomp || true)"
    case "$sec" in
        0) sec_desc="0(禁用)" ;;
        1) sec_desc="1(strict)" ;;
        2) sec_desc="2(過濾模式,系統調用可能受限)" ;;
        *) sec_desc="未知" ;;
    esac
    cap="$(proc_status_field CapEff || true)"
    if [[ "$cap" =~ ^0+$ ]]; then
        cap_desc="${cap:-未知}(無任何 capability)"
    else
        cap_desc="${cap:-未知}"
    fi
    printf 'unshare 掛載ns: %s\n' "$(probe_unshare_mount_ok && echo '是' || echo '否(缺 CAP_SYS_ADMIN:映像層註冊將失敗,需宿主開特權)')"
    printf 'user namespace: %s\n' "$(probe_unshare_userns_ok && echo '是' || echo '否(rootless 模式不可用)')"
    printf 'userns 包裝模式: %s\n' "$(userns_wrap_needed && echo '將啟用(dockerd 包進 unshare -Ur,繞過映像層註冊 EPERM)' || echo '未啟用')"
local _range_ok=0
probe_userns_range_map_ok && _range_ok=1
if [[ "$_range_ok" == 1 ]]; then
    printf 'userns 範圍映射: 可用(0-65535 恆等映射,層內任意 chown 放行)\n'
else
    printf 'userns 範圍映射: 不可用(%s;pull 對映射外 gid 檔案會 EINVAL)\n' "${_DSND_RANGE_FAIL_REASON:-原因未知}"
fi
local _scrub_bin="${DSND_SCRUB_BIN:-${DSND_BIN_DIR:-/usr/local/bin}/dsnd-scrub}"
local _scrub_desc
if [[ -x "$_scrub_bin" ]]; then
    _scrub_desc="已部署($_scrub_bin"
    if command -v "${DSND_SKOPEO_BIN:-skopeo}" >/dev/null 2>&1; then
        _scrub_desc+=" + skopeo"
    else
        _scrub_desc+="，但 skopeo 缺失"
    fi
    [[ -x "${DSND_BIN_DIR:-/usr/local/bin}/docker" ]] && _scrub_desc+="；docker pull 已自動轉發"
    _scrub_desc+=")"
elif scrub_needed; then
    _scrub_desc="未部署(此環境 docker pull 會 Lchown EINVAL；重新執行 install 可自動部署)"
else
    _scrub_desc="未部署(非單映射環境，無需)"
fi
printf 'scrub 工具     : %s\n' "$_scrub_desc"
local _proxy_desc
if [[ -x "$_scrub_bin" ]]; then
    if proxy_running; then
        _proxy_desc="運行中(PID $(cat "$(proxy_pidfile)" 2>/dev/null),埠 ${DSND_PROXY_PORT:-5200})"
    else
        _proxy_desc="未運行(start 將自動啟動)"
    fi
elif scrub_needed; then
    _proxy_desc="未部署(此環境 pull 會 EINVAL,重跑 install 可自動部署)"
else
    _proxy_desc="未部署(非單映射無需)"
fi
printf 'scrub proxy    : %s\n' "$_proxy_desc"
    local _ml_desc
    if command -v "${DSND_SKOPEO_BIN:-skopeo}" >/dev/null 2>&1 \
        && command -v "${DSND_UMOCI_BIN:-umoci}" >/dev/null 2>&1 \
        && [[ -x "${DSND_BIN_DIR:-/usr/local/bin}/docker" ]]; then
        _ml_desc="已部署(skopeo + umoci;docker pull/run/images/rmi 已轉發 skopeo+umoci+chroot)"
    elif mountless_needed; then
        _ml_desc="未部署(此環境 dockerd 無法註冊映像層;重新執行 install 可自動部署)"
    else
        _ml_desc="不適用(dockerd 可直接管理映像)"
    fi
    printf '無掛載模式     : %s\n' "$_ml_desc"
    local _wrap
    _wrap="$(env -i PATH="${DSND_VERIFY_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}" sh -c 'command -v docker' 2>/dev/null || true)"
    if [[ -n "$_wrap" && -f "$_wrap" ]] && grep -qs 'DSND-MODE: mountless' "$_wrap"; then
        printf 'docker 包裝    : 生效(%s;docker 指令由無掛載模式接管)\n' "$_wrap"
    else
        printf 'docker 包裝    : 未生效(此 shell 的 docker 直通真實 CLI;重新執行 install 可接管)\n'
    fi
    local _ex
    _ex="$(unset DSND_EXECUTOR; _dsnd_executor_pick)"
    if [[ "$_ex" == none ]]; then _ex="不可用:$(_dsnd_no_executor_msg)"; fi
    if [[ "$_ex" == direct ]]; then _ex="direct(無隔離:與宿主共用檔案系統與網路)"; fi
    printf '容器執行器     : %s\n' "$_ex"
    printf 'Seccomp       : %s\n' "$sec_desc"
    printf 'CapEff        : %s\n' "$cap_desc"
    printf 'daemon 狀態   : %s\n' "$(is_running && echo "運行中(PID $(cat "${DSND_PID_FILE:-/var/run/docker-nosystemd.pid}"))" || echo '未運行')"
    if is_running && command -v docker >/dev/null 2>&1; then
        printf 'docker info   : %s\n' "$(docker info >/dev/null 2>&1 && echo '正常' || echo '異常')"
    fi
    return "$rc"
}

# ═════════════════════ CLI ═════════════════════

usage() {
    cat <<'EOF'
docker-nosystemd — 無 systemd 環境的 Docker 安裝與管理

用法: docker-nosystemd <命令> [選項]

命令:
  install    安裝 Docker Engine + Compose v2,生成 daemon.json 並啟動(需 root)
             單映射(pull 會 EINVAL)環境自動部署 dsnd-scrub + skopeo + docker 包裝;
             無特權容器(無 CAP_SYS_ADMIN 且無 user namespace)自動部署無掛載模式
  start      啟動 dockerd,冪等(已運行則跳過)(需 root)
  stop       停止 dockerd,冪等(需 root)
  restart    重啟 dockerd(需 root)
  status     查詢 dockerd 運行狀態(運行中返回 0,未運行返回 1)
  logs [N|-f]
             查看 dockerd 日誌(默認 50 行,-f 跟隨)
  doctor     環境診斷(不修改任何東西)
  scrub-pull <image>[:tag]
             下載映像 → 層 uid/gid 歸零重簽 → docker load(單映射環境的一鍵拉取)
  help       顯示本說明

無掛載模式(需 root;部署後由 docker 包裝自動轉來,平常直接下 docker 指令即可):
  docker pull|images|rmi|tag|save|load   映像庫 /var/lib/dsnd-images(skopeo,不經 dockerd)
  docker run|create|start|stop|restart|kill|rm
                                         容器 = umoci 解包 + chroot(或 proot)執行
  docker ps|logs|exec|top|cp|inspect|stats|wait|rename|pause|unpause|update|export
  docker volume create|ls|inspect|rm|prune
                                         具名卷 /var/lib/dsnd-volumes
  docker system df|prune
  docker compose up -d|ps|logs|stop|start|restart|rm|down|pull
                                         compose 子集(設定交真實 compose 插件正規化;需 jq;
                                         不支援 build)
  限制:埠號映射不生效(容器共用宿主網路)、無網路隔離;
        未列出的 docker 子命令交真實 docker(在無特權容器內多數無法運作)
  安裝後同一 shell 若先前執行過 docker,請先執行 hash -r

選項(start/stop 支援):
  --quiet, -q   靜默模式

環境變量(高級):
  DSND_FORCE_NET_MODE=full|noiptables|none   強制網路模式
  DSND_FORCE_STORAGE=overlay2|vfs            強制存儲驅動
  DSND_FORCE_INSTALL=1                       強制重裝 engine
  DSND_USERNS_MODE=auto|never|force          dockerd 啟動包裝
  DSND_INSTALL_SCRUB=1                       強制部署 scrub 工具鏈
  DSND_SCRUB_URL=<base-url>                  dsnd-scrub 下載基底 URL
  DSND_PROXY_PORT=<port>                     scrub proxy 埠(默認 5200;單映射環境
                                               install 自動設定並注入 registry-mirrors)
  DSND_PROXY_PID_FILE / DSND_PROXY_LOG_FILE  proxy pidfile / 日誌路徑覆蓋
  DSND_INSTALL_MOUNTLESS=1                   強制部署無掛載模式(默認僅「無 CAP_SYS_ADMIN
                                               且無 user namespace」環境自動部署)
  DSND_MOUNTLESS_ROOT=<dir>                  無掛載映像庫根目錄(默認 /var/lib/dsnd-images)
  DSND_EXECUTOR=auto|proot|chroot|direct            無掛載容器執行器(默認 auto:實測 proot → chroot)
  DSND_VOLUME_ROOT=<dir>                     具名卷根目錄(默認 /var/lib/dsnd-volumes)
  DSND_REAL_DOCKER_HOME=<dir>                被接管的真實 docker CLI 存放目錄
                                               (默認 /usr/local/lib/docker-nosystemd)
  DSND_REAL_DOCKER=<path>                    docker 包裝轉呼叫的真實 CLI(測試用)
EOF
    return 0
}


main() {
    local _sub="${1:-}" _cmd
    if [[ -z "$_sub" ]]; then
        usage >&2
        return 1
    fi
    case "$_sub" in
        -h | --help | help)
            usage
            return 0
            ;;
        install)
            require_root || return 1
            shift
            do_install "$@"
            ;;
        start)
            require_root || return 1
            shift
            # 帶參數 = docker start <容器…>;無參(或僅 --quiet)= 啟動 dockerd
            if [[ $# -gt 0 && "$1" != --quiet && "$1" != -q ]]; then
                dsnd_docker start "$@"
                return $?
            fi
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --quiet | -q) export DSND_QUIET=1 ;;
                esac
                shift
            done
            do_start
            ;;
        stop)
            require_root || return 1
            shift
            # 帶參數 = docker stop <容器…>;無參(或僅 --quiet)= 停止 dockerd
            if [[ $# -gt 0 && "$1" != --quiet && "$1" != -q ]]; then
                dsnd_docker stop "$@"
                return $?
            fi
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --quiet | -q) export DSND_QUIET=1 ;;
                esac
                shift
            done
            do_stop
            ;;
        restart)
            require_root || return 1
            # 帶參數 = docker restart [-t N] <容器…>;無參 = 重啟 dockerd
            if [[ $# -gt 1 ]]; then
                shift
                dsnd_docker restart "$@"
                return $?
            fi
            do_restart
            ;;
        scrub-pull)
            shift
            do_scrub_pull "$@"
            ;;
        status)
            do_status
            ;;
        logs)
            shift
            # 第一參為 -f、--follow 或純數字 = dockerd 日誌(原行為);其他 = 容器日誌
            if [[ $# -gt 0 && "$1" != -f && "$1" != --follow && ! "$1" =~ ^[0-9]+$ ]]; then
                require_root || return 1
                dsnd_docker logs "$@"
                return $?
            fi
            do_logs "$@"
            ;;
        doctor)
            do_doctor
            ;;
        pull | run | create | ps | rm | kill | exec | inspect | top | cp | rename | wait | port | stats | pause | unpause | update | export | events | diff | commit | attach | images | rmi | image | save | load | tag | system | container | volume | compose)
            require_root || return 1
            _cmd="$_sub"
            shift
            dsnd_docker "$_cmd" "$@"
            ;;
        *)
            warn "未知命令:$_sub(使用 --help 查看用法)"
            return 1
            ;;
    esac
}

# 直接管線嚴格模式;被 source(單元測試)時不影響調用方
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    main "$@"
fi
