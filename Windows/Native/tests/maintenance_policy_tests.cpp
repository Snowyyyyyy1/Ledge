#include "Maintenance.h"

#include <ledge/rescue_store.hpp>

#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>

namespace {

using ledge::native::maintenance::Reply;
using ledge::native::maintenance::RestoreSummary;
using ledge::native::maintenance::Status;

void Check(bool condition, const char* message) {
    if (!condition) {
        std::cerr << "FAIL: " << message << '\n';
        std::exit(EXIT_FAILURE);
    }
}

bool CanProceed(Reply reply, bool processExited, unsigned long processExitCode) {
    return ledge::native::maintenance::IsSafeReply(reply) && processExited &&
           processExitCode == EXIT_SUCCESS;
}

} // namespace

int main() {
    using namespace ledge::native::maintenance;

    const auto spaced = ParseCommandLine(
        L"\"C:\\Program Files\\Ledge\\LedgeNative.exe\" --maintenance");
    Check(spaced.valid && spaced.maintenance, "full executable path with spaces parses");

    const auto scoped = ParseCommandLine(
        L"\"C:\\Program Files\\Ledge\\LedgeNative.exe\" --maintenance "
        L"--maintenance-root \"C:\\Program Files\\Ledge\"");
    Check(scoped.valid && scoped.maintenance &&
              scoped.maintenanceRoot == L"C:\\Program Files\\Ledge",
          "installer-scoped maintenance parses");

    const auto normal = ParseCommandLine(
        L"\"C:\\Program Files\\Ledge\\LedgeNative.exe\" --settings");
    Check(normal.valid && !normal.maintenance && normal.settings && !normal.background,
          "exact settings token is parsed without background mode");
    const auto background = ParseCommandLine(
        L"\"C:\\Program Files\\Ledge\\Ledge.exe\" --background");
    Check(background.valid && !background.maintenance && !background.settings && background.background,
          "exact background token is parsed");
    const auto lookalike = ParseCommandLine(
        L"\"C:\\Program Files\\Ledge\\Ledge.exe\" --settings-extra");
    Check(lookalike.valid && !lookalike.settings && !lookalike.background,
          "settings lookalike is not treated as a flag");
    Check(!ParseCommandLine(
               L"\"C:\\Program Files\\Ledge\\LedgeNative.exe\" --maintenance --extra")
               .valid,
          "maintenance rejects extra flags");
    Check(!ParseCommandLine(
               L"\"C:\\Program Files\\Ledge\\LedgeNative.exe\" --maintenance "
               L"--maintenance-root").valid,
          "maintenance rejects missing root");

    Check(static_cast<LRESULT>(Reply::safe) != 0,
          "safe replies are nonzero protocol-tagged values");
    Check(!IsSafeReply(static_cast<Reply>(0)), "zero/default reply cannot authorize");
    Check(!IsSafeReply(static_cast<Reply>(0x7fffffff)),
          "unknown reply cannot authorize");
    Check(CanProceed(Reply::safe, true, EXIT_SUCCESS), "safe exact exit proceeds");
    Check(ReplyForSummary({Status::safe, true}) == Reply::unresolved,
          "pending cleanup conservatively blocks maintenance");
    Check(!CanProceed(Reply::safe, false, EXIT_SUCCESS), "timeout cannot proceed");
    Check(!CanProceed(Reply::unresolved, true, EXIT_SUCCESS),
          "unresolved cannot proceed");
    Check(!CanProceed(Reply::unknown, true, EXIT_SUCCESS), "unknown cannot proceed");
    Check(!CanProceed(Reply::unsupported, true, EXIT_SUCCESS),
          "unsupported old resident cannot proceed");
    Check(!CanProceed(static_cast<Reply>(0), true, EXIT_SUCCESS),
          "old handler zero result cannot proceed");
    Check(!CanProceed(Reply::safe, true, EXIT_FAILURE),
          "nonzero resident exit cannot proceed");

    const auto temp = std::filesystem::temp_directory_path() / (L"ledge-maintenance-policy-test-" + std::to_wstring(GetCurrentProcessId()));
    std::error_code error;
    Check(!std::filesystem::exists(temp), "test directory must be fresh");
    std::filesystem::create_directories(temp, error);
    Check(!error, "create test directory");

    const auto corruptPath = temp / L"corrupt.json";
    {
        std::ofstream file(corruptPath, std::ios::binary);
        file << "not rescue json";
    }
    ledge::core::RescueStore corruptStore(corruptPath);
    const auto corrupt = corruptStore.read();
    Check(corrupt.status == ledge::core::RescueReadStatus::corrupt &&
              corrupt.records.empty(),
          "corrupt read is typed unknown, not empty");
    Check(ReplyForSummary({Status::unknown, false}) == Reply::unknown,
          "unknown summary remains blocked");

    const auto largePath = temp / L"large.json";
    {
        std::ofstream file(largePath, std::ios::binary);
        file << std::string((1U << 20) + 1U, 'x');
    }
    ledge::core::RescueStore largeStore(largePath);
    Check(largeStore.read().status == ledge::core::RescueReadStatus::tooLarge,
          "too-large read remains typed unknown");

    ledge::core::RescueStore missingStore(temp / L"missing.json");
    Check(missingStore.read().status == ledge::core::RescueReadStatus::missing,
          "missing read is distinct from corruption");

    std::filesystem::remove_all(temp, error);
    std::cout << "maintenance policy tests passed\n";
    return EXIT_SUCCESS;
}
