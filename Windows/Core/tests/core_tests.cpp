#include "ledge/core.hpp"
#include "ledge/icon_tint.hpp"
#include "ledge/rescue_store.hpp"

#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <string>

using namespace ledge::core;

namespace {

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            std::fprintf(stderr, "FAIL: %s:%d: %s\n", __FILE__, __LINE__, #condition); \
            return false; \
        } \
    } while (false)

Rect screenRect() { return {{0.0, 0.0}, {1728.0, 1117.0}}; }
ScreenBox screenBox() { return {screenRect(), screenRect()}; }
Rect windowRect() { return {{-50.0, 100.0}, {400.0, 600.0}}; }

bool testSnapDecision() {
    const Rect screen = screenRect();
    CHECK(snapDecision({{-39.0, 100.0}, {400.0, 600.0}}, screen, {500.0, 300.0}) == Edge::left);
    CHECK(!snapDecision({{300.0, 100.0}, {400.0, 600.0}}, screen, {500.0, 300.0}).has_value());
    const Rect fullWidth = {{0.0, 100.0}, {1728.0, 600.0}};
    CHECK(snapDecision(fullWidth, screen, {300.0, 300.0}) == Edge::left);
    CHECK(snapDecision(fullWidth, screen, {1500.0, 300.0}) == Edge::right);
    return true;
}

bool testOriginsUsePhysicalAndVisibleBounds() {
    const ScreenBox box{{{-100.0, 20.0}, {1728.0, 1117.0}}, {{0.0, 50.0}, {1728.0, 1030.0}}};
    const Rect frame = {{30.0, 900.0}, {400.0, 600.0}};
    CHECK(collapsedOrigin(Edge::left, frame, box).x == -499.0);
    CHECK(collapsedOrigin(Edge::right, frame, box).x == 1627.0);
    CHECK(collapsedOrigin(Edge::left, frame, box).y == 480.0);
    CHECK(expandedOrigin(Edge::left, frame, box.visible).x == 0.0);
    CHECK(expandedOrigin(Edge::right, frame, box.visible).x == 1328.0);
    CHECK(expandedOrigin(Edge::left, frame, box.visible).y == 480.0);
    return true;
}

bool testNearerEdge() {
    const Rect screen = screenRect();
    CHECK(nearerEdge({{400.0, 0.0}, {400.0, 300.0}}, screen) == Edge::left);
    CHECK(nearerEdge({{1000.0, 0.0}, {400.0, 300.0}}, screen) == Edge::right);
    return true;
}

bool testStowEdgeUsesWindowCenterForOffsetAndOutOfBoundsFrames() {
    const Rect secondary = {{-1920.0, -120.0}, {1920.0, 1080.0}};
    CHECK(stowEdge({{-1910.0, 20.0}, {400.0, 500.0}}, secondary) == Edge::left);
    CHECK(stowEdge({{-600.0, 20.0}, {400.0, 500.0}}, secondary) == Edge::right);

    const Rect screen = screenRect();
    CHECK(stowEdge({{-900.0, 100.0}, {400.0, 500.0}}, screen) == Edge::left);
    CHECK(stowEdge({{1600.0, 100.0}, {400.0, 500.0}}, screen) == Edge::right);
    CHECK(stowEdge({{-200.0, 100.0}, {2128.0, 500.0}}, screen) == Edge::left);
    CHECK(stowEdge({{664.0, 100.0}, {400.0, 500.0}}, screen) == Edge::left);
    return true;
}

bool testStowEdgeSkipsEdgesSharedWithAnotherMonitor() {
    const Rect screen = screenRect();
    const Rect nearLeft = {{100.0, 100.0}, {400.0, 500.0}};
    const Rect nearRight = {{1200.0, 100.0}, {400.0, 500.0}};
    CHECK(stowEdge(nearLeft, screen, false, false) == Edge::left);
    CHECK(stowEdge(nearRight, screen, false, false) == Edge::right);
    // Extended display on the right: the right edge is a seam, not an edge.
    CHECK(stowEdge(nearRight, screen, false, true) == Edge::left);
    CHECK(stowEdge(nearLeft, screen, false, true) == Edge::left);
    // Extended display on the left.
    CHECK(stowEdge(nearLeft, screen, true, false) == Edge::right);
    CHECK(stowEdge(nearRight, screen, true, false) == Edge::right);
    // Middle monitor of three.
    CHECK(!stowEdge(nearLeft, screen, true, true).has_value());
    CHECK(!stowEdge(nearRight, screen, true, true).has_value());
    return true;
}

