#include "ledge/taskbar_intent.hpp"

#include <cstdlib>
#include <iostream>

int main() {
    using ledge::core::TaskbarToggleAction;
    using ledge::core::TaskbarToggleIntent;
    unsigned checks = 0;
    unsigned failures = 0;
    const auto check = [&](bool passed, const char* description) {
        ++checks;
        if (!passed) {
            ++failures;
            std::cerr << "FAIL: " << description << '\n';
        }
    };

    check(ledge::core::taskbarToggleAction(false, true, false) ==
              TaskbarToggleAction::none,
          "unmanaged target has no action");
    check(ledge::core::taskbarToggleAction(true, false, false) ==
              TaskbarToggleAction::none,
          "released target has no action");
    check(ledge::core::taskbarToggleAction(true, true, false) ==
              TaskbarToggleAction::expand,
          "stowed target expands");
    check(ledge::core::taskbarToggleAction(true, true, true) ==
              TaskbarToggleAction::collapse,
          "expanded target collapses");

    TaskbarToggleIntent intent;
    intent.Arm(10, 20, TaskbarToggleAction::collapse, 1000);
    check(!intent.Consume(11, 20, 1001, TaskbarToggleAction::collapse),
          "a different window cannot consume");
    check(!intent.Consume(10, 20, 1001, TaskbarToggleAction::expand),
          "a different action cannot consume");
    check(intent.Consume(10, 20, 1001, TaskbarToggleAction::collapse),
          "the target-resolved click consumes once");
    check(!intent.Consume(10, 20, 1002, TaskbarToggleAction::collapse),
          "the authorization is single-use");

    intent.Arm(10, 20, TaskbarToggleAction::expand, 2000);
    check(intent.Consume(10, 20, 2750, TaskbarToggleAction::expand),
          "the 750ms taskbar intent boundary is valid");
    intent.Arm(10, 20, TaskbarToggleAction::expand, 3000);
    check(!intent.Consume(10, 20, 3751, TaskbarToggleAction::expand),
          "an expired taskbar intent is rejected");

    if (failures != 0) {
        std::cerr << failures << " of " << checks << " checks failed\n";
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
}
