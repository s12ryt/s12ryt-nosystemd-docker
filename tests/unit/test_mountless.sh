#!/bin/bash
# test_mountless.sh — 無掛載模式(mountless)單元測試
# mountless_needed / dsnd_pkg_install / install_mountless_tools + docker 包裝 /
# pull・images・rmi / 映像 config / rootfs 物化 / 執行期檔案 / run 接線 /
# provision 告知 / 摘要 / doctor / usage / main 分發 / install 接線
# shellcheck source=/dev/null
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/tests/lib.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/src/docker-nosystemd.sh"

T="$(t_tmpdir)"

# 恢復函數 override(重新 source 主腳本,定義冪等)
_clear_overrides() {
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/src/docker-nosystemd.sh"
}

_ml_unset_mode() {
    unset DSND_MOUNTLESS_ACTIVE DSND_INSTALL_MOUNTLESS DSND_MOUNTLESS_ROOT \
        DSND_UMOCI_BIN DSND_RESOLV_CONF DSND_SKOPEO_BIN
}

# 建一筆無掛載映像庫記錄(refs/<safe> + images/<safe>)
_ml_add_image() { # <root> <ref>
    local safe
    safe="$(_dsnd_img_safe "$(_dsnd_ref_norm "$2")")"
    mkdir -p "$1/images/$safe" "$1/refs"
    printf '%s\n' "$(_dsnd_ref_norm "$2")" > "$1/refs/$safe"
}

# 建最小但結構真實的 OCI layout:index.json → manifest blob → config blob(內容 = <config-blob-json>)。
# <manifest-annotations-json> 置於 manifest 的 config 之後,用來驗證「只取 config 的 digest」。
_ml_oci_layout() { # <imgdir> <config-blob-json> [<manifest-annotations-json>]
    local imgdir="$1" chex mhex
    mkdir -p "$imgdir/blobs/sha256"
    printf '%s\n' "$2" > "$imgdir/blobs/sha256/config.tmp"
    chex="$(sha256sum "$imgdir/blobs/sha256/config.tmp" | cut -d' ' -f1)"
    mv "$imgdir/blobs/sha256/config.tmp" "$imgdir/blobs/sha256/$chex"
    printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:%s","size":%s},"layers":[],"annotations":%s}\n' \
        "$chex" "$(wc -c < "$imgdir/blobs/sha256/$chex")" "${3:-{\}}" > "$imgdir/blobs/sha256/manifest.tmp"
    mhex="$(sha256sum "$imgdir/blobs/sha256/manifest.tmp" | cut -d' ' -f1)"
    mv "$imgdir/blobs/sha256/manifest.tmp" "$imgdir/blobs/sha256/$mhex"
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":%s,"annotations":{"org.opencontainers.image.ref.name":"img"}}]}\n' \
        "$mhex" "$(wc -c < "$imgdir/blobs/sha256/$mhex")" > "$imgdir/index.json"
}

# 假 skopeo/umoci 可執行檔
_ml_fake_tools() { # <dir>
    local t
    mkdir -p "$1"
    for t in skopeo umoci proot jq; do
        printf '#!/bin/sh\nexit 0\n' > "$1/$t"
        chmod +x "$1/$t"
    done
}

# ---------------------------------------------------------------
test_mountless_needed_matrix() {
    _clear_overrides
    unset DSND_USERNS_MODE
    probe_unshare_mount_ok() { return 0; }
    probe_unshare_userns_ok() { return 1; }
    assert_fails "mount ns 可用時不需要無掛載模式" mountless_needed
    probe_unshare_mount_ok() { return 1; }
    probe_unshare_userns_ok() { return 0; }
    assert_fails "userns 可用時走 userns 包裝,不需要無掛載模式" mountless_needed
    probe_unshare_userns_ok() { return 1; }
    assert_ok "mount ns 與 userns 皆不可用時需要無掛載模式" mountless_needed
    _clear_overrides
}

test_ref_norm() {
    _clear_overrides
    assert_eq "無 tag 應補 latest" "busybox:latest" "$(_dsnd_ref_norm busybox)"
    assert_eq "多層路徑無 tag 應補 latest" "ghcr.io/a/b:latest" "$(_dsnd_ref_norm ghcr.io/a/b)"
    assert_eq "帶埠 registry 不誤判為 tag" "reg:5000/x:latest" "$(_dsnd_ref_norm reg:5000/x)"
    assert_eq "已有 tag 不變" "busybox:1.36" "$(_dsnd_ref_norm busybox:1.36)"
    assert_eq "digest 引用不變" "repo@sha256:abc" "$(_dsnd_ref_norm repo@sha256:abc)"
    _clear_overrides
}

test_goarch() {
    _clear_overrides
    uname() { echo x86_64; }
    assert_eq "x86_64 → amd64" "amd64" "$(_dsnd_goarch)"
    uname() { echo aarch64; }
    assert_eq "aarch64 → arm64" "arm64" "$(_dsnd_goarch)"
    uname() { echo s390x; }
    assert_eq "其他架構原樣" "s390x" "$(_dsnd_goarch)"
    _clear_overrides
}

test_img_safe() {
    _clear_overrides
    assert_eq "/ 與 : 轉 _" "library_busybox_latest" "$(_dsnd_img_safe library/busybox:latest)"
    _clear_overrides
}

test_ml_imgdir_and_has() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-store"
    export DSND_MOUNTLESS_ROOT="$root"
    assert_eq "映像目錄 = ROOT/images/<safe>" "$root/images/busybox_latest" "$(dsnd_ml_imgdir busybox)"
    assert_fails "無 refs 記錄時視為沒有映像" _dsnd_ml_has busybox:latest
    _ml_add_image "$root" busybox
    assert_ok "refs 記錄存在即為有映像(補 tag 後命中)" _dsnd_ml_has busybox
    _ml_unset_mode
    _clear_overrides
}

