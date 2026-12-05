#!/bin/bash
# docker 原本指令相容層測試:--format 模板、run 選項解析、映像來源、容器/卷/compose 指令與總分派
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$SCRIPT_DIR/tests/lib.sh"
source "$SCRIPT_DIR/src/docker-nosystemd.sh"
T="$(t_tmpdir)"

_clear_overrides() { source "$SCRIPT_DIR/src/docker-nosystemd.sh"; }
_need_jq() { command -v jq >/dev/null 2>&1; }

_cp_setup() { # 共用環境:chroot 執行器、測試目錄、假工具與 docker 函數 stub
    export DSND_EXECUTOR=chroot DSND_CHROOT_ROOT="$T/cp-chr" DSND_MOUNTLESS_ROOT="$T/cp-ml" DSND_VOLUME_ROOT="$T/cp-vol"
    export DSND_SKOPEO_BIN="$T/no-skopeo" DSND_UMOCI_BIN="$T/no-umoci" DSND_MOUNTLESS_ACTIVE=0
    mkdir -p "$T/fs/data" "$T/fakebin"
    echo file >"$T/fs/data/file.txt"
    tar -cf "$T/fs.tar" -C "$T/fs" .
    export PATH="$T/fakebin:$PATH"
    cat >"$T/fakebin/docker" <<'EOF'
#!/bin/sh
echo "$*" >>"${DSND_FAKE_LOG:?}"
case "$*" in
    *"config --format json"*) exec printf '%s\n' "${DSND_COMPOSE_JSON:?}" ;;
esac
echo "real: $*"
EOF
    cat >"$T/fakebin/chroot" <<'EOF'
#!/bin/sh
case "$1" in --userspec=*) shift ;; esac
exec "$@"
EOF
    chmod +x "$T/fakebin/docker" "$T/fakebin/chroot"
    export DSND_FAKE_LOG="$T/real.calls"
    docker() {
        case "$*" in
            "image inspect --format "*)
                if [[ "$*" == *missing:* ]]; then return 1; fi
                echo '{"Entrypoint":null,"Cmd":["sh"],"Env":["PATH=/usr/bin:/bin"],"WorkingDir":"/"}' ;;
            create*) echo fake-cid-1 ;;
            export*) cat "$T/fs.tar" ;;
            *) return 0 ;;
        esac
    }
    env() { # 模擬 env -i NAME=VALUE… cmd:略過 -i 與 PATH/HOME,其餘匯出後執行
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -i | PATH=* | HOME=*) shift ;;
                *=*) export "$1"; shift ;;
                *) break ;;
            esac
        done
        "$@"
    }
    chroot() { echo "chroot $*" >>"$T/chroot.calls"; return 0; }
    : >"$T/chroot.calls"
    : >"$T/real.calls"
}

_cp_fake_chroot() { # 可執行的假 chroot:略過選項後執行命令(印 hello-log 供 logs 測試)
    printf '%s\n' '#!/bin/sh' 'echo hello-log' 'while [ $# -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done; shift' 'exec "$@"' >"$T/fakebin/chroot"
    chmod +x "$T/fakebin/chroot"
}

test_ago() {
    _clear_overrides
    local now
    now="$(date +%s)"
    assert_eq "ago: 5 秒" "5 seconds" "$(_dsnd_ago $((now - 5)))"
    assert_eq "ago: 約一分鐘" "About a minute" "$(_dsnd_ago $((now - 65)))"
    assert_eq "ago: 2 分鐘" "2 minutes" "$(_dsnd_ago $((now - 120)))"
    assert_eq "ago: 約一小時" "About an hour" "$(_dsnd_ago $((now - 3700)))"
}

