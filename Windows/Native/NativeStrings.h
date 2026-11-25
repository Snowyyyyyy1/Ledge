#pragma once

#include <string>
#include <string_view>

namespace ledge::native::strings {

enum class Language { english, simplifiedChinese };
enum class Dialog { alreadyRunning, restoreFailed, startupFailed };

constexpr Language ResolveLanguage(std::wstring_view configured, bool configLoaded,
                                   bool systemChinese) noexcept {
    if (configLoaded && configured == L"en") return Language::english;
    if (configLoaded && configured == L"zh-Hans") return Language::simplifiedChinese;
    return systemChinese ? Language::simplifiedChinese : Language::english;
}

struct Text {
    const wchar_t* title;
    const wchar_t* body;
};

constexpr Text DialogText(Dialog dialog, Language language) noexcept {
    const bool chinese = language == Language::simplifiedChinese;
    switch (dialog) {
        case Dialog::alreadyRunning:
            return chinese
                ? Text{L"Ledge Windows - 已在运行",
                       L"Ledge Windows 已经在运行。\n请查看右下角通知区域中的 Ledge 图标。"}
                : Text{L"Ledge Windows - Already running",
                       L"Ledge Windows is already running.\nLook for the Ledge icon in the notification area."};
        case Dialog::restoreFailed:
            return chinese
                ? Text{L"Ledge Windows - 窗口恢复失败",
                       L"Ledge 退出时有窗口未能恢复到原位置。\n恢复记录已保留，请重新启动 Ledge 或查看日志。"}
                : Text{L"Ledge Windows - Window recovery failed",
                       L"Some windows could not be restored to their original positions when Ledge quit.\n"
                       L"Recovery records have been retained. Restart Ledge or check the logs."};
        case Dialog::startupFailed:
            return chinese
                ? Text{L"Ledge Windows - 启动失败", L"Ledge Windows 启动失败"}
                : Text{L"Ledge Windows - Startup failed", L"Ledge Windows could not start"};
    }
    return {L"Ledge Windows", L""};
}

// Tray and indicator context-menu rows (parity D-14). English wording matches the macOS
// status menu; the indicator rows have no macOS counterpart and follow the same vocabulary.
enum class TrayLabel {
    shortcutsUnavailable,
    stowedWindows,
    untitledWindow,
    collapseAndUnpin,
    collapse,
    callBack,
    keepOpen,
    putBackAndStop,
    putEverythingBack,
    stowCurrent,
    collapseCurrentAndUnpin,
    collapseCurrent,
    callBackCurrent,
    settings,
    checkForUpdates,
    updatesUnavailable,
    quit,
    shellIconWaiting,
    configRollbackIncomplete,
    windowsStillNotRestored,
    windowNotRestored,
    indicatorUnpin,
    indicatorCollapse,
    indicatorExpand,
    indicatorPutBack,
    noStowedWindows,
    emptyStowHint,
    takeOverWindow,
    noTakeoverCandidates,
    takeoverTargetChanged,
    takeoverFailed,
    elevatedWindowNotStowed,
    unknownApp,
};

constexpr const wchar_t* TrayText(TrayLabel label, Language language) noexcept {
    const bool chinese = language == Language::simplifiedChinese;
    switch (label) {
        case TrayLabel::shortcutsUnavailable: return chinese ? L"快捷键不可用" : L"Shortcuts unavailable";
        case TrayLabel::stowedWindows: return chinese ? L"已收纳窗口" : L"Stowed windows";
        case TrayLabel::untitledWindow: return chinese ? L"未命名窗口" : L"Untitled window";
        case TrayLabel::collapseAndUnpin: return chinese ? L"收起并取消固定" : L"Tuck Away and Unpin";
        case TrayLabel::collapse: return chinese ? L"收起" : L"Tuck Away";
        case TrayLabel::callBack: return chinese ? L"叫回窗口" : L"Call Window Back";
        case TrayLabel::keepOpen: return chinese ? L"固定展开" : L"Keep Open";
        case TrayLabel::putBackAndStop: return chinese ? L"放回并停止接管" : L"Put Back and Stop Managing";
        case TrayLabel::putEverythingBack: return chinese ? L"全部放回" : L"Put Everything Back";
        case TrayLabel::stowCurrent: return chinese ? L"收纳当前窗口" : L"Stow Current Window";
        case TrayLabel::collapseCurrentAndUnpin: return chinese ? L"收起当前窗口 · 取消固定" : L"Tuck Away Current Window · Unpin";
        case TrayLabel::collapseCurrent: return chinese ? L"收起当前窗口" : L"Tuck Away Current Window";
        case TrayLabel::callBackCurrent: return chinese ? L"叫回当前窗口" : L"Call Current Window Back";
        case TrayLabel::settings: return chinese ? L"设置…" : L"Settings…";
        case TrayLabel::checkForUpdates: return chinese ? L"检查并安装更新…" : L"Check for Updates…";
        case TrayLabel::updatesUnavailable: return chinese ? L"更新通道在此构建不可用" : L"Updates are not available in this build";
        case TrayLabel::quit: return chinese ? L"退出 Ledge" : L"Quit Ledge";
        case TrayLabel::shellIconWaiting: return chinese ? L"托盘图标等待 Windows Shell 恢复" : L"Tray icon is waiting for the Windows shell to recover";
        case TrayLabel::configRollbackIncomplete: return chinese ? L"配置回滚不完整，请查看日志" : L"Configuration rollback was incomplete; check the log";
        case TrayLabel::windowsStillNotRestored: return chinese ? L"仍有窗口未能放回" : L"Some windows still could not be put back";
        case TrayLabel::windowNotRestored: return chinese ? L"窗口未能放回" : L"A window could not be put back";
        case TrayLabel::indicatorUnpin: return chinese ? L"取消固定展开" : L"Unpin";
        case TrayLabel::indicatorCollapse: return chinese ? L"折叠" : L"Collapse";
        case TrayLabel::indicatorExpand: return chinese ? L"展开" : L"Expand";
        case TrayLabel::indicatorPutBack: return chinese ? L"放回原处" : L"Put Back";
        case TrayLabel::noStowedWindows: return chinese ? L"没有收纳的窗口" : L"No stowed windows";
        case TrayLabel::emptyStowHint:
            return chinese ? L"把已启用应用的窗口拖到屏幕左右边缘，松手即收纳。"
                           : L"Drag a window of an enabled app to the left or right screen edge and let go to stow it.";
        case TrayLabel::takeOverWindow: return chinese ? L"接管窗口" : L"Take Over a Window";
        case TrayLabel::noTakeoverCandidates:
            return chinese ? L"暂无可接管窗口（请先还原最小化窗口）"
                           : L"No windows to take over (restore minimized windows first)";
        case TrayLabel::takeoverTargetChanged: return chinese ? L"窗口已变化，请重新选择" : L"The window changed; choose again";
        case TrayLabel::takeoverFailed: return chinese ? L"窗口未能接管，请重试" : L"The window could not be taken over; try again";
        case TrayLabel::elevatedWindowNotStowed:
            return chinese ? L"无法收纳以管理员身份运行的窗口" : L"Windows running as administrator can't be stowed";
        case TrayLabel::unknownApp: return chinese ? L"应用" : L"App";
    }
    return L"";
}

constexpr const wchar_t* DpiFailureDetail(Language language) noexcept {
    return language == Language::simplifiedChinese
        ? L"检测到该程序被设置了固定 DPI 缩放（兼容性 → 更改高 DPI 设置），请取消该设置后重试。"
        : L"A fixed DPI scaling override is enabled for this program. "
          L"Disable it under Compatibility > Change high DPI settings, then try again.";
}

inline std::wstring UnreadableConfigDetail(Language language, std::wstring_view path) {
    std::wstring detail = language == Language::simplifiedChinese
        ? L"配置文件无法解析：" : L"The configuration file could not be parsed: ";
    detail.append(path);
    detail += language == Language::simplifiedChinese
        ? L"\n请把它修成 UTF-8 的 version=1 配置，或删除该文件后重新启动。"
        : L"\nRepair it as a UTF-8 version=1 configuration, or remove the file and restart.";
    return detail;
}

inline std::wstring StartupFailureMessage(Language language, std::wstring_view stage,
                                          std::wstring_view detail) {
    std::wstring message = DialogText(Dialog::startupFailed, language).body;
    if (!stage.empty()) {
        message += L" (";
        message.append(stage);
        message += L")";
    }
    message += L".";
    if (!detail.empty()) {
        message += L"\n";
        message.append(detail);
    }
    message += language == Language::simplifiedChinese
        ? L"\n请从 PowerShell 启动程序以查看诊断信息。"
        : L"\nStart the program from PowerShell to view diagnostic information.";
    return message;
}

} // namespace ledge::native::strings