test_pkg_install() {
    _clear_overrides
    local saved_path="$PATH"
    : > "$T/apt.calls"
    apt-get() { echo "apt-get $*" >> "$T/apt.calls"; }
    assert_ok "apt 系應以 apt-get 安裝" dsnd_pkg_install skopeo umoci
    assert_contains "安裝前應先 update" "update -qq" "$(cat "$T/apt.calls")"
    assert_contains "apt-get install 應帶全部包名" "install -y -qq skopeo umoci" "$(cat "$T/apt.calls")"
    mkdir -p "$T/apkbin"
    printf '#!/bin/sh\necho "apk $*" >> %s/apk.calls\n' "$T" > "$T/apkbin/apk"
    chmod +x "$T/apkbin/apk"
    ln -s "$(command -v bash)" "$T/apkbin/bash" # env 以新 PATH 找 bash
    : > "$T/apk.calls"
    assert_ok "apk 系應以 apk 安裝" env PATH="$T/apkbin" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; dsnd_pkg_install skopeo umoci'
    assert_contains "apk add 應帶全部包名" "add --quiet skopeo umoci" "$(cat "$T/apk.calls")"
    assert_fails "無套件管理器應回傳非零" env PATH="$T/apkbin" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; PATH=/nonexistent; dsnd_pkg_install skopeo'
    assert_fails "apt-get 失敗應回傳非零" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; apt-get() { return 100; }; dsnd_pkg_install skopeo'
    _clear_overrides
}

test_install_mountless_tools_forced_deploys() {
    _clear_overrides
    _ml_unset_mode
    local bindir="$T/ml-bin" fake="$T/ml-fakebin"
    mkdir -p "$bindir"
    : > "$T/pkg.calls"
    dsnd_pkg_install() { echo "pkg $*" >> "$T/pkg.calls"; _ml_fake_tools "$fake"; }
    _dsnd_docker_takeover() { _dsnd_write_mountless_wrapper "$1/docker" /usr/bin/docker "$1"; }  # 模擬接管:包裝寫進測試目錄
    _dsnd_takeover_verify() { return 0; }
    export DSND_INSTALL_MOUNTLESS=1 DSND_BIN_DIR="$bindir" PATH="$fake:$PATH"
    export DSND_SKOPEO_BIN="$fake/skopeo" DSND_UMOCI_BIN="$fake/umoci"
    install_mountless_tools >"$T/ml-install.out" 2>&1
    assert_contains "應安裝 skopeo 與 umoci" "skopeo umoci" "$(cat "$T/pkg.calls")"
    assert_file_exists "應部署 docker wrapper" "$bindir/docker"
    assert_ok "wrapper 應可執行" test -x "$bindir/docker"
    assert_contains "wrapper 應標記無掛載模式" "DSND-MODE: mountless" "$(cat "$bindir/docker")"
    assert_contains "wrapper 應把 docker 指令轉發 docker-nosystemd" 'exec "$DSND" "$@"' "$(cat "$bindir/docker")"
    assert_eq "部署成功應標記無掛載模式啟用" "1" "${DSND_MOUNTLESS_ACTIVE:-0}"
    _ml_unset_mode
    unset DSND_BIN_DIR
    _clear_overrides
}

test_install_mountless_tools_skips_when_not_needed() {
    _clear_overrides
    _ml_unset_mode
    local bindir="$T/ml-bin2"
    mkdir -p "$bindir"
    dsnd_pkg_install() { echo "pkg $*" >>"$T/pkg2.calls"; }
    mountless_needed() { return 1; }
    DSND_BIN_DIR="$bindir" install_mountless_tools >/dev/null 2>&1
    assert_fails "環境不需要且未強制時不部署 wrapper" test -e "$bindir/docker"
    assert_fails "環境不需要且未強制時不安裝套件" test -e "$T/pkg2.calls"
    assert_eq "未部署不應標記啟用" "0" "${DSND_MOUNTLESS_ACTIVE:-0}"
    _ml_unset_mode
    _clear_overrides
}

test_install_mountless_tools_deploys_when_needed() {
    _clear_overrides
    _ml_unset_mode
    local bindir="$T/ml-bin3" fake="$T/ml-fakebin3"
    mkdir -p "$bindir"
    : > "$T/pkg3.calls"
    dsnd_pkg_install() { echo "pkg $*" >>"$T/pkg3.calls"; _ml_fake_tools "$fake"; }
    mountless_needed() { return 0; }
    _dsnd_docker_takeover() { _dsnd_write_mountless_wrapper "$1/docker" /usr/bin/docker "$1"; }  # 不得動到宿主 CLI
    _dsnd_takeover_verify() { return 0; }
    DSND_BIN_DIR="$bindir" DSND_SKOPEO_BIN="$fake/skopeo" DSND_UMOCI_BIN="$fake/umoci" \
        install_mountless_tools >/dev/null 2>&1
    assert_file_exists "環境需要時應自動部署 wrapper" "$bindir/docker"
    assert_contains "環境需要時應安裝缺的工具" "skopeo umoci" "$(cat "$T/pkg3.calls")"
    assert_eq "環境需要時應標記啟用" "1" "${DSND_MOUNTLESS_ACTIVE:-0}"
    _ml_unset_mode
    _clear_overrides
}

test_docker_takeover_without_real_cli() {
    _clear_overrides
    local bindir="$T/ml-bin6" fake="$T/ml-fakebin6" out rc
    mkdir -p "$bindir" "$fake"
    local _t _p
    for _t in cat chmod mkdir mv rm head grep realpath; do
        _p="$(command -v "$_t" 2>/dev/null)" || continue
        ln -sf "$_p" "$fake/$_t"
    done
    out="$( export PATH="$fake" DSND_REAL_DOCKER_HOME="$T/ml-home6"; _dsnd_docker_takeover "$bindir" 2>&1 )" && rc=0 || rc=$?
    assert_eq "找不到真實 docker CLI 時仍應成功" "0" "$rc"
    assert_file_exists "找不到真實 CLI 也要部署包裝" "$bindir/docker"
    assert_contains "包裝應標記無掛載模式" "DSND-MODE: mountless" "$(cat "$bindir/docker" 2>/dev/null)"
    assert_contains "應說明只有相容層可用" "相容層" "$out"
    _clear_overrides
}

