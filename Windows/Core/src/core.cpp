#include "ledge/core.hpp"

#include <algorithm>
#include <cmath>
#include <map>

namespace ledge::core {
namespace {

constexpr double kPi = 3.141592653589793238462643383279502884;

double clampedY(Rect windowFrame, Rect visibleFrame) noexcept {
    const double maximum = std::max(visibleFrame.minY(), visibleFrame.maxY() - windowFrame.size.height);
    return std::clamp(windowFrame.origin.y, visibleFrame.minY(), maximum);
}

} // namespace

double animationProgress(AnimationStyle style, double input) noexcept {
    if (!std::isfinite(input)) return input > 0.0 ? 1.0 : 0.0;
    const double p = std::clamp(input, 0.0, 1.0);
    if (p == 0.0 || p == 1.0) return p;

    switch (style) {
        case AnimationStyle::classic:
            return p * p * (3.0 - 2.0 * p);
        case AnimationStyle::linear:
            return p;
        case AnimationStyle::easeIn:
            return p * p;
        case AnimationStyle::easeOut: {
            const double remaining = 1.0 - p;
            return 1.0 - remaining * remaining;
        }
        case AnimationStyle::systemDefault: {
            auto cubic = [](double t, double p0, double p1, double p2, double p3) {
                const double inverse = 1.0 - t;
                return inverse * inverse * inverse * p0
                    + 3.0 * inverse * inverse * t * p1
                    + 3.0 * inverse * t * t * p2
                    + t * t * t * p3;
            };
            double lower = 0.0;
            double upper = 1.0;
            for (int index = 0; index < 18; ++index) {
                const double t = (lower + upper) / 2.0;
                if (cubic(t, 0.0, 0.25, 0.25, 1.0) < p) {
                    lower = t;
                } else {
                    upper = t;
                }
            }
            return cubic((lower + upper) / 2.0, 0.0, 0.1, 1.0, 1.0);
        }
        case AnimationStyle::smoothSpring: {
            const double frequency = 6.0;
            const double value = 1.0 - (1.0 + frequency * p) * std::exp(-frequency * p);
            const double endpoint = 1.0 - (1.0 + frequency) * std::exp(-frequency);
            return std::clamp(value / endpoint, 0.0, 1.0);
        }
        case AnimationStyle::snappy:
        case AnimationStyle::notchDrop: {
            const double dampingRatio = style == AnimationStyle::snappy ? 0.78 : 0.82;
            const double frequency = style == AnimationStyle::snappy ? 7.0 : 6.5;
            const double underdamped = std::sqrt(1.0 - dampingRatio * dampingRatio);
            const double dampedFrequency = frequency * underdamped;
            const double envelope = std::exp(-dampingRatio * frequency * p);
            const double raw = 1.0 - envelope * (
                std::cos(dampedFrequency * p)
                + dampingRatio / underdamped * std::sin(dampedFrequency * p));
            const double endpoint = 1.0 - std::exp(-dampingRatio * frequency) * (
                std::cos(dampedFrequency)
                + dampingRatio / underdamped * std::sin(dampedFrequency));
            double result = std::clamp(raw / endpoint, 0.0, 1.02);
            if (style == AnimationStyle::notchDrop) {
                const double tail = std::clamp((p - 0.72) / 0.28, 0.0, 1.0);
                result = std::clamp(result + 0.018 * std::sin(kPi * tail), 0.0, 1.02);
            }
            return result;
        }
    }
    return p;
}

std::vector<EdgeSegment> deriveSegments(std::vector<EdgeMember> members,
                                        Rect visibleFrame) {
    std::sort(members.begin(), members.end(), [](const EdgeMember& lhs, const EdgeMember& rhs) {
        if (lhs.top != rhs.top) return lhs.top < rhs.top;
        return lhs.id < rhs.id;
    });
    if (members.empty()) return {};

    std::map<std::string, int> totals;
    for (const auto& member : members) ++totals[member.identity];
    std::map<std::string, int> seen;
    std::vector<int> ordinals;
    ordinals.reserve(members.size());
    for (const auto& member : members) {
        const auto total = totals[member.identity];
        ordinals.push_back(total > 1 ? ++seen[member.identity] : 0);
    }

    bool overlapping = false;
    for (std::size_t index = 1; index < members.size(); ++index) {
        if (members[index].top < members[index - 1].top
                + std::max(0.0, members[index - 1].height) - 1.0) {
            overlapping = true;
            break;
        }
    }

    if (!overlapping) {
        std::vector<EdgeSegment> result;
        result.reserve(members.size());
        for (std::size_t index = 0; index < members.size(); ++index) {
            result.push_back({members[index].id, members[index].top,
                              std::max(0.0, members[index].height), ordinals[index]});
        }
        return result;
    }

    const double count = static_cast<double>(members.size());
    const double naturalTop = std::max(visibleFrame.minY(), members.front().top);
    double naturalBottom = members.front().top + std::max(0.0, members.front().height);
    for (const auto& member : members) {
        naturalBottom = std::max(naturalBottom,
                                 member.top + std::max(0.0, member.height));
    }
    naturalBottom = std::min(visibleFrame.maxY(), naturalBottom);
    double top = naturalTop;
    double span = naturalBottom - top;
    if (!std::isfinite(span) || span < count * minimumSegmentHeight) {
        span = std::min(count * minimumSegmentHeight, std::max(0.0, visibleFrame.size.height));
        top = std::min(top, std::max(visibleFrame.minY(), visibleFrame.maxY() - span));
    }
    if (span <= 0.0) {
        top = visibleFrame.minY();
        span = std::max(1.0, visibleFrame.size.height);
    }
    const double each = span / count;
    std::vector<EdgeSegment> result;
    result.reserve(members.size());
    for (std::size_t index = 0; index < members.size(); ++index) {
        result.push_back({members[index].id, top + each * static_cast<double>(index),
                          each, ordinals[index]});
    }
    return result;
}

std::optional<Edge> snapDecision(Rect windowFrame, Rect visibleFrame, Point mouseLocation) {
    const double leftScore = (visibleFrame.minX() + edgeProximity) - windowFrame.minX();
    const double rightScore = windowFrame.maxX() - (visibleFrame.maxX() - edgeProximity);
    const bool nearLeft = leftScore >= 0.0;
    const bool nearRight = rightScore >= 0.0;

    if (nearLeft && !nearRight) return Edge::left;
    if (!nearLeft && nearRight) return Edge::right;
    if (!nearLeft && !nearRight) return std::nullopt;
    if (std::abs(leftScore - rightScore) < 0.5) {
        return mouseLocation.x < visibleFrame.midX() ? Edge::left : Edge::right;
    }
    return leftScore > rightScore ? Edge::left : Edge::right;
}

Edge stowEdge(Rect windowFrame, Rect visibleFrame) noexcept {
    return windowFrame.midX() <= visibleFrame.midX() ? Edge::left : Edge::right;
}

std::optional<Edge> stowEdge(Rect windowFrame, Rect visibleFrame,
                             bool leftEdgeShared, bool rightEdgeShared) noexcept {
    const Edge preferred = stowEdge(windowFrame, visibleFrame);
    const Edge other = preferred == Edge::left ? Edge::right : Edge::left;
    const auto shared = [=](Edge edge) {
        return edge == Edge::left ? leftEdgeShared : rightEdgeShared;
    };
    if (!shared(preferred)) return preferred;
    if (!shared(other)) return other;
    return std::nullopt;
}

Edge nearerEdge(Rect windowFrame, Rect visibleFrame) noexcept {
    return stowEdge(windowFrame, visibleFrame);
}

Point collapsedOrigin(Edge edge, Rect windowFrame, ScreenBox screen) noexcept {
    const double y = clampedY(windowFrame, screen.visible);
    if (edge == Edge::left) {
        return {screen.full.minX() - windowFrame.size.width + visualPeek, y};
    }
    return {screen.full.maxX() - visualPeek, y};
}

Point expandedOrigin(Edge edge, Rect windowFrame, Rect visibleFrame) noexcept {
    const double y = clampedY(windowFrame, visibleFrame);
    if (edge == Edge::left) return {visibleFrame.minX(), y};
    return {visibleFrame.maxX() - windowFrame.size.width, y};
}

bool isLanded(Rect actual, Rect expected, double tolerance) noexcept {
    return std::abs(actual.origin.x - expected.origin.x) <= tolerance &&
           std::abs(actual.origin.y - expected.origin.y) <= tolerance;
}

bool isReachable(Rect windowFrame, const Rect* visibleFrames, unsigned count) noexcept {
    // A 60 px intersection is enough for a user to grab a window that an
    // application has partially constrained back onto a display.
    constexpr double minimumReachableWidth = 60.0;
    if (count != 0 && visibleFrames == nullptr) return false;
    for (unsigned index = 0; index < count; ++index) {
        const Rect visible = visibleFrames[index];
        const double overlapWidth = std::min(windowFrame.maxX(), visible.maxX()) -
                                     std::max(windowFrame.minX(), visible.minX());
        const double overlapHeight = std::min(windowFrame.maxY(), visible.maxY()) -
                                      std::max(windowFrame.minY(), visible.minY());
        if (overlapWidth >= minimumReachableWidth && overlapHeight > 0.0) return true;
    }
    return false;
}

WindowState snap(WindowState state, Edge edge, ScreenBox screen) noexcept {
    if (!state.restoreOrigin.has_value()) state.restoreOrigin = state.frame.origin;
    state.placement = Placement::snapped(edge);
    state.frame.origin = collapsedOrigin(edge, state.frame, screen);
    return state;
}

WindowState expand(WindowState state, Rect visibleFrame) noexcept {
    if (state.placement.kind != PlacementKind::snapped ||
        !state.placement.edge.has_value()) {
        return state;
    }
    const Edge edge = *state.placement.edge;
    state.placement = Placement::expanded(edge);
    state.frame.origin = expandedOrigin(edge, state.frame, visibleFrame);
    return state;
}

WindowState collapse(WindowState state, ScreenBox screen) noexcept {
    if (state.placement.kind != PlacementKind::expanded ||
        !state.placement.edge.has_value()) {
        return state;
    }
    const Edge edge = *state.placement.edge;
    state.placement = Placement::snapped(edge);
    state.frame.origin = collapsedOrigin(edge, state.frame, screen);
    return state;
}

WindowState release(WindowState state) noexcept {
    if (state.restoreOrigin.has_value()) {
        state.frame.origin = *state.restoreOrigin;
    }
    state.restoreOrigin.reset();
    state.placement = Placement::floating();
    return state;
}

void ExpandedWatchPolicy::reset() noexcept {
    phase_ = ExpandedWatchPhase::tracking;
    graceUntil_ = 0.0;
    outsideSince_ = 0.0;
    hasOutsideSince_ = false;
    sawAppActive_ = false;
    previousMouseDown_ = false;
    pressBeganInside_ = false;
    pinned_ = false;
}

void ExpandedWatchPolicy::begin(bool afterReveal, double now, double revealGrace,
                                double collapseDwell) noexcept {
    reset();
    phase_ = afterReveal ? ExpandedWatchPhase::awaitingRelease
                         : ExpandedWatchPhase::tracking;
    graceUntil_ = now + std::max(0.0, revealGrace);
    revealGrace_ = std::max(0.0, revealGrace);
    collapseDwell_ = std::max(0.0, collapseDwell);
}

void ExpandedWatchPolicy::setPinned(bool pinned) noexcept {
    pinned_ = pinned;
    if (pinned_) {
        phase_ = ExpandedWatchPhase::tracking;
        hasOutsideSince_ = false;
    }
}

ExpandedWatchDecision ExpandedWatchPolicy::step(double now, bool mouseInside,
                                                bool mouseDown, bool appActive) noexcept {
    return step(now, mouseInside, mouseDown,
                appActive ? ExpandedWatchActivity::active
                          : ExpandedWatchActivity::inactive);
}

ExpandedWatchDecision ExpandedWatchPolicy::step(double now, bool mouseInside,
                                                bool mouseDown,
                                                ExpandedWatchActivity activity) noexcept {
    const bool appActive = activity == ExpandedWatchActivity::active ||
                           activity == ExpandedWatchActivity::transient;
    if (appActive) sawAppActive_ = true;

    const bool pressed = mouseDown && !previousMouseDown_;
    if (pressed) pressBeganInside_ = mouseInside;
    const bool clickedOutside = mouseDown && !mouseInside && !pressBeganInside_;
    previousMouseDown_ = mouseDown;

    if (pinned_) return ExpandedWatchDecision::keep;
    // A target-owned transient is part of the managed interaction surface even
    // when its rectangle lies outside the main HWND. Do not start outside dwell
    // or interpret clicks on that surface as clicks into another application.
    if (activity == ExpandedWatchActivity::transient) {
        hasOutsideSince_ = false;
        return ExpandedWatchDecision::keep;
    }
    // WinEvent foreground delivery and the timer are independent. A transient
    // popup can be foreground before its owner/menu state is observable. Keep
    // the expanded surface until the native adapter resolves that sample.
    if (activity == ExpandedWatchActivity::unknown) return ExpandedWatchDecision::keep;
    if (sawAppActive_ && !appActive) return ExpandedWatchDecision::collapse;

    if (phase_ == ExpandedWatchPhase::awaitingRelease) {
        if (mouseDown) return ExpandedWatchDecision::keep;
        phase_ = ExpandedWatchPhase::grace;
        graceUntil_ = now + revealGrace_;
        hasOutsideSince_ = false;
        return ExpandedWatchDecision::keep;
    }

    if (phase_ == ExpandedWatchPhase::grace) {
        if (clickedOutside) return ExpandedWatchDecision::collapse;
        if (mouseInside) {
            phase_ = ExpandedWatchPhase::tracking;
            hasOutsideSince_ = false;
            return ExpandedWatchDecision::keep;
        }
        if (now < graceUntil_) return ExpandedWatchDecision::keep;
        phase_ = ExpandedWatchPhase::tracking;
        outsideSince_ = now;
        hasOutsideSince_ = true;
        return ExpandedWatchDecision::keep;
    }

    if (clickedOutside) return ExpandedWatchDecision::collapse;
    if (mouseInside || mouseDown) {
        hasOutsideSince_ = false;
        return ExpandedWatchDecision::keep;
    }
    if (!hasOutsideSince_) {
        outsideSince_ = now;
        hasOutsideSince_ = true;
        return ExpandedWatchDecision::keep;
    }
    if (now - outsideSince_ >= collapseDwell_) return ExpandedWatchDecision::collapse;
    return ExpandedWatchDecision::keep;
}

} // namespace ledge::core
