#include "ledge/foreground_target.hpp"

#include <cstdlib>
#include <iostream>

int main() {
    using ledge::core::ForegroundTarget;
    using ledge::core::ForegroundTargetCache;
    unsigned checks = 0;
    unsigned failures = 0;
    const auto check = [&](bool passed, const char* description) {
        ++checks;
        if (!passed) {
            ++failures;
            std::cerr << "FAIL: " << description << '\n';
        }
    };

    ForegroundTargetCache cache;
    const ForegroundTarget original{100, 200, 300, 0};
    check(!cache.Target().has_value(), "startup has no invented target");
    check(!cache.Matches(std::nullopt), "two missing identities must not match");
    cache.Remember(original);
    check(cache.Matches(original), "a usable foreground is remembered");
    cache.Remember(std::nullopt);
    check(cache.Matches(original), "shell/own window or failed query preserves last usable target");

    cache.Remember(original);
    check(!cache.Matches(std::nullopt), "a destroyed or currently unusable target cannot be used");
    check(!cache.Matches(ForegroundTarget{101, 200, 300, 0}), "a different HWND cannot match");
    check(!cache.Matches(ForegroundTarget{100, 201, 300, 0}), "a different PID cannot match");
    check(!cache.Matches(ForegroundTarget{100, 200, 301, 0}), "PID reuse cannot match");
    check(!cache.Matches(ForegroundTarget{100, 200, 300, 1}), "same-process HWND reuse cannot match");
    cache.ForgetDestroyed(101);
    check(cache.Matches(original), "unrelated destruction preserves the target");
    cache.ForgetDestroyed(100);
    check(!cache.Target().has_value(), "destroy callback invalidates before queued cleanup");
    cache.Remember(std::nullopt);
    check(!cache.Target().has_value(), "shell activation cannot revive a destroyed target");

    const ForegroundTarget replacement{100, 200, 300, 1};
    cache.Remember(replacement);
    const auto menuSnapshot = cache;
    check(cache.Matches(replacement), "fresh activation admits a new HWND lifetime");
    check(!cache.Matches(original), "old menu snapshot does not identify the replacement");
    cache.Remember(ForegroundTarget{400, 500, 600, 2});
    check(cache.Target()->window == 400, "new usable foreground replaces the previous one");
    check(menuSnapshot.Matches(replacement), "menu snapshot survives later foreground changes");
    check(!menuSnapshot.Matches(cache.Target()), "menu action cannot switch to the newly active app");
    cache.Clear();
    check(!cache.Target().has_value(), "shutdown clears the entire identity");

    std::cout << checks << " checks, " << failures << " failures\n";
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