test_install_mountless_tools_no_reinstall() {
    _clear_overrides
    _ml_unset_mode
    local fake="$T/ml-fakebin4"
    _ml_fake_tools "$fake"
    : > "$T/pkg4.calls"
    dsnd_pkg_install() { echo "pkg $*" >>"$T/pkg4.calls"; }
    _dsnd_docker_takeover() { _dsnd_write_mountless_wrapper "$1/docker" /usr/bin/docker "$1"; }  # 模擬接管:包裝寫進測試目錄
    _dsnd_takeover_verify() { return 0; }
    PATH="$fake:$PATH" DSND_INSTALL_MOUNTLESS=1 DSND_BIN_DIR="$T/ml-bin4" DSND_SKOPEO_BIN="$fake/skopeo" \
        DSND_UMOCI_BIN="$fake/umoci" install_mountless_tools >/dev/null 2>&1
    assert_eq "工具已存在時不應重裝" "" "$(cat "$T/pkg4.calls")"
    _ml_unset_mode
    _clear_overrides
}

test_install_mountless_tools_install_fails() {
    _clear_overrides
    _ml_unset_mode
    dsnd_pkg_install() { return 0; } # 模擬:倉庫沒有包,裝完仍缺工具
    local out rc=0
    out="$(DSND_INSTALL_MOUNTLESS=1 DSND_BIN_DIR="$T/ml-bin5" DSND_SKOPEO_BIN=/nonexistent/skopeo \
        DSND_UMOCI_BIN=/nonexistent/umoci install_mountless_tools 2>&1)" || rc=$?
    assert_fails "工具裝不起來應回傳非零" test "$rc" -eq 0
    assert_fails "工具缺貨時不部署 wrapper" test -e "$T/ml-bin5/docker"
    assert_contains "工具缺貨應有警告" "umoci" "$out"
    assert_eq "未部署成功不應標記啟用" "0" "${DSND_MOUNTLESS_ACTIVE:-0}"
    _ml_unset_mode
    _clear_overrides
}

# wrapper:pull/images/rmi/run/ps 轉發 docker-nosystemd;其餘透傳真 docker;
# skopeo/umoci 不在 PATH 時 pull 透傳(guard)
test_mountless_wrapper_intercepts() {
    _clear_overrides
    _ml_unset_mode
    local W="$T/ml-wrap" saved_path="$PATH" calls fake
    fake="$W/fakebin"
    _ml_fake_tools "$fake"
    mkdir -p "$W/dsndbin"
    printf '#!/bin/bash\necho "dsnd $*" >> %s/dsnd.calls\n' "$W" >"$W/dsndbin/docker-nosystemd"
    chmod +x "$W/dsndbin/docker-nosystemd"
    printf '#!/bin/bash\necho "real $*" >> %s/real.calls\n' "$W" >"$W/real-docker"
    chmod +x "$W/real-docker"
    dsnd_pkg_install() { return 0; }
    _dsnd_docker_takeover() { _dsnd_write_mountless_wrapper "$1/docker" /usr/bin/docker "$1"; }  # 模擬接管:包裝寫進測試目錄
    _dsnd_takeover_verify() { return 0; }
    PATH="$fake:$PATH" DSND_INSTALL_MOUNTLESS=1 DSND_BIN_DIR="$W/bin" DSND_SKOPEO_BIN="$fake/skopeo" \
        DSND_UMOCI_BIN="$fake/umoci" install_mountless_tools >/dev/null 2>&1
    # 部署後以運行時變量導向 stub(wrapper 運行時讀這些變量)
    export PATH="$fake:$PATH"
    export DSND_BIN_DIR="$W/dsndbin" DSND_REAL_DOCKER="$W/real-docker"
    "$W/bin/docker" pull busybox >/dev/null 2>&1 || true
    "$W/bin/docker" images >/dev/null 2>&1 || true
    "$W/bin/docker" rmi busybox >/dev/null 2>&1 || true
    "$W/bin/docker" run --rm -e A=b busybox:latest true >/dev/null 2>&1 || true
    "$W/bin/docker" ps >/dev/null 2>&1 || true
    "$W/bin/docker" version >/dev/null 2>&1 || true
    calls="$(cat "$W/dsnd.calls" 2>/dev/null)"
    assert_contains "pull 應轉發 docker-nosystemd pull" "pull busybox" "$calls"
    assert_contains "images 應轉發" "dsnd images" "$calls"
    assert_contains "rmi 應轉發" "rmi busybox" "$calls"
    assert_contains "run 應原樣轉發(含選項)" "run --rm -e A=b busybox:latest true" "$calls"
    assert_contains "ps 應轉發" "dsnd ps" "$calls"
    assert_contains "非攔截命令應透傳真 docker" "real version" "$(cat "$W/real.calls" 2>/dev/null)"
    : >"$W/real.calls"
    "$W/bin/docker" -H tcp://x ps >/dev/null 2>&1 || true
    assert_contains "全域選項應透傳真 docker" "real -H tcp://x ps" "$(<"$W/real.calls")"
    export PATH="$saved_path"
    _ml_unset_mode
    unset DSND_BIN_DIR DSND_REAL_DOCKER
    _clear_overrides
}