test_compose_up_parses_services() {
    _clear_overrides
    _need_jq || return 0
    _cp_setup; _cp_fake_chroot
    # compose 正規化需由假 docker 回 JSON(預設 DSND_REAL_CLI=/bin/true 會輸出空)
    export DSND_REAL_CLI="$T/fakebin/docker"
    export DSND_COMPOSE_JSON='{"services":{"web":{"image":"busybox:latest","command":"httpd -f -p 8080","volumes":[{"type":"volume","source":"data","target":"/data","volume":{}}],"depends_on":["db"],"restart":"always"},"db":{"image":"busybox:latest","command":["sleep","100"]}},"volumes":{"data":{"name":"proj_data"}}}'
    dsnd_cmd_run() { echo "run $*" >>"$T/compose.calls"; }
    : >"$T/compose.calls"
    dsnd_compose -p proj -f "$T/proj/compose.yaml" up -d >/dev/null
    local calls
    calls="$(cat "$T/compose.calls")"
    assert_contains "compose: 容器名 <專案>-<服務>-1" "--name proj-web-1" "$calls"
    assert_contains "compose: 服務標籤" "com.docker.compose.service=web" "$calls"
    assert_contains "compose: 依賴服務也啟動" "--name proj-db-1" "$calls"
    assert_contains "compose: 卷對應到專案卷" "proj_data:/data" "$calls"
    assert_contains "compose: 命令" "httpd -f -p 8080" "$calls"
    assert_ok "compose: 依賴排序(db 先於 web)" bash -c 'd=$(grep -n "proj-db-1" "$1" | head -n1 | cut -d: -f1); w=$(grep -n "proj-web-1" "$1" | head -n1 | cut -d: -f1); [ "$d" -lt "$w" ]' _ "$T/compose.calls"
    assert_contains "compose: 以真實 compose 正規化設定" "compose -p proj" "$(cat "$T/real.calls")"
}

test_container_commands_real_process() {
    _clear_overrides
    _cp_setup; _cp_fake_chroot
    local id out
    id="$(dsnd_cmd_run -d --name c1 -e PATH="$T/fakebin:/usr/bin:/bin" --entrypoint sleep busybox:latest 30)"
    assert_ok "run -d 應回傳 64 hex ID" test "${#id}" -eq 64
    sleep 1
    out="$(dsnd_cmd_ps -a)"
    assert_contains "ps: docker 式表頭" "CONTAINER ID" "$out"
    assert_contains "ps: 容器名與運行狀態" "c1" "$out"
    assert_contains "ps: 狀態 Up" "Up" "$out"
    out="$(dsnd_cmd_ps -q)"
    assert_ok "ps -q 只印 ID" test "${#out}" -eq 64
    assert_not_contains "ps --filter 不符者不列出" "c1" "$(dsnd_cmd_ps -a --filter name=zzz)"
    assert_contains "ps --format 模板" "c1|Up" "$(dsnd_cmd_ps --format '{{.Names}}|{{.Status}}')"
    assert_contains "inspect: 含容器名" '"/c1"' "$(dsnd_cmd_inspect c1)"
    echo hello-log >>"$T/cp-chr/logs/c1.log"
    assert_contains "logs: 容器日誌" hello-log "$(dsnd_cmd_logs c1)"
    : >"$T/chroot.calls"
    dsnd_cmd_exec c1 echo hi
    assert_contains "exec: 以 chroot 執行指定命令" "echo hi" "$(cat "$T/chroot.calls")"
    dsnd_cmd_restart c1 >/dev/null
    sleep 1
    assert_contains "restart 後仍運行" "Up" "$(dsnd_cmd_ps -a)"
    dsnd_cmd_stop c1 >/dev/null
    assert_contains "stop 後 Exited" "Exited" "$(dsnd_cmd_ps -a)"
    assert_contains "start 重新啟動並印名稱" "c1" "$(dsnd_cmd_start c1)"
    dsnd_cmd_rm -f c1 >/dev/null
    assert_not_contains "rm 後不再列出" "c1" "$(dsnd_cmd_ps -a)"
}

test_cr_valid_name() {
    _clear_overrides
    assert_ok "單字元容器名應合法" _dsnd_cr_valid_name k
    assert_ok "一般容器名應合法" _dsnd_cr_valid_name uptime-kuma_1.0
    assert_fails "非法容器名應拒絕" _dsnd_cr_valid_name --bad
    assert_fails "含斜線容器名應拒絕" _dsnd_cr_valid_name a/b
}

