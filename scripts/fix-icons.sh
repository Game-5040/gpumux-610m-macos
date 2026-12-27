#!/usr/bin/env bash
set -euo pipefail

SELF="$0"
ACTION="${1:-status}"
USER_NAME="${SUDO_USER:-$(id -un)}"

need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "需要 root 权限修改 sysctl 并清理系统图标缓存，请运行:"
    echo "  sudo bash $SELF ${ACTION}"
    exit 1
  fi
}

status() {
  echo "=== 610M 图标修复状态 ==="
  sysctl -n debug.rmb_vram_prof 2>/dev/null | sed -n '1,4p' || true
  local ucache
  ucache="$(find /private/var/folders -maxdepth 4 -name com.apple.iconservices -type d 2>/dev/null | head -n 1 || true)"
  echo "系统图标缓存: $(du -sh /Library/Caches/com.apple.iconservices.store 2>/dev/null | awk '{print $1}' || echo '无权限/不存在')"
  [ -n "${ucache}" ] && echo "用户图标缓存: $(du -sh "${ucache}" 2>/dev/null | awk '{print $1}') (${ucache})"
}

clear_caches_and_reload() {
  rm -rf /Library/Caches/com.apple.iconservices.store 2>/dev/null || true
  find /private/var/folders -maxdepth 4 -name "com.apple.iconservices" -type d -exec rm -rf {} + 2>/dev/null || true
  find /private/var/folders -maxdepth 4 -name "com.apple.iconservicesagent" -type d -exec rm -rf {} + 2>/dev/null || true
  find /private/var/folders -maxdepth 4 -name "com.apple.dock.iconcache" -type f -delete 2>/dev/null || true
  killall -9 iconservicesd iconservicesagent Spotlight Dock 2>/dev/null || true
  sleep 1
}

apply_mode() {
  local mode="$1" thresh="$2" label="$3"
  need_root
  sysctl -w "debug.rmb_gtt_spill=${mode}" "debug.rmb_gtt_thresh_mb=${thresh}" >/dev/null
  clear_caches_and_reload
  echo "=== 已应用 ${label} (mode=${mode} thresh=${thresh}MB) 并清空系统/用户/Dock 脏图标缓存 ==="
  sysctl -n debug.rmb_vram_prof | sed -n '1,4p'
  echo "现在请检查「应用程序」(Spotlight) 与 Dock 栏图标是否全部正常。"
}

case "${ACTION}" in
  status)   status ;;
  apply)    apply_mode 1 200 "0x40-Only 安全分流（仅 0x40 超 200MB 进 GART，0xC0 永不溢出防串图）" ;;
  mode1)    apply_mode 1 200 "0x40-Only 安全分流（仅 0x40 超 200MB 进 GART，0xC0 永不溢出防串图）" ;;
  rollback) apply_mode 0 240 "回滚至纯 VRAM (mode=0)" ;;
  *)        echo "用法: bash $SELF status | sudo bash $SELF [apply|rollback]"; exit 1 ;;
esac