test_ml_pull() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-pull"
    : >"$T/skopeo.calls"
    umoci() { return 0; }
    skopeo() {
        echo "skopeo $*" >>"$T/skopeo.calls"
        local a dest=""
        for a in "$@"; do
            [[ "$a" == oci:* ]] && dest="${a#oci:}"
        done
        [[ -n "$dest" ]] && mkdir -p "${dest%:img}"
    }
    uname() { echo x86_64; }
    DSND_MOUNTLESS_ROOT="$root" dsnd_ml_pull busybox >/dev/null 2>&1
    assert_contains "應只拉本機平台(amd64)" "--override-arch amd64 --override-os linux" "$(cat "$T/skopeo.calls")"
    uname() { echo aarch64; }
    DSND_MOUNTLESS_ROOT="$root" dsnd_ml_pull alpine >/dev/null 2>&1
    assert_contains "arm 機器應拉 arm64" "--override-arch arm64" "$(cat "$T/skopeo.calls")"
    assert_contains "應從 docker:// 來源拉" "docker://busybox:latest" "$(cat "$T/skopeo.calls")"
    assert_contains "應存入 ROOT/images/<safe>.tmp 的 OCI 倉" "oci:$root/images/busybox_latest.tmp:img" "$(cat "$T/skopeo.calls")"
    assert_ok "下載後映像目錄應就位" test -d "$root/images/busybox_latest"
    assert_fails "下載後不應留 .tmp" test -e "$root/images/busybox_latest.tmp"
    assert_eq "應寫入 refs 記錄(正規化 ref)" "busybox:latest" "$(cat "$root/refs/busybox_latest" 2>/dev/null)"
    # 失敗:非零退出、不留 .tmp、不寫 refs、既有映像不受影響
    assert_fails "skopeo 失敗應非零退出" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; umoci() { return 0; }; skopeo() { return 1; }; DSND_QUIET=1 DSND_MOUNTLESS_ROOT="'"$root"'" dsnd_ml_pull bad:latest'
    assert_fails "失敗不應留下 .tmp" test -e "$root/images/bad_latest.tmp"
    assert_fails "失敗不應寫入 refs" test -e "$root/refs/bad_latest"
    assert_file_exists "失敗不應影響既有映像" "$root/refs/busybox_latest"
    local out
    out="$(bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; DSND_SKOPEO_BIN=/nonexistent/skopeo DSND_MOUNTLESS_ROOT="'"$root"'" dsnd_ml_pull busybox' 2>&1)"
    assert_contains "skopeo 不可用應提示重新 install" "install" "$out"
    _ml_unset_mode
    _clear_overrides
}

test_ml_images_and_rmi() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-list" out
    _ml_add_image "$root" busybox:latest
    _ml_add_image "$root" nginx:alpine
    echo x >"$root/images/nginx_alpine/blob"
    out="$(DSND_MOUNTLESS_ROOT="$root" dsnd_ml_images)"
    assert_contains "images 應有表頭" "REPOSITORY" "$out"
    assert_contains "images 應列出 busybox" "busybox" "$out"
    assert_contains "images 應列出 nginx" "nginx" "$out"
    assert_ok "空映像庫應正常返回" env DSND_MOUNTLESS_ROOT="$T/ml-empty" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; dsnd_ml_images'
    DSND_MOUNTLESS_ROOT="$root" dsnd_ml_rmi busybox >/dev/null 2>&1
    assert_fails "rmi 應刪除 refs 記錄" test -e "$root/refs/busybox_latest"
    assert_fails "rmi 應刪除映像目錄" test -e "$root/images/busybox_latest"
    assert_file_exists "rmi 不應影響其他映像" "$root/images/nginx_alpine/blob"
    assert_fails "rmi 不存在的映像應非零退出" bash -c 'source "'"$SCRIPT_DIR"'/src/docker-nosystemd.sh"; DSND_QUIET=1 DSND_MOUNTLESS_ROOT="'"$root"'" dsnd_ml_rmi no-such:latest'
    _ml_unset_mode
    _clear_overrides
}

test_json_field() {
    _clear_overrides
    assert_eq "陣列欄位應原樣取出" '["PATH=/x","A=1"]' "$(_dsnd_json_field '{"Env":["PATH=/x","A=1"],"Cmd":["sh"]}' Env)"
    assert_eq "null 應原樣" "null" "$(_dsnd_json_field '{"Entrypoint":null,"Cmd":["sh"]}' Entrypoint)"
    assert_eq "字串欄位應去引號" "/app" "$(_dsnd_json_field '{"WorkingDir":"/app"}' WorkingDir)"
    assert_eq "缺鍵應回 null" "null" "$(_dsnd_json_field '{"Cmd":["sh"]}' User)"
    assert_eq "空字串" "" "$(_dsnd_json_field '{"User":""}' User)"
    _clear_overrides
}

# JSON 可能是多行縮排(早期只餵單行 → 真機上 Entrypoint/Cmd/Env 全漏)
test_json_field_pretty_multiline() {
    _clear_overrides
    local cfg='{
    "Digest": "sha256:abc",
    "Labels": {
        "a": "x ] y"
    },
    "Env": [
        "PATH=/usr/local/sbin:/usr/local/bin",
        "JAVA_OPTS=-Da=b,c -Xmx1g \"q\""
    ],
    "Cmd": [
        "nginx",
        "-g",
        "daemon off;"
    ],
    "Entrypoint": null,
    "WorkingDir": "/app \"/srv\"",
    "User": null
}'
    local -a a=()
    mapfile -t a < <(_dsnd_json_arr_to_args "$(_dsnd_json_field "$cfg" Env)")
    assert_eq "多行縮排 Env 應逐元素解析(元素內逗號/轉義引號不拆開)" 'PATH=/usr/local/sbin:/usr/local/bin|JAVA_OPTS=-Da=b,c -Xmx1g "q"' "$(IFS='|'; echo "${a[*]}")"
    mapfile -t a < <(_dsnd_json_arr_to_args "$(_dsnd_json_field "$cfg" Cmd)")
    assert_eq "多行縮排 Cmd 應逐元素解析" 'nginx|-g|daemon off;' "$(IFS='|'; echo "${a[*]}")"
    assert_eq "null 欄位" "null" "$(_dsnd_json_field "$cfg" Entrypoint)"
    assert_eq "字串含轉義引號應解跳脫" '/app "/srv"' "$(_dsnd_json_field "$cfg" WorkingDir)"
    assert_eq "缺鍵應回 null" "null" "$(_dsnd_json_field "$cfg" Missing)"
    _clear_overrides
}
test_json_field_nested_object() {
    _clear_overrides
    local blob='{"architecture":"amd64","config":{"ExposedPorts":{"80/tcp":{}},"Env":["A=1"],"Cmd":["x","y ] z"],"WorkingDir":"/","Labels":{"maintainer":"a } b"}},"created":"2026","history":[{"created_by":"CMD [\"/bin/sh\"]"}],"os":"linux"}'
    local obj tabbed
    obj="$(_dsnd_json_field "$blob" config)"
    assert_eq "物件應取到配對的 }(含巢狀 {} 與字串內的 })" '{"ExposedPorts":{"80/tcp":{}},"Env":["A=1"],"Cmd":["x","y ] z"],"WorkingDir":"/","Labels":{"maintainer":"a } b"}}' "$obj"
    assert_eq "物件內的陣列(元素含 ])" '["x","y ] z"]' "$(_dsnd_json_field "$obj" Cmd)"
    assert_eq "字串值內的跳脫同名字串不應匹配" '["E=1"]' "$(_dsnd_json_field '{"a":"x \"Env\" y","Env":["E=1"]}' Env)"
    tabbed=$'{\n\t"Env": [\n\t\t"A=1"\n\t]\n}'
    assert_eq "TAB 縮排 + 換行的陣列應解析" "A=1" "$(_dsnd_json_arr_to_args "$(_dsnd_json_field "$tabbed" Env)")"
    _clear_overrides
}