test_stop_with_volume_syncs_back() {
    _clear_overrides
    _cp_setup
    _cp_fake_chroot
    rm -rf "$T/cp-ml/refs" # stale image refs from earlier tests would route run to umoci
    dsnd_cmd_run -d --name v1 -e PATH="$T/fakebin:/usr/bin:/bin" -v "$T/volsrc:/data" --entrypoint sleep busybox:latest 30 >/dev/null
    echo synced >"$T/cp-chr/runs/v1/rootfs/data/x.txt"
    out="$(dsnd_cmd_stop v1 2>&1)"
    rc=$?
    assert_eq "帶 -v 的容器 stop 應成功" 0 "$rc"
    assert_not_contains "stop 不應報 unbound" unbound "$out"
    assert_file_exists "停止後卷內容應回寫" "$T/volsrc/x.txt"
    dsnd_cmd_rm v1 >/dev/null 2>&1
}

test_cr_status_prefers_exit_file() {
    _clear_overrides
    _cp_setup
    mkdir -p "$T/cp-chr/containers/z1"
    sleep 30 &
    local p=$!
    M_PID="$p"
    : >"$T/cp-chr/containers/z1/exit"
    assert_eq "有退出記錄檔應判為 exited" exited "$(_dsnd_cr_status z1)"
    rm -f "$T/cp-chr/containers/z1/exit"
    assert_eq "進程存活且無退出記錄應為 running" running "$(_dsnd_cr_status z1)"
    kill "$p" 2>/dev/null
}

test_executor_pick_probes_chroot() {
    _clear_overrides
    _cp_setup
    export DSND_EXECUTOR=auto
    _dsnd_proot_ok() { return 0; }
    _dsnd_chroot_ok() { return 1; }
    assert_eq "proot 可用時應選 proot" proot "$(_dsnd_executor_pick)"
    _dsnd_proot_ok() { return 1; }
    _dsnd_chroot_ok() { return 0; }
    assert_eq "僅 chroot 可用時應選 chroot" chroot "$(_dsnd_executor_pick)"
    _dsnd_chroot_ok() { return 1; }
    assert_eq "chroot 與 proot 皆不可用應退回 direct" direct "$(_dsnd_executor_pick)"
    local out
    out="$( (dsnd_cmd_run --name np1 busybox:latest) 2>&1 )"
    assert_contains "執行器不可用時應提示安裝 proot" "proot" "$out"
    assert_not_contains "執行器不可用時不應仍以 chroot 執行" "以 chroot 執行" "$out"
    export DSND_EXECUTOR=chroot
    assert_eq "明確指定執行器應略過探測" chroot "$(_dsnd_executor_pick)"
}

test_no_executor_msg() {
    _clear_overrides
    _cp_setup
    rm -f "$T/fakebin/proot"
    assert_contains "未安裝 proot 應提示安裝指令" "apt-get install -y proot" "$( PATH="$T/fakebin"; _dsnd_no_executor_msg )"
    printf '%s\n' '#!/bin/sh' 'exit 1' >"$T/fakebin/proot"
    chmod +x "$T/fakebin/proot"
    assert_contains "proot 存在但不可用應提示 ptrace" ptrace "$( PATH="$T/fakebin"; _dsnd_no_executor_msg )"
    rm -f "$T/fakebin/proot"
}

test_proot_kill_on_exit_optional() {
    _clear_overrides
    _cp_setup
    local pb="$T/fakebin/proot" rc=0
    printf '%s\n' '#!/bin/sh' 'for a in "$@"; do if [ "$a" = --kill-on-exit ]; then echo "proot error: unknown option" >&2; exit 1; fi; done' 'exit 0' >"$pb"
    chmod +x "$pb"
    _dsnd_proot_ok || rc=$?
    assert_eq "舊版 proot(無 --kill-on-exit)仍應判為可用" 0 "$rc"
    export DSND_EXECUTOR=auto
    assert_eq "舊版 proot 時 auto 應選 proot" proot "$(_dsnd_executor_pick)"
    _dsnd_exec_prefix "$T/cp-chr/r" proot 0:0
    assert_not_contains "舊版 proot 不應帶 --kill-on-exit" --kill-on-exit "${EXEC_CMD[*]}"
    assert_contains "proot 前綴應含 rootfs" "-r $T/cp-chr/r" "${EXEC_CMD[*]}"
    printf '%s\n' '#!/bin/sh' 'exit 0' >"$pb"
    _dsnd_exec_prefix "$T/cp-chr/r" proot 0:0
    assert_contains "新版 proot 應帶 --kill-on-exit" --kill-on-exit "${EXEC_CMD[*]}"
    rm -f "$pb"
    export DSND_EXECUTOR=chroot
}