bool testStateRoundTrip() {
    WindowState state{windowRect(), Placement::floating(), std::nullopt};
    const Point original = state.frame.origin;
    state = snap(state, Edge::left, screenBox());
    CHECK(state.placement.kind == PlacementKind::snapped);
    CHECK(state.restoreOrigin.has_value());
    CHECK(state.restoreOrigin->x == original.x && state.restoreOrigin->y == original.y);
    CHECK(state.frame.origin.x == -399.0);

    state = expand(state, screenRect());
    CHECK(state.placement.kind == PlacementKind::expanded);
    CHECK(state.frame.origin.x == 0.0);
    state = collapse(state, screenBox());
    CHECK(state.placement.kind == PlacementKind::snapped);
    state = release(state);
    CHECK(state.placement.kind == PlacementKind::floating);
    CHECK(state.frame.origin.x == original.x && state.frame.origin.y == original.y);
    CHECK(!state.restoreOrigin.has_value());
    return true;
}

bool testReachabilityAndLanded() {
    const Rect screen = screenRect();
    const Rect displays[] = {screen};
    CHECK(!isReachable(screen, nullptr, 1));
    CHECK(!isReachable(screen, nullptr, 0));
    CHECK(!isReachable({{-399.0, 100.0}, {400.0, 600.0}}, displays, 1));
    CHECK(isReachable({{-340.0, 100.0}, {400.0, 600.0}}, displays, 1));
    CHECK(isLanded({{0.0, 100.0}, {400.0, 600.0}}, {{3.0, 97.0}, {400.0, 600.0}}));
    CHECK(!isLanded({{0.0, 100.0}, {400.0, 600.0}}, {{5.0, 100.0}, {400.0, 600.0}}));
    return true;
}

bool testAnimationProgress() {
    CHECK(animationProgress(AnimationStyle::classic, -1.0) == 0.0);
    CHECK(animationProgress(AnimationStyle::classic, 2.0) == 1.0);
    CHECK(animationProgress(AnimationStyle::linear, 0.25) == 0.25);
    CHECK(animationProgress(AnimationStyle::easeIn, 0.5) < 0.5);
    CHECK(animationProgress(AnimationStyle::easeOut, 0.5) > 0.5);
    for (const auto style : {AnimationStyle::classic, AnimationStyle::linear,
                             AnimationStyle::easeIn, AnimationStyle::easeOut,
                             AnimationStyle::systemDefault, AnimationStyle::smoothSpring,
                             AnimationStyle::snappy, AnimationStyle::notchDrop}) {
        CHECK(animationProgress(style, 0.0) == 0.0);
        CHECK(animationProgress(style, 1.0) == 1.0);
        CHECK(animationProgress(style, 0.5) >= 0.0);
        CHECK(animationProgress(style, 0.5) <= 1.02);
    }
    return true;
}

bool testGeometryDerivedSegments() {
    const Rect visible = {{0.0, 0.0}, {1000.0, 800.0}};
    const std::vector<EdgeMember> separated{
        {1, "a", 40.0, 160.0},
        {2, "b", 260.0, 180.0},
    };
    const auto natural = deriveSegments(separated, visible);
    CHECK(natural.size() == 2);
    CHECK(natural[0].top == 40.0 && natural[0].height == 160.0);
    CHECK(natural[1].top == 260.0 && natural[1].height == 180.0);
    CHECK(natural[0].ordinal == 0 && natural[1].ordinal == 0);

    const std::vector<EdgeMember> overlapping{
        {1, "same", 40.0, 300.0},
        {2, "same", 120.0, 300.0},
        {3, "other", 180.0, 160.0},
    };
    const auto segments = deriveSegments(overlapping, visible);
    CHECK(segments.size() == 3);
    CHECK(segments[0].ordinal == 1 && segments[1].ordinal == 2);
    CHECK(segments[2].ordinal == 0);
    CHECK(segments[0].height >= minimumSegmentHeight);
    CHECK(segments[1].top > segments[0].top);
    CHECK(segments[2].top > segments[1].top);
    return true;
}