# 真實 config blob 有兩種排版:skopeo 落地時多為 TAB 縮排多行、registry 原樣則多為單行壓縮;兩種都要能解析
test_load_image_config_oci_pretty_blob() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-cfg2" ep=() cmd=() env=() wd=""
    _ml_add_image "$root" nginx:alpine
    _ml_oci_layout "$root/images/nginx_alpine" "$(cat <<'JSON'
{
    "architecture": "amd64",
    "config": {
        "ExposedPorts": {
            "80/tcp": {}
        },
        "Env": [
            "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "NGINX_VERSION=1.31.10"
        ],
        "Entrypoint": [
            "/docker-entrypoint.sh"
        ],
        "Cmd": [
            "nginx",
            "-g",
            "daemon off;"
        ],
        "WorkingDir": "/",
        "Labels": {
            "maintainer": "NGINX Docker Maintainers \u003cdocker-maint@nginx.com\u003e"
        }
    },
    "created": "2026-11-23T20:09:45Z",
    "history": [
        {
            "created_by": "CMD [\"/bin/sh\"]",
            "empty_layer": true
        }
    ],
    "rootfs": {
        "type": "layers",
        "diff_ids": []
    },
    "os": "linux"
}
JSON
)"
    DSND_MOUNTLESS_ROOT="$root" _dsnd_load_image_config nginx:alpine ep cmd env wd
    assert_eq "Entrypoint 應解析(縮排多行 config blob)" "/docker-entrypoint.sh" "$(IFS='|'; echo "${ep[*]}")"
    assert_eq "Cmd 應解析" "nginx|-g|daemon off;" "$(IFS='|'; echo "${cmd[*]}")"
    assert_eq "Env 應解析" "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin|NGINX_VERSION=1.31.10" "$(IFS='|'; echo "${env[*]}")"
    assert_eq "WorkingDir 應解析" "/" "$wd"
    _ml_unset_mode
    _clear_overrides
}

test_load_image_config_mountless() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-cfg" ep=() cmd=() env=() wd=""
    _ml_add_image "$root" busybox:latest
    : >"$T/skopeo-insp.calls"
    skopeo() { echo "skopeo $*" >>"$T/skopeo-insp.calls"; return 0; }
    # 單行壓縮的 config blob(鍵按字母序);manifest 的 annotations 另含一個 sha256(在 config 之後,不可誤取)
    _ml_oci_layout "$root/images/busybox_latest" '{"architecture":"amd64","config":{"Env":["IMG_VAR=1","TERM=xterm"],"Entrypoint":["/ep","--base"],"Cmd":["serve"],"WorkingDir":"/app","User":""},"created":"2026-05-13T02:21:49Z","history":[{"created_by":"BusyBox 1.38.0"}],"os":"linux","rootfs":{"type":"layers","diff_ids":["sha256:6cd030ace585499136a675899c23aeddcf4ae8065a8d35f016a132bfdc3b4aed"]}}' '{"org.opencontainers.image.base.digest":"sha256:836c5af5a07dbff704e8ba7971d20dd55bc96d5748a03129f02bd4ce25836e0d"}'
    DSND_MOUNTLESS_ROOT="$root" _dsnd_load_image_config busybox ep cmd env wd
    assert_eq "不應用 skopeo inspect(其輸出不含 Cmd/Entrypoint)" "" "$(cat "$T/skopeo-insp.calls")"
    assert_eq "Entrypoint 應解析" "/ep|--base" "$(IFS='|'; echo "${ep[*]}")"
    assert_eq "Cmd 應解析" "serve" "$(IFS='|'; echo "${cmd[*]}")"
    assert_eq "Env 應解析" "IMG_VAR=1|TERM=xterm" "$(IFS='|'; echo "${env[*]}")"
    assert_eq "WorkingDir 應解析" "/app" "$wd"
    rm -rf "$root/images/busybox_latest"
    DSND_MOUNTLESS_ROOT="$root" _dsnd_load_image_config busybox ep cmd env wd
    assert_eq "layout 損毀 → 欄位皆空、不中斷" "" "$(IFS='|'; echo "${ep[*]}${cmd[*]}${env[*]}")"
    assert_eq "layout 損毀 → WORKDIR 空" "" "$wd"
    _ml_unset_mode
    _clear_overrides
}