test_status_text_running_and_paused() {
    _clear_overrides
    _cp_setup
    M_CREATED_EPOCH=$(($(date +%s) - 5))
    local up
    up="$(_dsnd_status_text n1 running)"
    assert_contains "running 的 STATUS 欄應以 Up 開頭" "Up " "$up"
    assert_not_contains "STATUS 欄不得黏上狀態字串" "running" "$up"
    up="$(_dsnd_status_text n1 paused)"
    assert_contains "paused 應標記 (Paused)" "(Paused)" "$up"
    assert_not_contains "paused 不得殘留小寫狀態字串" "paused" "$up"
    assert_eq "created 應顯示 Created" Created "$(_dsnd_status_text n1 created)"
}

test_human_kb_robust() {
    _clear_overrides
    assert_eq "空字串參數應視為 0kB" "0kB" "$(_dsnd_human_kb "" 2>/dev/null)"
    assert_eq "無參數應視為 0kB" "0kB" "$(_dsnd_human_kb 2>/dev/null)"
    assert_eq "非數字應視為 0kB" "0kB" "$(_dsnd_human_kb abc 2>/dev/null)"
    assert_eq "1536kB 應為 1.5MB" "1.5MB" "$(_dsnd_human_kb 1536)"
    assert_not_contains "空字串不得出現算術錯誤" "syntax error" "$(_dsnd_human_kb "" 2>&1)"
}

test_chroot_ok_rejects_fake_root() {
    _clear_overrides
    _cp_setup
    local fake="$T/ch-bin" rc out
    unset -f chroot # _cp_setup 以 shell 函數覆寫 chroot,會蓋掉 PATH 上的探測 stub
    mkdir -p "$fake"
    cat >"$fake/chroot" <<'CHSTUB'
#!/bin/sh
[ "$1" = "/" ] && exit 0
echo "chroot: cannot chroot to '$1': Operation not permitted (os error 1)" >&2
exit 1
CHSTUB
    chmod +x "$fake/chroot"
    rc=0; ( export PATH="$fake:$PATH"; _dsnd_chroot_ok ) || rc=$?
    assert_eq "chroot / 假成功不得判為可用" 1 "$rc"
    out="$( export PATH="$fake:$PATH" DSND_EXECUTOR=auto; _dsnd_proot_ok() { return 1; }; _dsnd_executor_pick )"
    assert_eq "chroot 假成功且 proot 不可用時應退回 direct" direct "$out"
    cat >"$fake/chroot" <<'CHSTUB2'
#!/bin/sh
echo "chroot: failed to run command '/bin/true': No such file or directory" >&2
exit 127
CHSTUB2
    chmod +x "$fake/chroot"
    rc=0; ( export PATH="$fake:$PATH"; _dsnd_chroot_ok ) || rc=$?
    assert_eq "僅缺執行檔應視為 chroot 可用" 0 "$rc"
    _clear_overrides
}

