#!/bin/zsh
set -uo pipefail
cd "$(dirname "$0")"
readonly dev_executable="$PWD/build/Build/Products/Debug/Ledge.app/Contents/MacOS/Ledge"
readonly dev_bundle_id="com.snowyy.ledge.debug"

if [[ ! -x "$dev_executable" ]]; then
    print "开发构建未找到,无需停止: $dev_executable"
    exit 0
fi

dev_pids() {
    ps -axo pid=,command= | awk -v target="$dev_executable" '$2 == target { print $1 }'
}

kill_dev_instances() {
    local signal="$1"
    local pid
    while read -r pid; do
        [[ -n "$pid" ]] || continue
        kill "-$signal" "$pid" 2>/dev/null || true
    done < <(dev_pids)
}

# 先走 NSApplication.terminate,让 applicationShouldTerminate 执行异步窗口恢复。
# Debug bundle id 与正式版分开,不会误退出 /Applications/Ledge.app。
osascript -e "tell application id \"$dev_bundle_id\" to quit" >/dev/null 2>&1 || true
for _ in {1..50}; do
    if [[ -z "$(dev_pids)" ]]; then
        echo "Ledge stopped."
        exit 0
    fi
    sleep 0.1
done

# 强制路径必须显式打开。默认不跳过窗口恢复协议,避免把一个可能仍在恢复
# 或等待用户确认的实例直接杀掉。
if [[ "${LEDGE_FORCE_STOP:-0}" == "1" ]]; then
    print -u2 "正常退出未完成,按 LEDGE_FORCE_STOP=1 强制停止开发构建。"
    kill_dev_instances TERM
    for _ in {1..20}; do
        if [[ -z "$(dev_pids)" ]]; then
            echo "Ledge stopped."
            exit 0
        fi
        sleep 0.1
    done
fi

print -u2 "开发构建未完成正常退出,未强制终止: $dev_executable"
exit 1