test_load_image_config_docker() {
    _clear_overrides
    _ml_unset_mode
    local ep=() cmd=() env=() wd=""
    : >"$T/docker-cfg.calls"
    docker() {
        echo "docker $*" >>"$T/docker-cfg.calls"
        case "$*" in *.Config*) echo '{"Env":["E=1"],"Entrypoint":null,"Cmd":["cmd1","cmd2"],"WorkingDir":"/w"}' ;; esac
    }
    DSND_MOUNTLESS_ROOT="$T/ml-none" _dsnd_load_image_config busybox ep cmd env wd
    assert_contains "應以 docker image inspect 讀 Config" "image inspect --format {{json .Config}} busybox" "$(cat "$T/docker-cfg.calls")"
    assert_eq "Entrypoint null → 空" "" "$(IFS='|'; echo "${ep[*]}")"
    assert_eq "Cmd 應解析" "cmd1|cmd2" "$(IFS='|'; echo "${cmd[*]}")"
    assert_eq "Env 應解析" "E=1" "$(IFS='|'; echo "${env[*]}")"
    assert_eq "WorkingDir 應解析" "/w" "$wd"
    _ml_unset_mode
    _clear_overrides
}

test_materialize_mountless_uses_umoci() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-mat" bundle="$T/mat-bundle" out rc=0
    _ml_add_image "$root" busybox:latest
    : >"$T/umoci.calls"; : >"$T/docker.calls"
    umoci() {
        echo "umoci $*" >>"$T/umoci.calls"
        local b="${@: -1}"
        mkdir -p "$b/rootfs"
        echo ok >"$b/rootfs/file"
    }
    docker() { echo "docker $*" >>"$T/docker.calls"; return 0; }
    mkdir -p "$bundle/stale"
    out="$(DSND_MOUNTLESS_ROOT="$root" _dsnd_materialize busybox "$bundle")" || rc=$?
    assert_eq "物化應成功" 0 "$rc"
    assert_eq "應輸出 bundle/rootfs 路徑" "$bundle/rootfs" "$out"
    assert_ok "舊 bundle 內容應先清空" test ! -e "$bundle/stale"
    assert_file_exists "rootfs 應由 umoci 解出" "$bundle/rootfs/file"
    assert_contains "應呼叫 umoci unpack" "unpack --image $root/images/busybox_latest:img $bundle" "$(cat "$T/umoci.calls")"
    assert_eq "無掛載路線不應呼叫 docker" "" "$(cat "$T/docker.calls")"
    umoci() { return 1; }
    out="$(DSND_MOUNTLESS_ROOT="$root" _dsnd_materialize busybox "$bundle")" 2>/dev/null || rc=$?
    assert_fails "umoci 失敗應回傳非零" test "$rc" -eq 0
    assert_fails "umoci 失敗應清掉目錄" test -e "$bundle"
    _ml_unset_mode
    _clear_overrides
}

test_materialize_docker_export() {
    _clear_overrides
    _ml_unset_mode
    local dir="$T/mat-docker" out rc=0
    : >"$T/docker.calls"
    docker() {
        echo "docker $*" >>"$T/docker.calls"
        case "$1" in
            create) echo "fake-cid-123" ;;
            export)
                mkdir -p "$T/export-src"
                echo stub-content >"$T/export-src/stub.txt"
                tar -c -C "$T/export-src" stub.txt
                ;;
            *) return 0 ;;
        esac
    }
    out="$(DSND_MOUNTLESS_ROOT="$T/ml-none2" _dsnd_materialize busybox "$dir")" || rc=$?
    assert_eq "docker 路線物化應成功" 0 "$rc"
    assert_eq "應輸出解壓目錄" "$dir/rootfs" "$out"
    assert_file_exists "rootfs 應由 docker export 解出" "$dir/rootfs/stub.txt"
    assert_contains "應 create → export → rm" "export fake-cid-123" "$(cat "$T/docker.calls")"
    assert_contains "匯出後應刪除臨時容器" "rm fake-cid-123" "$(cat "$T/docker.calls")"
    _ml_unset_mode
    _clear_overrides
}

test_inject_runtime_files() {
    _clear_overrides
    _ml_unset_mode
    local rf="$T/rf"
    mkdir -p "$rf/etc"
    echo custom >"$rf/etc/hosts"
    printf 'nameserver 1.1.1.1\n' >"$T/resolv.conf"
    export DSND_RESOLV_CONF="$T/resolv.conf"
    assert_ok "注入執行期檔案應成功" _dsnd_inject_runtime_files "$rf"
    assert_eq "resolv.conf 應複製宿主(保 DNS)" "nameserver 1.1.1.1" "$(cat "$rf/etc/resolv.conf")"
    assert_eq "既有 hosts 不應覆蓋" "custom" "$(cat "$rf/etc/hosts")"
    assert_ok "應補 etc/mtab → /proc/mounts" test "$(readlink "$rf/etc/mtab")" = /proc/mounts
    assert_ok "應補 dev/pts" test -d "$rf/dev/pts"
    assert_ok "應補 dev/shm" test -d "$rf/dev/shm"
    # 設備節需要 CAP_MKNOD(CI 容器即使 root 也未必有):先實測 mknod 可用才斷言
    if mknod "$rf/dev/probe" c 1 3 2>/dev/null; then
        rm -f "$rf/dev/probe"
        assert_ok "應補基本設備節 /dev/null" test -e "$rf/dev/null"
    fi
    local rf2="$T/rf2"
    mkdir -p "$rf2/etc"
    _dsnd_inject_runtime_files "$rf2"
    assert_contains "缺 hosts 應補 localhost" "localhost" "$(cat "$rf2/etc/hosts")"
    assert_ok "缺 hostname 應補" test -s "$rf2/etc/hostname"
    rm -f "$rf2/etc/resolv.conf"
    export DSND_RESOLV_CONF="$T/no-resolv.conf"
    assert_ok "宿主無 resolv.conf 也不應炸" _dsnd_inject_runtime_files "$rf2"
    assert_fails "來源不存在就不該寫 resolv.conf" test -e "$rf2/etc/resolv.conf"
    _ml_unset_mode
    _clear_overrides
}