test_direct_executor() {
    _clear_overrides
    _cp_setup
    local r="$T/dir-rfs" host="$T/dir-host" crdir="$T/dir-cr" libs out rc
    rm -rf "$r" "$host" "$crdir"
    mkdir -p "$r/lib64" "$r/usr/lib" "$r/app" "$host" "$crdir"
    : >"$r/lib64/ld-linux-x86-64.so.2"
    assert_eq "應找到 rootfs 內的動態載入器" "$r/lib64/ld-linux-x86-64.so.2" "$(_dsnd_direct_ld "$r")"
    rc=0; _dsnd_direct_ld "$T/dir-empty" >/dev/null 2>&1 || rc=$?
    assert_eq "沒有載入器應回報失敗" 1 "$rc"
    libs="$(_dsnd_direct_libpath "$r")"
    assert_contains "library-path 應含存在的 lib64" "$r/lib64" "$libs"
    assert_not_contains "library-path 不得含不存在的目錄" "$r/usr/lib64" "$libs"
    DSND_DIRECT_ROOT="$host" _dsnd_direct_link /app "$r/app" "$crdir"
    assert_eq "容器路徑應連到實體目標" "$r/app" "$(readlink "$host/app")"
    assert_contains "應記錄已建立的連結" "/app" "$(cat "$crdir/links")"
    DSND_DIRECT_ROOT="$host" _dsnd_direct_unlink "$crdir"
    rc=0; if [[ -L "$host/app" ]]; then rc=1; fi
    assert_eq "移除容器應清掉連結" 0 "$rc"
    RUN_WD=/app
    _dsnd_exec_prefix "$r" direct 0:0
    out="${EXEC_CMD[*]}"
    unset RUN_WD
    assert_contains "direct 應以 sh 包裝執行" "/bin/sh" "$out"
    assert_contains "direct 應帶 --library-path" "--library-path" "$out"
    assert_contains "direct 應帶 rootfs" "$r/lib64/ld-linux-x86-64.so.2" "$out"
    _clear_overrides
}

test_direct_static_image() {
    _clear_overrides
    _cp_setup
    local r="$T/dir-static" rc
    mkdir -p "$r/bin"
    RUN_WD=/
    rc=0; _dsnd_exec_prefix "$r" direct 0:0 || rc=$?
    assert_eq "靜態映像也要能組出 direct 命令" 0 "$rc"
    assert_eq "沒有載入器時載入器參數應為空" "" "${EXEC_CMD[6]}"
    assert_contains "靜態映像仍以 sh 包裝執行" "/bin/sh" "${EXEC_CMD[*]}"
    _clear_overrides
}

test_dsnd_docker_dispatch() {
    _clear_overrides
    _cp_setup; _cp_fake_chroot
    dsnd_cmd_pull() { echo "cmd_pull $*" >>"$T/disp.calls"; }
    dsnd_cmd_ps() { echo "cmd_ps${*:+ $*}" >>"$T/disp.calls"; }
    : >"$T/disp.calls"
    dsnd_docker pull a:latest
    dsnd_docker ps -a
    dsnd_docker container ls
    assert_eq "dsnd_docker 分派 pull" "cmd_pull a:latest" "$(sed -n 1p "$T/disp.calls")"
    assert_eq "dsnd_docker 分派 ps" "cmd_ps -a" "$(sed -n 2p "$T/disp.calls")"
    assert_eq "container ls 別名" "cmd_ps" "$(sed -n 3p "$T/disp.calls")"
    local out
    out="$(bash -c 'source "$1"; dsnd_docker version' _ "$SCRIPT_DIR/src/docker-nosystemd.sh" 2>/dev/null)"
    assert_contains "未管理的子命令透傳真實 docker" "real: version" "$out"
}

test_image_source() {
    _clear_overrides
    _cp_setup; _cp_fake_chroot
    docker() { return 1; }
    assert_eq "image_source: 皆無" none "$(_dsnd_image_source busybox:latest)"
    docker() { return 0; }
    assert_eq "image_source: dockerd 有映像" docker "$(_dsnd_image_source busybox:latest)"
    export DSND_MOUNTLESS_ACTIVE=1
    assert_eq "image_source: 接管後不看 dockerd" none "$(_dsnd_image_source busybox:latest)"
    mkdir -p "$T/cp-ml/refs"
    echo busybox:latest >"$T/cp-ml/refs/busybox_latest"
    assert_eq "image_source: 無掛載庫有映像" store "$(_dsnd_image_source busybox:latest)"
}

