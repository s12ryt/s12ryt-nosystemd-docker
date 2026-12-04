#!/bin/bash
# 測試:容器執行核心(docker run 相容)
#   - 前台:選項解析與 chroot 命令組裝(函數 stub:docker / env / chroot)
#   - 後台 -d:真進程生命週期(ps / stop / start / rm / 日誌),以 PATH 上的假 chroot 執行
#   - do_install 在 systemd 失效時回退 provision
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/tests/lib.sh"
source "$SCRIPT_DIR/src/docker-nosystemd.sh"
T="$(t_tmpdir)"

_clear_overrides() { source "$SCRIPT_DIR/src/docker-nosystemd.sh"; }

_setup_run_stubs() {
    export DSND_EXECUTOR=chroot DSND_CHROOT_ROOT="$T/chroots" DSND_MOUNTLESS_ROOT="$T/ml"
    export DSND_VOLUME_ROOT="$T/vols" DSND_SKOPEO_BIN=/nonexistent/skopeo DSND_UMOCI_BIN=/nonexistent/umoci
    export DSND_MOUNTLESS_ACTIVE=0
    mkdir -p "$T/chroots" "$T/vols" "$T/fs/data"
    echo file >"$T/fs/data/file.txt"
    tar -cf "$T/fs.tar" -C "$T/fs" .
    : >"$T/chroot.calls"
    : >"$T/env.calls"
    : >"$T/docker.calls"
    docker() {
        echo "docker $*" >>"$T/docker.calls"
        case "$1 $2" in
            'image inspect')
                [[ "${*: -1}" == missing:* ]] && return 1
                [[ "$3" == --format ]] && echo '{"Entrypoint":["/app/server","--mode"],"Cmd":["serve"],"Env":["IMG=1"],"WorkingDir":""}'
                return 0 ;;
            'create '*) echo fake-cid-123 ;;
            'export '*) cat "$T/fs.tar" ;;
            *) return 0 ;;
        esac
    }
    env() { # 模擬 env -i NAME=VALUE… cmd:略過 -i 與 PATH/HOME,其餘匯出後執行
        while [[ $# -gt 0 && ( "$1" == -i || "$1" == *=* ) ]]; do
            case "$1" in
                -i | PATH=* | HOME=*) shift ;;
                *=*) echo "$1" >>"$T/env.calls"
                    export "$1"
                    shift ;;
            esac
        done
        "$@"
    }
    chroot() {
        echo "chroot $*" >>"$T/chroot.calls"
        local a r=''
        for a in "$@"; do [[ "$a" == --* ]] || { r="$a"; break; }; done
        if [[ -n "${EXPECT_VOL:-}" && -e "$r$EXPECT_VOL" ]]; then echo vol-ok >>"$T/chroot.calls"; fi
    }
}

_setup_fake_chroot() { # 建假 chroot(背景子進程看不到函數 stub)並輸出其目錄
    local d="$T/fakebin"
    mkdir -p "$d"
    printf '#!/bin/sh\ncase "$1" in --userspec=*) shift ;; esac\nshift\nexec "$@"\n' >"$d/chroot"
    chmod +x "$d/chroot"
    echo "$d"
}

test_cr_ps_lists_detached_container() {
    _clear_overrides
    _setup_run_stubs
    local fp
    fp="$(_setup_fake_chroot)"
    dsnd_cmd_run -d --name c1 -e PATH="$fp:/usr/bin:/bin" --entrypoint sleep busybox:latest 30 >/dev/null
    sleep 0.5
    local out
    out="$(dsnd_cmd_ps -a)"
    assert_contains "ps 表頭應為 docker 格式" "CONTAINER ID" "$out"
    assert_contains "ps 應列出容器" "c1" "$out"
    assert_contains "運行中狀態應為 Up" "Up" "$out"
    assert_contains "ps 應顯示命令" '"sleep 30"' "$out"
    assert_ok "後台容器應有獨立日誌檔" test -f "$T/chroots/logs/c1.log"
    dsnd_cmd_rm -f c1 >/dev/null
}

test_scrub_run_detach_rejects_duplicate_name() {
    _clear_overrides
    _setup_run_stubs
    local fp rc=0 out
    fp="$(_setup_fake_chroot)"
    dsnd_cmd_run -d --name dup -e PATH="$fp:/usr/bin:/bin" --entrypoint sleep busybox:latest 30 >/dev/null
    out="$( (dsnd_cmd_run -d --name dup -e PATH="$fp:/usr/bin:/bin" --entrypoint sleep busybox:latest 30) 2>&1 )" || rc=$?
    assert_eq "同名容器應回傳 1" 1 "$rc"
    assert_contains "應提示名稱已存在" "已存在" "$out"
    dsnd_cmd_rm -f dup >/dev/null
}

test_scrub_run_detached_lifecycle() {
    _clear_overrides
    _setup_run_stubs
    local fp out
    fp="$(_setup_fake_chroot)"
    dsnd_cmd_run -d --name c1 -e PATH="$fp:/usr/bin:/bin" --entrypoint sleep busybox:latest 30 >/dev/null
    dsnd_cmd_run -d --name c2 -e PATH="$fp:/usr/bin:/bin" --entrypoint sleep busybox:latest 30 >/dev/null
    sleep 0.5
    assert_ok "並行容器 c1 應有獨立 rootfs" test -d "$T/chroots/runs/c1"
    assert_ok "並行容器 c2 應有獨立 rootfs" test -d "$T/chroots/runs/c2"
    dsnd_cmd_rm -f c1 >/dev/null
    assert_ok "rm c1 應清掉 c1 的 rootfs" test ! -e "$T/chroots/runs/c1"
    assert_ok "rm c1 不應影響 c2" test -d "$T/chroots/runs/c2"
    dsnd_cmd_stop c1 >/dev/null 2>&1
    dsnd_cmd_stop c2 >/dev/null
    out="$(dsnd_cmd_ps -a)"
    assert_contains "stop 後應為 Exited" "Exited (143)" "$out"
    dsnd_cmd_start c2 >/dev/null
    sleep 0.5
    out="$(dsnd_cmd_ps -a)"
    assert_contains "start 應重新啟動" "Up" "$out"
    dsnd_cmd_rm -f c2 >/dev/null
    assert_ok "rm 應清掉容器記錄" test ! -e "$T/chroots/containers/c2"
}