# 無掛載映像庫有映像 → umoci 解包 + 映像 ENV/ENTRYPOINT/CMD/WORKDIR + 用戶 -e/-w 覆蓋
test_scrub_run_mountless() {
    _clear_overrides
    _ml_unset_mode
    local root="$T/ml-run"
    _ml_add_image "$root" busybox:latest
    : >"$T/umoci.calls"; : >"$T/docker.calls"; : >"$T/chroot.calls"
    _ml_oci_layout "$root/images/busybox_latest" '{"config":{"Env":["IMG_VAR=1"],"Entrypoint":["/ep"],"Cmd":["serve"],"WorkingDir":"/app"}}'
    umoci() {
        echo "umoci $*" >>"$T/umoci.calls"
        local b="${@: -1}"
        mkdir -p "$b/rootfs"
    }
    docker() { echo "docker $*" >>"$T/docker.calls"; return 0; }
    env() { # 模擬 env -i NAME=VALUE… cmd:略過 -i 與 PATH/HOME,其餘匯出後執行(函數 stub 才看得到)
        while [[ $# -gt 0 ]]; do
            case "$1" in
                -i | PATH=* | HOME=*) shift ;;
                *=*) export "$1"; shift ;;
                *) break ;;
            esac
        done
        "$@"
    }
    chroot() { echo "chroot $* IMG_VAR=${IMG_VAR:-unset}" >>"$T/chroot.calls"; return 0; }
    export DSND_MOUNTLESS_ROOT="$root" DSND_CHROOT_ROOT="$T/chr" DSND_EXECUTOR=chroot
    local line bundle last
    do_scrub_run busybox:latest >/dev/null 2>&1
    line="$(head -n 1 "$T/umoci.calls")"
    bundle="${line##* }"
    assert_contains "應 umoci unpack 到本次執行專屬目錄(runs/)" "unpack --image $root/images/busybox_latest:img $T/chr/runs/" "$line"
    assert_contains "應以映像 ENTRYPOINT+CMD 執行" "chroot $bundle/rootfs /bin/sh -c" "$(cat "$T/chroot.calls")"
    assert_contains "未給 -w 應使用映像 WORKDIR" '/app /ep serve IMG_VAR=1' "$(cat "$T/chroot.calls")"
    do_scrub_run -w /srv -e IMG_VAR=over busybox:latest >/dev/null 2>&1
    assert_contains "用戶 -w/-e 應覆蓋映像設定" '/srv /ep serve IMG_VAR=over' "$(tail -n 1 "$T/chroot.calls")"
    assert_eq "無掛載路線不應呼叫 docker" "" "$(cat "$T/docker.calls")"
    do_scrub_run --rm busybox:latest >/dev/null 2>&1
    last="$(tail -n 1 "$T/umoci.calls")"
    assert_fails "--rm 應清掉整個 bundle" test -e "${last##* }"
    assert_fails "前台跑完即清(每次 run 獨立解包,不共用同映像目錄)" test -e "$bundle"
    unset DSND_CHROOT_ROOT IMG_VAR
    _ml_unset_mode
    _clear_overrides
}

test_provision_announces_mountless() {
    _clear_overrides
    local out rc=0
    write_daemon_config() { return 0; }
    do_stop() { return 0; }
    probe_unshare_mount_ok() { return 1; }
    probe_unshare_userns_ok() { return 1; }
    do_start() { return 0; }
    export DSND_CONF_FILE="$T/p-conf" DSND_PID_FILE="$T/p-pid" DSND_LOG_FILE="$T/p-log"
    export DSND_MOUNTLESS_ACTIVE=1
    out="$(provision_with_fallback 2>&1)" || rc=$?
    assert_eq "provision 應成功" 0 "$rc"
    assert_contains "無掛載模式啟用應告知" "無掛載模式已啟用" "$out"
    assert_contains "應講明任何存儲驅動皆失敗" "任何存儲驅動" "$out"
    assert_contains "應給宿主端解法" "--privileged" "$out"
    export DSND_MOUNTLESS_ACTIVE=0
    out="$(provision_with_fallback 2>&1)" || rc=$?
    assert_not_contains "未啟用不應宣稱已啟用" "無掛載模式已啟用" "$out"
    assert_contains "未啟用時應保留原警告關鍵字" "register layer" "$out"
    assert_contains "未啟用時也應講明任何存儲驅動" "任何存儲驅動" "$out"
    unset DSND_CONF_FILE DSND_PID_FILE DSND_LOG_FILE DSND_MOUNTLESS_ACTIVE
    _clear_overrides
}

test_print_summary_mountless_mode() {
    _clear_overrides
    is_running() { return 0; }
    docker() { echo "Docker version 27.0.0, build test"; }
    local out
    out="$(DSND_MOUNTLESS_ACTIVE=1 print_summary ubuntu rc.local 2>/dev/null)"
    assert_contains "無掛載模式應顯示執行模式欄" "執行模式" "$out"
    assert_contains "執行模式應標示無掛載" "無掛載" "$out"
    out="$(DSND_MOUNTLESS_ACTIVE=0 print_summary ubuntu rc.local 2>/dev/null)"
    assert_not_contains "未啟用時不顯示執行模式欄" "執行模式" "$out"
    _clear_overrides
}

