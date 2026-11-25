#include "../../Native/NativeStrings.h"

// Keep behavioral checks active in Release CI too.
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <iostream>
#include <string>

using namespace ledge::native::strings;

bool containsChinese(std::wstring_view text) {
    for (const auto character : text) {
        if (character >= L'\u4E00' && character <= L'\u9FFF') return true;
    }
    return false;
}

int main() {
    // Tray and indicator menu rows (D-14): every label exists in both languages and only the Chinese one is Chinese.
    for (int raw = 0; raw <= static_cast<int>(TrayLabel::unknownApp); ++raw) {
        const auto label = static_cast<TrayLabel>(raw);
        const std::wstring_view english = TrayText(label, Language::english);
        const std::wstring_view chinese = TrayText(label, Language::simplifiedChinese);
        assert(!english.empty() && !chinese.empty());
        assert(!containsChinese(english));
        assert(containsChinese(chinese));
    }
    assert(std::wstring_view(TrayText(TrayLabel::quit, Language::english)) == L"Quit Ledge");
    assert(ResolveLanguage(L"en", true, true) == Language::english);
    assert(ResolveLanguage(L"zh-Hans", true, false) == Language::simplifiedChinese);
    for (const auto language : {L"system", L"invalid", L""}) {
        assert(ResolveLanguage(language, true, true) == Language::simplifiedChinese);
        assert(ResolveLanguage(language, true, false) == Language::english);
    }
    // Before a successful config load, a stale/default choice is not authoritative.
    assert(ResolveLanguage(L"en", false, true) == Language::simplifiedChinese);
    assert(ResolveLanguage(L"zh-Hans", false, false) == Language::english);

    for (const auto dialog : {Dialog::alreadyRunning, Dialog::restoreFailed, Dialog::startupFailed}) {
        const auto english = DialogText(dialog, Language::english);
        const auto chinese = DialogText(dialog, Language::simplifiedChinese);
        assert(!std::wstring_view(english.title).empty() && !std::wstring_view(english.body).empty());
        assert(!std::wstring_view(chinese.title).empty() && !std::wstring_view(chinese.body).empty());
        assert(!containsChinese(english.title) && !containsChinese(english.body));
        assert(containsChinese(chinese.title) && containsChinese(chinese.body));
        assert(std::wstring_view(english.body) != chinese.body);
    }

    const std::wstring path = L"C:\\Users\\\u6D4B\u8BD5\\Ledge\\config.txt";
    const std::wstring rawDetail = L"GetLastError=5: \u62D2\u7EDD\u8BBF\u95EE";
    for (const auto language : {Language::english, Language::simplifiedChinese}) {
        const auto configDetail = UnreadableConfigDetail(language, path);
        assert(configDetail.find(path) != std::wstring::npos);
        assert(configDetail.find(L"UTF-8") != std::wstring::npos);
        assert(configDetail.find(L"version=1") != std::wstring::npos);
        const auto message = StartupFailureMessage(language, L"Initialize", rawDetail);
        assert(message.find(L"Initialize") != std::wstring::npos);
        assert(message.find(rawDetail) != std::wstring::npos);
        assert(message.find(L"PowerShell") != std::wstring::npos);
        const auto noDetail = StartupFailureMessage(language, L"Initialize", {});
        assert(noDetail.find(L"GetLastError") == std::wstring::npos);
    }
    assert(!containsChinese(DpiFailureDetail(Language::english)));
    assert(containsChinese(DpiFailureDetail(Language::simplifiedChinese)));
    assert(!containsChinese(UnreadableConfigDetail(Language::english, L"config.txt")));
    std::cout << "PASS: Native error-dialog language, startup fallback and raw diagnostics\n";
}
