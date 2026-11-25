#pragma once
namespace ledge::taskbarhook {
// Combined buttons are unambiguous only when they contain a single item.
// A multi-window group index may be synthetic (last active), not a selection;
// keep it native until an explicit per-window selection can be proven.
constexpr bool eligibleClick(int action, int groupType, int itemIndex, int itemCount,
                             bool modified, bool reentrant) noexcept {
    return action == 0 && (groupType == 1 || (groupType == 3 && itemCount == 1)) &&
           itemIndex >= 0 && itemIndex < itemCount &&
           !modified && !reentrant;
}
enum class Decision { passThrough, committed };
constexpr bool suppressOriginal(Decision decision) noexcept {
    return decision == Decision::committed;
}
} // namespace ledge::taskbarhook