bool testPlacementGuardsRejectInvalidTransitions() {
    const Rect original = {{120.0, 80.0}, {400.0, 300.0}};
    const Rect visible = screenRect();

    WindowState floatingWithEdge{original, {PlacementKind::floating, Edge::left}, std::nullopt};
    const WindowState expandedFloating = expand(floatingWithEdge, visible);
    CHECK(expandedFloating.placement.kind == PlacementKind::floating);
    CHECK(expandedFloating.frame.origin.x == original.origin.x);

    WindowState snappedWithoutEdge{original, {PlacementKind::snapped, std::nullopt}, std::nullopt};
    const WindowState expandedWithoutEdge = expand(snappedWithoutEdge, visible);
    CHECK(expandedWithoutEdge.placement.kind == PlacementKind::snapped);

    WindowState expanded{original, Placement::expanded(Edge::right), std::nullopt};
    const WindowState collapsed = collapse(expanded, screenBox());
    CHECK(collapsed.placement.kind == PlacementKind::snapped);

    WindowState floating{original, Placement::floating(), std::nullopt};
    const WindowState collapsedFloating = collapse(floating, screenBox());
    CHECK(collapsedFloating.placement.kind == PlacementKind::floating);
    return true;
}

bool testExpandedWatchPolicy() {
    ExpandedWatchPolicy policy;
    policy.begin(true, 0.0, 2.5, 0.22);
    CHECK(policy.phase() == ExpandedWatchPhase::awaitingRelease);
    CHECK(policy.step(0.0, false, true, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(0.1, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.phase() == ExpandedWatchPhase::grace);
    CHECK(policy.step(2.0, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(2.6, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.phase() == ExpandedWatchPhase::tracking);
    CHECK(policy.step(2.81, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(2.83, false, false, true) == ExpandedWatchDecision::collapse);

    policy.begin(true, 10.0, 2.5, 0.22);
    CHECK(policy.step(10.0, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.phase() == ExpandedWatchPhase::grace);
    CHECK(policy.step(10.2, true, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.phase() == ExpandedWatchPhase::tracking);
    CHECK(policy.step(10.3, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(10.55, false, false, true) == ExpandedWatchDecision::collapse);

    policy.begin(true, 20.0, 2.5, 0.22);
    CHECK(policy.step(20.0, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(20.1, false, true, true) == ExpandedWatchDecision::collapse);

    policy.begin(false, 30.0, 2.5, 0.22);
    CHECK(policy.step(30.0, true, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(30.1, true, true, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(30.2, false, true, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(30.3, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(30.55, false, false, true) == ExpandedWatchDecision::collapse);

    policy.begin(false, 40.0, 2.5, 0.22);
    CHECK(policy.step(40.0, true, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(40.1, true, false, false) == ExpandedWatchDecision::collapse);

    policy.begin(false, 45.0, 2.5, 0.22);
    CHECK(policy.step(45.0, true, false, ExpandedWatchActivity::active) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(45.1, false, false, ExpandedWatchActivity::unknown) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(45.2, false, false, ExpandedWatchActivity::inactive) ==
          ExpandedWatchDecision::collapse);

    // A foreground popup owned by the managed application is part of the same
    // interaction surface even when its rectangle extends beyond the main HWND.
    // It must not start the pointer-outside dwell or turn its click into an
    // outside-click collapse.
    policy.begin(false, 47.0, 2.5, 0.22);
    CHECK(policy.step(47.0, true, false, ExpandedWatchActivity::active) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(47.1, false, true, ExpandedWatchActivity::transient) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(48.0, false, false, ExpandedWatchActivity::transient) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(49.0, false, false, ExpandedWatchActivity::unknown) ==
          ExpandedWatchDecision::keep);
    CHECK(policy.step(49.1, false, false, ExpandedWatchActivity::inactive) ==
          ExpandedWatchDecision::collapse);

    policy.begin(false, 50.0, 2.5, 0.22);
    CHECK(policy.step(50.0, true, false, true) == ExpandedWatchDecision::keep);
    policy.setPinned(true);
    CHECK(policy.step(50.5, false, false, false) == ExpandedWatchDecision::keep);
    policy.setPinned(false);
    CHECK(policy.step(50.6, false, false, false) == ExpandedWatchDecision::collapse);

    // Pinning during reveal awaitingRelease/grace must transition to tracking so
    // unpinning later does not resume a stale reveal grace phase.
    policy.begin(true, 60.0, 2.5, 0.22);
    CHECK(policy.step(60.0, false, true, true) == ExpandedWatchDecision::keep);
    policy.setPinned(true);
    policy.setPinned(false);
    CHECK(policy.step(60.1, false, false, true) == ExpandedWatchDecision::keep);
    CHECK(policy.step(60.35, false, false, true) == ExpandedWatchDecision::collapse);
    return true;
}

RescueRecord rescueRecord() {
    RescueRecord record;
    record.windowHandle = 0x1234;
    record.processId = 42;
    record.processCreationTime = 0x123456789ULL;
    record.imagePath = "C:\\Program Files\\Ledge Test\\target.exe";
    record.visibleFrame = {{120.0, 80.0}, {640.0, 480.0}};
    record.safeRestoreOrigin = {120.0, 80.0};
    record.displayFrame = {{0.0, 0.0}, {1920.0, 1080.0}};
    record.workFrame = {{0.0, 0.0}, {1920.0, 1040.0}};
    record.stowedFrame = {{-639.0, 80.0}, {640.0, 480.0}};
    record.dpi = 144;
    return record;
}

bool testRescueStoreRoundTripAndExpiredRecordsSurviveAllPaths() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-core-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);

    RescueStore store(file);
    RescueRecord first = rescueRecord();
    CHECK(store.upsert(first, 1000));
    const auto staleNow = 1000 + RescueStore::recordTTLSeconds + 2;

    const auto loaded = store.load(staleNow);
    CHECK(loaded.has_value());
    CHECK(loaded->windowHandle == first.windowHandle);
    CHECK(loaded->processCreationTime == first.processCreationTime);
    CHECK(loaded->imagePath == first.imagePath);
    CHECK(loaded->visibleFrame.origin.x == 120.0);
    CHECK(loaded->safeRestoreOrigin.y == 80.0);
    CHECK(loaded->dpi == 144);

    const auto loadedAll = store.loadAll(staleNow);
    CHECK(loadedAll.size() == 1);
    CHECK(loadedAll.front().updatedAt == 1000);

    RescueRecord second = first;
    second.windowHandle = 0x5678;
    second.processId = 43;
    second.processCreationTime = 0x987654321ULL;
    second.imagePath = "C:\\Program Files\\Other\\target.exe";
    CHECK(store.upsert(second, staleNow));
    const auto afterUpsert = store.loadAll(staleNow + 1);
    CHECK(afterUpsert.size() == 2);
    CHECK(afterUpsert[0].windowHandle == first.windowHandle);
    CHECK(afterUpsert[1].windowHandle == second.windowHandle);

    const auto typed = store.read();
    CHECK(typed.status == RescueReadStatus::valid);
    CHECK(typed.records.size() == 2);

    CHECK(store.remove(first));
    const auto afterRemove = store.loadAll(staleNow + 2);
    CHECK(afterRemove.size() == 1);
    CHECK(afterRemove.front().windowHandle == second.windowHandle);

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreSupportsMultipleRecords() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-multi-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);

    RescueStore store(file);
    RescueRecord first = rescueRecord();
    RescueRecord second = first;
    second.windowHandle = 0x5678;
    second.processId = 43;
    second.processCreationTime = 0x987654321ULL;
    second.imagePath = "C:\\Program Files\\Other\\target.exe";

    CHECK(store.upsert(first, 4000));
    CHECK(store.upsert(second, 4001));
    const auto records = store.loadAll(4002);
    CHECK(records.size() == 2);
    CHECK(records[0].windowHandle == first.windowHandle);
    CHECK(records[1].windowHandle == second.windowHandle);

    RescueRecord updated = second;
    updated.stowedFrame.origin.x = -1279.0;
    CHECK(store.upsert(updated, 4003));
    const auto updatedRecords = store.loadAll(4004);
    CHECK(updatedRecords.size() == 2);
    CHECK(updatedRecords[1].stowedFrame.origin.x == -1279.0);

    CHECK(store.remove(first));
    const auto remaining = store.loadAll(4005);
    CHECK(remaining.size() == 1);
    CHECK(remaining.front().windowHandle == second.windowHandle);
    CHECK(remaining.front().imagePath == second.imagePath);

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreReadDistinguishesMissingAndIoError() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-status-test";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);
    std::filesystem::create_directories(directory, cleanupError);
    CHECK(!cleanupError);

    const auto missingFile = directory / "missing.json";
    RescueStore missingStore(missingFile);
    const auto missing = missingStore.read();
    CHECK(missing.status == RescueReadStatus::missing);
    CHECK(missing.records.empty());

    RescueStore directoryStore(directory);
    const auto ioError = directoryStore.read();
    CHECK(ioError.status == RescueReadStatus::ioError);
    CHECK(ioError.records.empty());

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreRejectsBoundedInputWithoutOverwriting() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-bounded-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);
    std::filesystem::create_directories(directory, cleanupError);
    CHECK(!cleanupError);
    {
        std::ofstream output(file, std::ios::binary);
        output << std::string(RescueStore::maxFileBytes + 1, 'x');
    }

    const auto beforeSize = std::filesystem::file_size(file);
    RescueStore store(file);
    const auto result = store.read();
    CHECK(result.status == RescueReadStatus::tooLarge);
    CHECK(result.records.empty());
    CHECK(!store.load(6000).has_value());
    CHECK(!store.upsert(rescueRecord(), 6001));
    CHECK(!store.remove(rescueRecord()));
    CHECK(std::filesystem::exists(file));
    CHECK(std::filesystem::file_size(file) == beforeSize);

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStorePreservesOverLimitRecordCollections() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-record-limit-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);

    RescueStore store(file);
    RescueRecord first = rescueRecord();
    RescueRecord second = first;
    second.windowHandle = 0x5678;
    second.processId = 43;
    second.processCreationTime = 0x987654321ULL;
    second.imagePath = "C:\\Program Files\\Other\\target.exe";
    CHECK(store.upsert(first, 7000));
    CHECK(store.upsert(second, 7001));
    std::ifstream input(file, std::ios::binary);
    CHECK(input.good());
    const std::string original((std::istreambuf_iterator<char>(input)),
                               std::istreambuf_iterator<char>());
    const auto arrayBegin = original.find('[');
    CHECK(arrayBegin != std::string::npos);
    std::size_t recordEnd = arrayBegin + 1;
    int depth = 0;
    bool inString = false;
    bool escaped = false;
    for (; recordEnd < original.size(); ++recordEnd) {
        const char value = original[recordEnd];
        if (inString) {
            if (escaped) {
                escaped = false;
            } else if (value == '\\') {
                escaped = true;
            } else if (value == '"') {
                inString = false;
            }
            continue;
        }
        if (value == '"') {
            inString = true;
        } else if (value == '{') {
            ++depth;
        } else if (value == '}' && --depth == 0) {
            ++recordEnd;
            break;
        }
    }
    CHECK(recordEnd > arrayBegin + 1 && recordEnd <= original.size());
    const std::string record = original.substr(arrayBegin + 1, recordEnd - arrayBegin - 1);
    const auto arrayEnd = original.find(']', recordEnd);
    CHECK(arrayEnd != std::string::npos);
    std::string overLimit = original.substr(0, arrayBegin + 1);
    for (std::size_t index = 0; index < RescueStore::maxRecordCount + 1; ++index) {
        if (index != 0) overLimit.push_back(',');
        overLimit += record;
    }
    overLimit += original.substr(arrayEnd);
    {
        std::ofstream output(file, std::ios::binary | std::ios::trunc);
        output << overLimit;
    }

    const auto beforeSize = std::filesystem::file_size(file);
    const auto result = store.read();
    CHECK(result.status == RescueReadStatus::tooLarge);
    CHECK(!store.load(7001).has_value());
    CHECK(!store.upsert(rescueRecord(), 7002));
    CHECK(!store.remove(rescueRecord()));
    CHECK(std::filesystem::exists(file));
    CHECK(std::filesystem::file_size(file) == beforeSize);

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreRejectsOversizedSerializedWrite() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-write-limit-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);

    RescueStore store(file);
    RescueRecord original = rescueRecord();
    CHECK(store.upsert(original, 8000));
    const auto beforeSize = std::filesystem::file_size(file);

    RescueRecord oversized = original;
    oversized.imagePath.assign(RescueStore::maxFileBytes, 'x');
    CHECK(!store.upsert(oversized, 8001));
    CHECK(std::filesystem::exists(file));
    CHECK(std::filesystem::file_size(file) == beforeSize);
    const auto result = store.read();
    CHECK(result.status == RescueReadStatus::valid);
    CHECK(result.records.size() == 1);
    CHECK(result.records.front().imagePath == original.imagePath);

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreBacksUpCorruptPayload() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-corrupt-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);
    std::filesystem::create_directories(directory, cleanupError);
    CHECK(!cleanupError);
    {
        std::ofstream output(file);
        output << "{ this is not rescue json }";
    }

    RescueStore store(file);
    CHECK(store.read().status == RescueReadStatus::corrupt);
    CHECK(!store.load(1999).has_value());
    CHECK(std::filesystem::exists(file));
    CHECK(!store.upsert(rescueRecord(), 2000));
    CHECK(!store.remove(rescueRecord()));
    CHECK(std::filesystem::exists(file));
    bool foundBackup = false;
    for (const auto& entry : std::filesystem::directory_iterator(directory)) {
        if (entry.path().filename().string().find("rescue.v1.corrupt-") == 0) {
            foundBackup = true;
        }
    }
    CHECK(foundBackup);
    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreRejectsMissingPayload() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-missing-payload-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);
    std::filesystem::create_directories(directory, cleanupError);
    CHECK(!cleanupError);
    {
        std::ofstream output(file);
        output << "{\"version\":1}";
    }

    RescueStore store(file);
    CHECK(store.read().status == RescueReadStatus::corrupt);
    CHECK(!store.load(3100).has_value());
    CHECK(std::filesystem::exists(file));
    CHECK(std::filesystem::exists(directory / "rescue.v1.corrupt-3100.json"));

    {
        std::ofstream output(file, std::ios::trunc);
        output << "{\"version\":1,\"record\":null}";
    }
    const auto explicitEmpty = store.read();
    CHECK(explicitEmpty.status == RescueReadStatus::valid);
    CHECK(explicitEmpty.records.empty());

    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

bool testRescueStoreRejectsDuplicateFields() {
    const auto directory = std::filesystem::temp_directory_path() / "ledge-rescue-duplicate-test";
    const auto file = directory / "rescue.v1.json";
    std::error_code cleanupError;
    std::filesystem::remove_all(directory, cleanupError);
    std::filesystem::create_directories(directory, cleanupError);
    CHECK(!cleanupError);
    {
        std::ofstream output(file);
        output << "{\"version\":1,\"version\":1,\"record\":null}";
    }

    RescueStore store(file);
    CHECK(store.read().status == RescueReadStatus::corrupt);
    CHECK(!store.load(3000).has_value());
    CHECK(std::filesystem::exists(file));
    CHECK(std::filesystem::exists(directory / "rescue.v1.corrupt-3000.json"));
    std::filesystem::remove_all(directory, cleanupError);
    return true;
}

} // namespace

// ---- icon tint (macOS/SPEC.md §5, ported from IconTint.swift) ----

void appendPixels(std::vector<std::uint8_t>& buffer, int count,
                  std::uint8_t r, std::uint8_t g, std::uint8_t b, std::uint8_t a = 255) {
    for (int i = 0; i < count; ++i) {
        buffer.push_back(r);
        buffer.push_back(g);
        buffer.push_back(b);
        buffer.push_back(a);
    }
}

double relativeChroma(Rgb8 color) {
    const int maximum = std::max({color.red, color.green, color.blue});
    const int minimum = std::min({color.red, color.green, color.blue});
    return maximum == 0 ? 0.0 : static_cast<double>(maximum - minimum) / maximum;
}

double perceivedLuma(Rgb8 color) {
    return (0.299 * color.red + 0.587 * color.green + 0.114 * color.blue) / 255.0;
}

// The whole reason this is a hue vote and not an average: four equally sized
// vivid quadrants (a Chrome- or Slack-shaped icon) average to grey.
bool testIconTintVotesByHueInsteadOfAveraging() {
    std::vector<std::uint8_t> icon;
    appendPixels(icon, 64, 220, 40, 40);
    appendPixels(icon, 64, 40, 200, 60);
    appendPixels(icon, 64, 50, 90, 230);
    appendPixels(icon, 64, 240, 210, 40);

    long long sumRed = 0;
    long long sumGreen = 0;
    long long sumBlue = 0;
    for (std::size_t i = 0; i + 3 < icon.size(); i += 4) {
        sumRed += icon[i];
        sumGreen += icon[i + 1];
        sumBlue += icon[i + 2];
    }
    const auto pixels = static_cast<long long>(icon.size() / 4);
    const Rgb8 averaged{static_cast<std::uint8_t>(sumRed / pixels),
                        static_cast<std::uint8_t>(sumGreen / pixels),
                        static_cast<std::uint8_t>(sumBlue / pixels)};
    // Averaging leaves a muddy olive: four vivid quadrants cancel into one
    // low-chroma colour, and three such icons on one edge look alike.
    CHECK(relativeChroma(averaged) < 0.35);

    const auto tint = extractIconTint(icon.data(), icon.size());
    CHECK(tint.has_value());
    CHECK(!tint->isAchromatic());
    CHECK(tint->saturation > 0.5);
    // The vote keeps one cluster's identity instead, at more than twice the
    // chroma the average retains.
    const Rgb8 voted = resolveIconTint(*tint, true);
    CHECK(relativeChroma(voted) > 0.5);
    CHECK(relativeChroma(voted) > 2.0 * relativeChroma(averaged));
    return true;
}

// Hue is an angle. Two clusters either side of red must average to red rather
// than to its complement.
bool testIconTintAveragesHueOnTheUnitCircle() {
    std::vector<std::uint8_t> icon;
    appendPixels(icon, 64, 230, 40, 60);   // just past hue 1.0
    appendPixels(icon, 64, 230, 60, 40);   // just under hue 0.0
    const auto tint = extractIconTint(icon.data(), icon.size());
    CHECK(tint.has_value());
    CHECK(tint->hue < 0.05 || tint->hue > 0.95);
    return true;
}

// A black logo with one small red dot is a black icon to the user, so the rail
// stays neutral instead of turning red.
bool testIconTintTreatsATinyAccentAsMonochrome() {
    std::vector<std::uint8_t> icon;
    appendPixels(icon, 200, 24, 24, 24);
    appendPixels(icon, 4, 230, 30, 30);
    const auto tint = extractIconTint(icon.data(), icon.size());
    CHECK(tint.has_value());
    CHECK(tint->isAchromatic());
    CHECK(relativeChroma(resolveIconTint(*tint, true)) < 0.1);
    return true;
}

// "No icon" is not "a grey icon": the caller has to fall back to the default
// accent, which it cannot do if this returns a colour anyway.
bool testIconTintReportsNoIconRatherThanGrey() {
    std::vector<std::uint8_t> icon;
    appendPixels(icon, 64, 200, 30, 30, 0);
    CHECK(!extractIconTint(icon.data(), icon.size()).has_value());
    CHECK(!extractIconTint(nullptr, 0).has_value());
    return true;
}

// The icon's own lightness must not reach the screen. A near-black navy icon
// has to come out light enough to see on a dark wallpaper, and a pale yellow
// one dark enough to see on a light one.
bool testIconTintClampsIntoTheReadableBand() {
    std::vector<std::uint8_t> navy;
    appendPixels(navy, 64, 10, 14, 48);
    const auto darkTint = extractIconTint(navy.data(), navy.size());
    CHECK(darkTint.has_value());
    CHECK(darkTint->brightness < 0.25);
    CHECK(perceivedLuma(resolveIconTint(*darkTint, true)) >= 0.60);

    std::vector<std::uint8_t> pale;
    appendPixels(pale, 64, 255, 244, 150);
    const auto lightTint = extractIconTint(pale.data(), pale.size());
    CHECK(lightTint.has_value());
    CHECK(perceivedLuma(resolveIconTint(*lightTint, false)) <= 0.57);
    return true;
}

// A saturated blue cannot reach the dark band's floor at any brightness, so it
// pays in saturation instead: a paler blue, never a black rail.
bool testIconTintTradesSaturationWhenLumaCannotReachTheBand() {
    std::vector<std::uint8_t> blue;
    appendPixels(blue, 64, 0, 0, 255);
    const auto tint = extractIconTint(blue.data(), blue.size());
    CHECK(tint.has_value());
    const Rgb8 resolved = resolveIconTint(*tint, true);
    CHECK(perceivedLuma(resolved) >= 0.60);
    CHECK(std::min({resolved.red, resolved.green, resolved.blue}) > 60);
    CHECK(resolved.blue > resolved.red);
    return true;
}

// The seed is the App identity. Every window of the same App must resolve the
// same tint for a given appearance; only the dark/light presentation may differ.
bool testIconTintResolutionIsStableForSameAppSeed() {
    const IconTint seed{0.58, 0.82, 0.46};
    const Rgb8 darkFirst = resolveIconTint(seed, true);
    const Rgb8 darkSecond = resolveIconTint(seed, true);
    const Rgb8 lightFirst = resolveIconTint(seed, false);
    const Rgb8 lightSecond = resolveIconTint(seed, false);
    CHECK(darkFirst.red == darkSecond.red && darkFirst.green == darkSecond.green &&
          darkFirst.blue == darkSecond.blue);
    CHECK(lightFirst.red == lightSecond.red && lightFirst.green == lightSecond.green &&
          lightFirst.blue == lightSecond.blue);
    CHECK(darkFirst.red != lightFirst.red || darkFirst.green != lightFirst.green ||
          darkFirst.blue != lightFirst.blue);
    return true;
}

int main() {
    if (!testSnapDecision()) return 1;
    if (!testOriginsUsePhysicalAndVisibleBounds()) return 1;
    if (!testNearerEdge()) return 1;
    if (!testStowEdgeUsesWindowCenterForOffsetAndOutOfBoundsFrames()) return 1;
    if (!testStowEdgeSkipsEdgesSharedWithAnotherMonitor()) return 1;
    if (!testStateRoundTrip()) return 1;
    if (!testReachabilityAndLanded()) return 1;
    if (!testAnimationProgress()) return 1;
    if (!testGeometryDerivedSegments()) return 1;
    if (!testPlacementGuardsRejectInvalidTransitions()) return 1;
    if (!testExpandedWatchPolicy()) return 1;
    if (!testRescueStoreRoundTripAndExpiredRecordsSurviveAllPaths()) return 1;
    if (!testRescueStoreSupportsMultipleRecords()) return 1;
    if (!testRescueStoreReadDistinguishesMissingAndIoError()) return 1;
    if (!testRescueStoreRejectsBoundedInputWithoutOverwriting()) return 1;
    if (!testRescueStorePreservesOverLimitRecordCollections()) return 1;
    if (!testRescueStoreRejectsOversizedSerializedWrite()) return 1;
    if (!testRescueStoreBacksUpCorruptPayload()) return 1;
    if (!testRescueStoreRejectsMissingPayload()) return 1;
    if (!testRescueStoreRejectsDuplicateFields()) return 1;
    if (!testIconTintVotesByHueInsteadOfAveraging()) return 1;
    if (!testIconTintAveragesHueOnTheUnitCircle()) return 1;
    if (!testIconTintTreatsATinyAccentAsMonochrome()) return 1;
    if (!testIconTintReportsNoIconRatherThanGrey()) return 1;
    if (!testIconTintClampsIntoTheReadableBand()) return 1;
    if (!testIconTintTradesSaturationWhenLumaCannotReachTheBand()) return 1;
    if (!testIconTintResolutionIsStableForSameAppSeed()) return 1;
    return 0;
}

#undef CHECK
