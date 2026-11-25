#include "ThreadMessageLoader.h"

namespace ledge::taskbarhook::loader {

bool IsInstallMessage(const MSG& message) noexcept {
    return message.hwnd == nullptr && message.message == ipc::kInstallMessage &&
           message.wParam == 0 && message.lParam == 0;
}

} // namespace ledge::taskbarhook::loader
