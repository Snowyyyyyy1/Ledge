#include "ledge/reveal_intent.hpp"

#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <limits>

int main() {
    using ledge::core::RevealIntent;
    unsigned checks = 0;
    unsigned failures = 0;
    const auto check = [&](bool passed, const char* description) {
        ++checks;
        if (!passed) {
            ++failures;
            std::cerr << "FAIL: " << description << '\n';
        }
    };

    RevealIntent intent;
    check(!intent.Consume(100, 1, 1000), "startup has no reveal intent");
    intent.Arm(100, 1, 1000);
    check(!intent.Consume(200, 1, 1001), "A's click cannot reveal B");
    check(!intent.Consume(100, 2, 1002), "same HWND with a different session cannot consume");
    check(intent.Consume(100, 1, 1003), "mismatches preserve A's intent");
    check(!intent.Consume(100, 1, 1003), "duplicate event cannot consume twice");
    check(!intent.Consume(200, 1, 1004), "consumed intent cannot grant another window");

    intent.Arm(100, 1, 2000);
    check(intent.Consume(100, 1, 2750), "exactly 750ms is valid");
    intent.Arm(100, 1, 2000);
    check(!intent.Consume(100, 1, 2751), "751ms is expired");
    check(!intent.Consume(100, 1, 2000), "expired intent cannot revive if time moves backwards");

    intent.Arm(100, 1, 3000);
    check(!intent.Consume(100, 1, 2999), "clock backwards fails closed");
    check(!intent.Consume(100, 1, 3000), "clock catch-up cannot revive invalidated intent");

    intent.Arm(100, 1, 4000);
    intent.Clear(); // The adapter calls Clear for any unrelated click or key.
    check(!intent.Consume(100, 1, 4000), "unrelated input clears the sample");
    intent.Clear();
    check(!intent.Consume(100, 1, 4001), "repeated Clear is safe");

    intent.Arm(100, 1, 5000);
    check(!intent.Consume(0, 1, 5000), "zero window cannot consume");
    check(!intent.Consume(100, 0, 5000), "zero session cannot consume");
    check(intent.Consume(100, 1, 5000), "invalid consume keys do not steal a valid intent");
    intent.Arm(100, 1, 5000);
    intent.Arm(0, 1, 5001);
    check(!intent.Consume(0, 1, 5001), "zero window cannot arm");
    check(!intent.Consume(100, 1, 5001), "invalid Arm clears previous window intent");
    intent.Arm(100, 1, 5000);
    intent.Arm(100, 0, 5001);
    check(!intent.Consume(100, 0, 5001), "zero session cannot arm");
    check(!intent.Consume(100, 1, 5001), "invalid Arm clears previous session intent");

    intent.Arm(100, 1, 6000);
    intent.Arm(200, 2, 6100);
    check(!intent.Consume(100, 1, 6101), "fresh sample replaces the previous target");
    check(intent.Consume(200, 2, 6101), "old-target event does not consume the fresh sample");
    intent.Arm(200, 2, 6101);
    check(intent.Consume(200, 2, 6101), "fresh click rearms a consumed key even in the same millisecond");
    check(!intent.Consume(200, 2, 6101), "fresh sample is also single-use");

    intent.Arm(100, 1, 7000);
    intent.Arm(100, 2, 7100);
    check(!intent.Consume(100, 1, 7101), "old session cannot consume a new HWND lifetime");
    check(intent.Consume(100, 2, 7101), "replacement session has its own intent");
    intent.Arm(100, 2, 8000);
    check(!intent.Consume(100, 2, 8751), "replacement intent expires too");
    intent.Arm(100, 2, 9000);
    check(intent.Consume(100, 2, 9000), "fresh generation resets the expired timestamp");

    intent.Arm(100, 1, 0);
    check(intent.Consume(100, 1, 0), "monotonic epoch zero is a valid time");
    constexpr auto maximum = std::numeric_limits<std::uint64_t>::max();
    intent.Arm(100, 1, maximum - 750);
    check(intent.Consume(100, 1, maximum), "expiry comparison does not overflow near UINT64_MAX");
    intent.Arm(100, 1, maximum - 751);
    check(!intent.Consume(100, 1, maximum), "large expired timestamp is rejected");
    intent.Arm(100, 1, maximum);
    check(!intent.Consume(100, 1, 0), "clock wraparound is rejected as backwards time");

    std::cout << checks << " checks, " << failures << " failures\n";
    return failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