test_run_parse() {
    _clear_overrides
    _cp_setup; _cp_fake_chroot
    _dsnd_run_parse -itd --name web -e FOO=bar -eBAZ=qux -v /h:/d -v vol:/data -v /anon --mount type=bind,src=/a,dst=/b -w/app -u 1000:1000 --restart always --entrypoint /ep busybox:latest sh -c 'echo hi'
    assert_eq "parse: 映像" busybox:latest "$RUN_IMAGE"
    assert_eq "parse: -itd 叢集" "1 1 1" "$RUN_DETACH $RUN_INTERACTIVE $RUN_TTY"
    assert_eq "parse: 名稱" web "$RUN_NAME"
    assert_eq "parse: env(含黏寫)" "FOO=bar BAZ=qux" "${RUN_ENV[*]}"
    assert_eq "parse: 綁定與具名卷成對" "/h /d $T/cp-vol/vol /data" "${RUN_BINDS[0]} ${RUN_BINDS[1]} ${RUN_BINDS[2]} ${RUN_BINDS[3]}"
    assert_contains "parse: 匿名卷落在卷根目錄" "$T/cp-vol/" "${RUN_BINDS[4]}"
    assert_eq "parse: 匿名卷目標" /anon "${RUN_BINDS[5]}"
    assert_eq "parse: --mount bind" "/a /b" "${RUN_BINDS[6]} ${RUN_BINDS[7]}"
    assert_eq "parse: workdir 黏寫" /app "$RUN_WD"
    assert_eq "parse: user" 1000:1000 "$RUN_USER"
    assert_eq "parse: restart" always "$RUN_RESTART"
    assert_eq "parse: entrypoint" /ep "$RUN_ENTRYPOINT"
    assert_eq "parse: 命令" "sh -c echo hi" "${RUN_CMD[*]}"
    local rc=0
    bash -c 'source "$1"; _dsnd_run_parse --bogus x img' _ "$SCRIPT_DIR/src/docker-nosystemd.sh" 2>/dev/null || rc=$?
    assert_ok "parse: 未知選項應失敗" test "$rc" -ne 0
}

test_tpl_expr_and_fmt_output() {
    _clear_overrides
    _need_jq || return 0
    _cp_setup; _cp_fake_chroot
    local expr out
    expr="$(_dsnd_tpl_expr '{{.Names}}|{{.Status}}')"
    assert_contains "tpl: 欄位轉 jq 路徑" '.Names' "$expr"
    assert_contains "tpl: 字面文字保留為字串" '+"|"+' "$expr"
    assert_not_contains "tpl: 不殘留大括號" '}}' "$expr"
    out="$(_dsnd_fmt_output 'CONTAINER ID' '[{"Names":"c1","Status":"Up 2 minutes"},{"Names":"c2","Status":"Exited (0)"}]' '{{.Names}}|{{.Status}}')"
    assert_eq "format: 多欄輸出" "c1|Up 2 minutes|c2|Exited (0)" "${out//$'\n'/|}"
    out="$(_dsnd_fmt_output 'CONTAINER ID' '[{"Names":"c1"}]' '{{json .Names}}')"
    assert_eq "format: json 函式" '"c1"' "$out"
    out="$(_dsnd_fmt_output 'CONTAINER ID' '[{"Names":"c1","Status":"Up"}]' 'table {{.Names}}\t{{.Status}}')"
    assert_contains "format: table 輸出資料列" "c1" "$out"
    assert_contains "format: table 資料列含狀態" "Up" "$out"
}

test_volume_commands() {
    _clear_overrides
    _cp_setup; _cp_fake_chroot
    assert_eq "volume create 印名稱" myvol "$(dsnd_docker_volume create myvol)"
    assert_ok "volume 目錄已建立" test -d "$T/cp-vol/myvol"
    assert_contains "volume ls 表頭" "VOLUME NAME" "$(dsnd_docker_volume ls)"
    assert_contains "volume ls 列出" myvol "$(dsnd_docker_volume ls)"
    assert_contains "volume inspect JSON" '"Name":"myvol"' "$(dsnd_docker_volume inspect myvol)"
    assert_eq "volume rm 印名稱" myvol "$(dsnd_docker_volume rm myvol)"
    assert_ok "volume 目錄已刪" test ! -e "$T/cp-vol/myvol"
    local rc=0
    bash -c 'source "$1"; DSND_VOLUME_ROOT="$2" dsnd_docker_volume rm nope' _ "$SCRIPT_DIR/src/docker-nosystemd.sh" "$T/cp-vol" 2>/dev/null || rc=$?
    assert_ok "volume rm 不存在應失敗" test "$rc" -ne 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    # shellcheck disable=SC2046
    for _t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
        "$_t"
    done
    summary test_compat
fi