test_doctor_reports_mountless_states() {
    _clear_overrides
    probe_userns_range_map_ok() { return 1; }
    mountless_needed() { return 0; }
    local out
    out="$(DSND_SKOPEO_BIN=/nonexistent/skopeo DSND_UMOCI_BIN=/nonexistent/umoci DSND_BIN_DIR="$T/ml-nobin" do_doctor 2>/dev/null)"
    assert_contains "需要卻未部署應提示重裝" "未部署(此環境 dockerd 無法註冊映像層" "$out"
    mkdir -p "$T/ml-hasbin"
    printf '#!/bin/sh\n' >"$T/ml-hasbin/docker"
    chmod +x "$T/ml-hasbin/docker"
    out="$(DSND_SKOPEO_BIN=/bin/true DSND_UMOCI_BIN=/bin/true DSND_BIN_DIR="$T/ml-hasbin" do_doctor 2>/dev/null)"
    assert_contains "工具與 wrapper 齊全應顯示已部署" "已部署(skopeo + umoci" "$out"
    mountless_needed() { return 1; }
    out="$(DSND_SKOPEO_BIN=/nonexistent/skopeo DSND_UMOCI_BIN=/nonexistent/umoci DSND_BIN_DIR="$T/ml-nobin" do_doctor 2>/dev/null)"
    assert_contains "一般環境應顯示不適用" "不適用(dockerd 可直接管理映像)" "$out"
    _clear_overrides
}

test_usage_lists_mountless_commands() {
    _clear_overrides
    local out
    out="$(usage)"
    assert_ok "usage 應列出 pull/images/rmi" bash -c '[[ "$1" == *pull* && "$1" == *images* && "$1" == *rmi* ]]' _ "$out"
    assert_contains "usage 應說明無掛載模式" "無掛載" "$out"
    assert_contains "usage 應列出 DSND_MOUNTLESS_ROOT" "DSND_MOUNTLESS_ROOT" "$out"
    _clear_overrides
}

test_main_dispatches_mountless_commands() {
    _clear_overrides
    : >"$T/main.calls"
    require_root() { return 0; }
    dsnd_docker() { echo "dsnd_docker $*" >>"$T/main.calls"; }
    main pull busybox:latest
    main images
    main rmi busybox:latest
    assert_contains "main 應分發 pull" "dsnd_docker pull busybox:latest" "$(cat "$T/main.calls")"
    assert_contains "main 應分發 images" "dsnd_docker images" "$(cat "$T/main.calls")"
    assert_contains "main 應分發 rmi" "dsnd_docker rmi busybox:latest" "$(cat "$T/main.calls")"
    _clear_overrides
}

# install 在需要無掛載模式的環境應自動部署(且不因部署失敗而中斷)
test_install_deploys_mountless_when_needed() {
    _clear_overrides
    local T2
    T2="$(t_tmpdir)"
    mkdir -p "$T2/ml-bin"
    printf '#!/bin/sh\nexit 0\n' >"$T2/ml-bin/dockerd"
    chmod +x "$T2/ml-bin/dockerd"
    detect_distro() { echo ubuntu; }
    detect_init() { echo none; }
    install_docker_apt() { return 0; }
    install_docker_alpine() { return 0; }
    ensure_compose() { return 0; }
    install_self() { return 0; }
    install_scrub_tools() { return 0; }
    scrub_needed() { return 1; }
    proxy_start() { return 0; }
    mountless_needed() { return 0; }
    install_mountless_tools() { touch "$T2/ml-deployed"; return 1; } # 回傳 1 也不該中斷 install
    provision_with_fallback() { touch "$T2/provisioned"; return 0; }
    inject_autostart() { return 0; }
    print_summary() { echo "$2" >"$T2/method"; return 0; }
    local saved_path="$PATH"
    export PATH="$T2/ml-bin:$PATH"
    export DSND_QUIET=1
    do_install >/dev/null 2>&1
    local rc=$?
    export PATH="$saved_path"
    unset DSND_QUIET
    assert_eq "mountless 部署失敗不應中斷 install" 0 "$rc"
    assert_file_exists "install 應呼叫 install_mountless_tools" "$T2/ml-deployed"
    assert_file_exists "install 應繼續 provision" "$T2/provisioned"
    assert_contains "摘要應走手動模式" "rc.local" "$(cat "$T2/method" 2>/dev/null)"
    _clear_overrides
}

# 模板代換:值裡的 & 必須原樣保留(bash 5.2 的 ${var//tok/val} 會把 & 當成符合字串)
test_tpl_fill_ampersand_is_literal() {
    _clear_overrides
    local out
    out="$(_dsnd_tpl_fill 'guard=@G@ extra=@E@.' @G@ 'a && b 2>&1' @E@ '')"
    assert_eq "值內 & 應原樣保留、空值代換為空" 'guard=a && b 2>&1 extra=.' "$out"
    out="$(_dsnd_tpl_fill 'x@A@y@A@z' @A@ '<v>')"
    assert_eq "同一佔位符多處應全代換" 'x<v>y<v>z' "$out"
}

# 映像自帶的懸空符號連結(如 Alpine 的 /etc/mtab -> /proc/mounts,chroot 內無 /proc)
# 屬「已存在」:不可覆蓋、不可報錯、不可透過連結寫入目標(真機:nginx:alpine 曾因此啟動失敗)
test_inject_runtime_files_keeps_dangling_links() {
    _clear_overrides
    _ml_unset_mode
    local rf="$T/rf-dangling" out rc=0
    mkdir -p "$rf/etc"
    ln -s /no-proc/mounts "$rf/etc/mtab"
    ln -s "$T/hosts.real" "$rf/etc/hosts"
    out="$(_dsnd_inject_runtime_files "$rf" 2>&1)" || rc=$?
    assert_eq "懸空符號連結不應觸發任何輸出(ln 報錯)" "" "$out"
    assert_eq "懸空符號連結不應導致失敗" 0 "$rc"
    assert_eq "映像自帶 mtab 連結應保留" /no-proc/mounts "$(readlink "$rf/etc/mtab")"
    assert_eq "映像自帶 hosts 連結應保留" "$T/hosts.real" "$(readlink "$rf/etc/hosts")"
    assert_fails "不可透過懸空連結寫入目標" test -e "$T/hosts.real"
    _ml_unset_mode
    _clear_overrides
}

# ── runner ──
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    # shellcheck disable=SC2046
    for _t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
        "$_t"
    done
    summary "test_mountless.sh"
fi
