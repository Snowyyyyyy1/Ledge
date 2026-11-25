import AppKit

#if DEBUG
// DEBUG 构建把 stdout/stderr 重定向到日志文件(行缓冲),`open` 启动也能保留全部诊断输出
let ledgeDebugLogURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs", isDirectory: true)
let ledgeDebugLogFileURL = ledgeDebugLogURL.appendingPathComponent("com.snowyy.ledge.log")
try? FileManager.default.createDirectory(
    at: ledgeDebugLogURL,
    withIntermediateDirectories: true,
    attributes: [.posixPermissions: NSNumber(value: 0o700)]
)
if !FileManager.default.fileExists(atPath: ledgeDebugLogFileURL.path) {
    FileManager.default.createFile(
        atPath: ledgeDebugLogFileURL.path,
        contents: nil,
        attributes: [.posixPermissions: NSNumber(value: 0o600)]
    )
}
try? FileManager.default.setAttributes(
    [.posixPermissions: NSNumber(value: 0o700)],
    ofItemAtPath: ledgeDebugLogURL.path
)
try? FileManager.default.setAttributes(
    [.posixPermissions: NSNumber(value: 0o600)],
    ofItemAtPath: ledgeDebugLogFileURL.path
)
let ledgeLogPath = ledgeDebugLogFileURL.path
freopen(ledgeLogPath, "a", stdout)
freopen(ledgeLogPath, "a", stderr)
setvbuf(stdout, nil, _IOLBF, 0)
setvbuf(stderr, nil, _IOLBF, 0)
AppLog.info("=== Ledge DEBUG 启动 \(Date()) ===")
// 诊断探针:设了 LEDGE_EUI_PROBE 就只跑那一件事然后退出。
// 放在 NSApplication 之前 —— 它不该取实例锁、不该接管窗口、不该建菜单栏项。
EUIProbe.runIfRequested()
#endif

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