test_scrub_run_defaults_to_image_cmd() {
    _clear_overrides
    _setup_run_stubs
    do_scrub_run busybox:latest >/dev/null
    assert_contains "無 cmd 應使用映像 Entrypoint+Cmd" '/rootfs /app/server --mode serve' "$(cat "$T/chroot.calls")"
    assert_contains "rootfs 應在 runs/<名> 下" "chroot $T/chroots/runs/" "$(cat "$T/chroot.calls")"
    assert_ok "前台跑完應清掉 rootfs" test -z "$(ls -A "$T/chroots/runs" 2>/dev/null)"
}

test_scrub_run_entrypoint() {
    _clear_overrides
    _setup_run_stubs
    do_scrub_run --entrypoint /bin/echo busybox:latest hi >/dev/null
    assert_contains "--entrypoint 應覆寫映像入口" '/rootfs /bin/echo hi' "$(cat "$T/chroot.calls")"
    : >"$T/chroot.calls"
    do_scrub_run --entrypoint /bin/echo busybox:latest >/dev/null
    assert_contains "覆寫入口且無 cmd 不應接映像 Cmd" '/rootfs /bin/echo' "$(cat "$T/chroot.calls")"
    assert_not_contains "覆寫入口且無 cmd 不應有 serve" "serve" "$(cat "$T/chroot.calls")"
}

test_scrub_run_env_option() {
    _clear_overrides
    _setup_run_stubs
    do_scrub_run -e FOO=bar busybox:latest true >/dev/null
    assert_contains "-e 應傳入容器環境" "FOO=bar" "$(cat "$T/env.calls")"
    assert_contains "映像 ENV 應套用" "IMG=1" "$(cat "$T/env.calls")"
    assert_contains "使用者 cmd 應作為入口參數" '/rootfs /app/server --mode true' "$(cat "$T/chroot.calls")"
}

test_scrub_run_ignores_common_flags() {
    _clear_overrides
    _setup_run_stubs
    do_scrub_run -it --rm --network host -m 512m --cpus 1 --restart always busybox:latest true >/dev/null 2>&1
    assert_contains "常見旗標應被忽略不影響執行" '/rootfs /app/server --mode true' "$(cat "$T/chroot.calls")"
}

test_scrub_run_missing_image_fails() {
    _clear_overrides
    _setup_run_stubs
    local rc=0
    (do_scrub_run missing:1 true >/dev/null 2>&1) || rc=$?
    assert_eq " 映像不存在且無法 pull 應回傳非零" 1 "$rc"
}

test_scrub_run_volume_option() {
    _clear_overrides
    _setup_run_stubs
    mkdir -p "$T/hostvol"
    echo file >"$T/hostvol/file.txt"
    EXPECT_VOL=/data/file.txt do_scrub_run -v "$T/hostvol:/data" busybox:latest true >/dev/null
    unset EXPECT_VOL
    assert_contains "綁定卷應複製進 rootfs" "vol-ok" "$(cat "$T/chroot.calls")"
    do_scrub_run -v myvol:/data busybox:latest true >/dev/null
    assert_ok "具名卷應落在卷目錄" test -d "$T/vols/myvol"
}

test_scrub_run_workdir() {
    _clear_overrides
    _setup_run_stubs
    do_scrub_run -w /app busybox:latest true >/dev/null
    assert_contains "-w 應以 sh -c 切換工作目錄" 'cd "$0" >/dev/null 2>&1 || exit 1; exec "$@" /app /app/server --mode true' "$(cat "$T/chroot.calls")"
}

test_install_falls_back_when_systemd_dead() {
    _clear_overrides
    detect_distro() { echo ubuntu; }
    detect_init() { echo systemd; }
    install_docker_apt() { :; }
    install_docker_alpine() { :; }
    ensure_compose() { :; }
    install_self() { :; }
    systemctl() { return 0; }
    wait_daemon_ready() { return 1; }
    install_scrub_tools() { return 0; }
    install_mountless_tools() { return 0; }
    scrub_needed() { return 0; }
    proxy_start() { :; }
    provision_with_fallback() { touch "$T/provision.marker"; }
    inject_autostart() { :; }
    print_summary() { echo "$2" >"$T/method.txt"; }
    local fakebin="$T/fakebin-d"
    mkdir -p "$fakebin"
    printf '#!/bin/sh\nexit 0\n' >"$fakebin/dockerd"
    chmod +x "$fakebin/dockerd"
    PATH="$fakebin:$PATH" do_install >/dev/null 2>&1
    assert_file_exists "systemd 失敗應回退 provision" "$T/provision.marker"
    assert_contains "非 systemd 路徑應以 rc.local 自啟" "rc.local" "$(cat "$T/method.txt")"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    # shellcheck disable=SC2046
    for _t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do "$_t"; done
    summary "$(basename "$0")"
fi
