#!/usr/bin/env bash
# test_disk_space.sh — 安裝前磁碟空間預檢(ensure_free_space)測試
# 背景:真機 insta-warm-4a1dfd-798(Debian 12 bookworm)root fs 滿,
# apt-get install 半殘炸開(docker.io 解包 No space left on device),
# 留下 20 個 not fully installed 的 dpkg 中間態。安裝前必須預檢:
# 不足 → apt-get clean 自救 → 複查仍不足 → die 帶清理指引。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/src/docker-nosystemd.sh"

T="$(t_tmpdir)"

# 共用 fakebin:
#   df       — 讀 $T/df_mb 回報「可用 MB」(對任何路徑參數同一答案)
#   apt-get  — 記錄調用到 $T/aptget.calls;clean 時(僅 grow=1)改寫 df_mb=800 模擬清出空間
# 參數:$1=初始可用 MB(默認 300,低於閾值 500),$2=clean 是否騰出空間(1/0)
_setup_space_fakes() {
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/src/docker-nosystemd.sh"   # 清理其他測試的函數 override
  mkdir -p "$T/fakebin"
  printf '%s\n' "${1:-300}" > "$T/df_mb"
  cat > "$T/fakebin/df" <<EOF
#!/bin/sh
echo "Filesystem 1M-blocks Used Available Use% Mounted"
echo "fakefs 10000 9000 \$(cat "$T/df_mb") 10% /"
EOF
  cat > "$T/fakebin/apt-get" <<EOF
#!/bin/sh
echo "\$*" >> "$T/aptget.calls"
if [ "\$1" = "clean" ] && [ "${2:-0}" = "1" ]; then echo 800 > "$T/df_mb"; fi
exit 0
EOF
  chmod +x "$T/fakebin/df" "$T/fakebin/apt-get"
  : > "$T/aptget.calls"
  PATH="$T/fakebin:$PATH"
  DSND_CONF_FILE="$T/daemon.json"
  DSND_PID_FILE="$T/dsnd.pid"
  # WSL/CI 環境可能已裝 dockerd:強制走安裝路徑以覆蓋空間檢查
  DSND_FORCE_INSTALL=1
}

test_install_apt_dies_when_space_low_after_clean() {
  _setup_space_fakes 300 0
  setup_docker_apt_repo() { return 0; }
  local rc=0 out
  out="$(install_docker_apt debian 2>&1)" || rc=$?
  assert_eq "空間不足且 clean 無效應以 1 退出" "1" "$rc"
  assert_contains "應提示空間不足" "空間不足" "$out"
  assert_contains "應建議 autoremove" "autoremove" "$out"
  assert_contains "應建議 dpkg 修復中斷安裝" "dpkg" "$out"
}

test_install_apt_cleans_then_proceeds() {
  _setup_space_fakes 300 1
  setup_docker_apt_repo() { return 0; }
  local rc=0 out
  out="$(install_docker_apt debian 2>&1)" || rc=$?
  assert_eq "clean 騰出空間後應繼續安裝成功" "0" "$rc"
  assert_contains "應先執行 clean 自救" "clean" "$(cat "$T/aptget.calls")"
  assert_contains "應繼續執行 install" "install" "$(cat "$T/aptget.calls")"
}

test_install_apt_no_clean_when_space_ok() {
  _setup_space_fakes 2000 0
  setup_docker_apt_repo() { return 0; }
  local rc=0
  install_docker_apt debian >/dev/null 2>&1 || rc=$?
  assert_eq "空間足夠應直接安裝成功" "0" "$rc"
  assert_not_contains "空間足夠不應觸發 clean" "clean" "$(cat "$T/aptget.calls")"
  assert_contains "應正常執行 install" "install" "$(cat "$T/aptget.calls")"
}

test_install_alpine_dies_when_space_low() {
  _setup_space_fakes 300 0
  apk() { echo "apk $*" >> "$T/aptget.calls"; return 0; }
  local rc=0 out
  out="$(install_docker_alpine 2>&1)" || rc=$?
  assert_eq "alpine 空間不足應以 1 退出" "1" "$rc"
  assert_contains "應提示空間不足" "空間不足" "$out"
  assert_not_contains "空間不足不應執行 apk add" "add" "$(cat "$T/aptget.calls")"
}

test_install_apt_skip_flag_bypasses_check() {
  _setup_space_fakes 300 0
  DSND_SKIP_SPACE_CHECK=1
  setup_docker_apt_repo() { return 0; }
  local rc=0
  install_docker_apt debian >/dev/null 2>&1 || rc=$?
  assert_eq "SKIP 旗標應跳過檢查直接安裝" "0" "$rc"
  unset DSND_SKIP_SPACE_CHECK
}

test_install_apt_lower_threshold_env() {
  _setup_space_fakes 450 0
  DSND_MIN_FREE_MB=400
  setup_docker_apt_repo() { return 0; }
  local rc=0
  install_docker_apt debian >/dev/null 2>&1 || rc=$?
  assert_eq "DSND_MIN_FREE_MB 下調閾值後應通過" "0" "$rc"
  assert_not_contains "閾值下調後不應觸發 clean" "clean" "$(cat "$T/aptget.calls")"
  unset DSND_MIN_FREE_MB
}
