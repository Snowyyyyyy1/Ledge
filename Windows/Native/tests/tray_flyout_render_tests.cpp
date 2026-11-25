// Renders the tray flyout view into memory DCs (no window, no interactive
// session) and writes BMPs for visual review. Asserts layout and hit-testing.
#include "../TrayFlyout.h"

#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

using namespace ledge::native;

namespace {
bool WriteBmp(const std::filesystem::path& path, HDC dc, HBITMAP bitmap, SIZE size) {
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = size.cx;
    info.bmiHeader.biHeight = -size.cy;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    std::vector<unsigned char> pixels(static_cast<std::size_t>(size.cx) * size.cy * 4);
    if (GetDIBits(dc, bitmap, 0, static_cast<UINT>(size.cy), pixels.data(), &info, DIB_RGB_COLORS) == 0) {
        return false;
    }
    BITMAPFILEHEADER file{};
    file.bfType = 0x4D42;
    file.bfOffBits = sizeof(file) + sizeof(info.bmiHeader);
    file.bfSize = file.bfOffBits + static_cast<DWORD>(pixels.size());
    std::ofstream out(path, std::ios::binary);
    out.write(reinterpret_cast<const char*>(&file), sizeof(file));
    out.write(reinterpret_cast<const char*>(&info.bmiHeader), sizeof(info.bmiHeader));
    out.write(reinterpret_cast<const char*>(pixels.data()), static_cast<std::streamsize>(pixels.size()));
    return out.good();
}

void Render(const TrayFlyoutModel& model, UINT dpi, bool dark, int hot,
            const std::filesystem::path& out) {
    HDC screen = GetDC(nullptr);
    TrayFlyoutView view;
    view.Layout(model, dpi, screen);
    const SIZE size = view.size();
    assert(size.cx > 0 && size.cy > 0);
    HDC memory = CreateCompatibleDC(screen);
    HBITMAP bitmap = CreateCompatibleBitmap(screen, size.cx, size.cy);
    const HGDIOBJ old = SelectObject(memory, bitmap);
    view.Paint(memory, dark, hot, false);
    // The corner pixel is the surface colour for the selected theme.
    const COLORREF corner = GetPixel(memory, 1, 1);
    assert(dark ? GetRValue(corner) < 80 : GetRValue(corner) > 200);
    SelectObject(memory, old);
    assert(WriteBmp(out, memory, bitmap, size));
    DeleteObject(bitmap);
    DeleteDC(memory);
    ReleaseDC(nullptr, screen);
}
} // namespace

int main(int argc, char** argv) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const std::filesystem::path dir = argc > 1 ? argv[1] : ".";

    HMENU more = CreatePopupMenu();
    AppendMenuW(more, MF_STRING, 1, L"Keep Open");
    TrayFlyoutModel model;
    model.headline = L"已收纳窗口 · 3";
    model.emptyTitle = L"没有收纳的窗口";
    model.emptyHint = L"把已启用应用的窗口拖到屏幕左右边缘，松手即收纳。";
    model.rows.push_back({L"微信", LoadIconW(nullptr, IDI_APPLICATION), L"叫回窗口", 101, more, false});
    model.rows.push_back({L"README.md - Visual Studio Code，一个很长很长的窗口标题用来测试截断",
                          nullptr, L"收起", 102, more, true});
    model.rows.push_back({L"文件资源管理器", LoadIconW(nullptr, IDI_INFORMATION), L"收起", 103,
                          nullptr, true});
    model.actions = {{L"全部放回", 201}, {L"收纳当前窗口 · 记事本", 202, false},
                     {L"设置…", 203}, {L"更新通道在此构建不可用", 0, false},
                     {L"退出 Ledge", 204, true, true}};

    HDC screen = GetDC(nullptr);
    TrayFlyoutView view;
    view.Layout(model, 96, screen);
    ReleaseDC(nullptr, screen);
    assert(view.hots().size() == model.rows.size() * 2 + model.actions.size());
    // The "more" button wins inside its row; the row elsewhere toggles.
    const auto& moreHot = view.hots()[1];
    const POINT inMore{(moreHot.rect.left + moreHot.rect.right) / 2,
                       (moreHot.rect.top + moreHot.rect.bottom) / 2};
    assert(view.HitTest(inMore) == 1);
    const POINT inRow{view.hots()[0].rect.left + 30, inMore.y};
    assert(view.HitTest(inRow) == 0);
    assert(!view.hots()[5].enabled);   // third row has no submenu
    assert(!view.hots()[7].enabled);   // disabled "stow current"
    assert(view.HitTest({-5, -5}) == -1);

    Render(model, 96, false, 2, dir / "tray-flyout-light-96.bmp");
    Render(model, 144, true, 3, dir / "tray-flyout-dark-144.bmp");
    TrayFlyoutModel empty = model;
    empty.headline = L"Ledge Windows";
    empty.detail = L"快捷键不可用";
    empty.rows.clear();
    empty.actions.erase(empty.actions.begin());
    Render(empty, 96, false, -1, dir / "tray-flyout-empty-light-96.bmp");
    Render(empty, 120, true, -1, dir / "tray-flyout-empty-dark-120.bmp");
    DestroyMenu(more);
    std::printf("PASS: tray flyout layout, hit-testing and offscreen render\n");
    return 0;
}
