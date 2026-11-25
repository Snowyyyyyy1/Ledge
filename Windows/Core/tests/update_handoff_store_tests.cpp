#include "ledge/update_handoff_store.hpp"

#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

using namespace ledge::core;

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            std::cerr << "CHECK failed at " << __FILE__ << ':' << __LINE__ \
                      << ": " #condition << '\n'; \
            return false; \
        } \
    } while (false)

namespace {

std::filesystem::path testDirectory() {
    const auto suffix = std::chrono::steady_clock::now().time_since_epoch().count();
    return std::filesystem::temp_directory_path() /
           ("ledge-update-handoff-test-" + std::to_string(suffix));
}

Rect rect(double x, double y, double width, double height) {
    return {{x, y}, {width, height}};
}

UpdateHandoffRecord record(std::uint64_t handle = 0x1234,
                           std::uint32_t pid = 42,
                           std::string image = "C:\\Program Files\\Ledge\\target.exe") {
    UpdateHandoffRecord value;
    value.windowHandle = handle;
    value.processId = pid;
    value.processCreationTime = 0x123456789ULL;
    value.imagePath = std::move(image);
    value.originalFrame = rect(120, 80, 640, 480);
    value.displayFrame = rect(0, 0, 1920, 1080);
    value.workFrame = rect(0, 0, 1920, 1040);
    value.stowedFrame = rect(-639, 80, 640, 480);
    value.expandedFrame = rect(120, 80, 640, 480);
    value.dpi = 144;
    value.edge = Edge::right;
    value.expanded = true;
    value.pinned = true;
    value.temporary = true;
    value.order = 3;
    value.updatedAt = 1000;
    return value;
}

bool testRoundTripAndTtl() {
    const auto directory = testDirectory();
    const auto file = directory / "update-handoff.v1.txt";
    UpdateHandoffStore store(file);
    auto fresh = record();
    fresh.updatedAt = 100000;
    auto stale = record(0x5678, 43, "C:\\Other\\target.exe");
    stale.updatedAt = 1;
    auto future = record(0x9abc, 44, "C:\\Future\\target.exe");
    future.updatedAt = 100001;
    CHECK(store.save({fresh, stale, future}, 100000));

    const auto read = store.read();
    CHECK(read.status == UpdateHandoffReadStatus::valid);
    CHECK(read.records.size() == 3);
    CHECK(read.records.front().imagePath == fresh.imagePath);
    CHECK(read.records.front().expanded && read.records.front().pinned);
    CHECK(read.records.front().temporary);
    CHECK(read.records.front().expandedFrame.size.width == 640);

    const auto loaded = store.loadAll(100000);
    CHECK(loaded.size() == 1);
    CHECK(loaded.front().windowHandle == fresh.windowHandle);
    CHECK(!store.loadAll(1000 + UpdateHandoffStore::recordTTLSeconds + 1).size());

    std::error_code error;
    std::filesystem::remove_all(directory, error);
    CHECK(!error);
    return true;
}

bool testIdentityRemovalOnlyRemovesExactTuple() {
    const auto directory = testDirectory();
    const auto file = directory / "handoff.txt";
    UpdateHandoffStore store(file);
    auto first = record();
    auto sameWindowDifferentProcess = record(first.windowHandle, 99, first.imagePath);
    CHECK(store.save({first, sameWindowDifferentProcess}, 1000));

    auto wrong = first;
    wrong.processCreationTime++;
    CHECK(store.remove(wrong));
    CHECK(store.loadAll(1000).size() == 2);

    CHECK(store.remove(first));
    const auto remaining = store.loadAll(1000);
    CHECK(remaining.size() == 1);
    CHECK(remaining.front().processId == 99);
    CHECK(!std::filesystem::exists(file) == false);

    // The full identity tuple is the match key, but one successful replay
    // consumes only one record even if a malformed file contains duplicates.
    auto duplicate = first;
    CHECK(store.save({remaining.front(), duplicate, duplicate}, 1000));
    CHECK(store.remove(duplicate));
    CHECK(store.loadAll(1000).size() == 2);

    CHECK(store.remove(duplicate));
    CHECK(store.loadAll(1000).size() == 1);
    CHECK(store.remove(remaining.front()));
    CHECK(!std::filesystem::exists(file));
    std::error_code error;
    std::filesystem::remove_all(directory, error);
    CHECK(!error);
    return true;
}

bool testStrictValidationAndBounds() {
    const auto directory = testDirectory();
    const auto file = directory / "handoff.txt";
    UpdateHandoffStore store(file);
    auto invalid = record();
    invalid.windowHandle = 0;
    CHECK(!store.save({invalid}, 1000));
    CHECK(store.read().status == UpdateHandoffReadStatus::missing);

    std::vector<UpdateHandoffRecord> tooMany;
    for (std::size_t i = 0; i < UpdateHandoffStore::maxRecordCount + 1; ++i) {
        tooMany.push_back(record(0x1000 + i, static_cast<std::uint32_t>(100 + i)));
    }
    CHECK(!store.save(std::move(tooMany), 1000));

    auto oversized = record();
    oversized.imagePath.assign(UpdateHandoffStore::maxFileBytes, 'x');
    CHECK(!store.save({std::move(oversized)}, 1000));
    CHECK(store.read().status == UpdateHandoffReadStatus::missing);

    std::error_code error;
    std::filesystem::remove_all(directory, error);
    CHECK(!error);
    return true;
}

bool testCorruptPayloadIsQuarantined() {
    const auto directory = testDirectory();
    const auto file = directory / "handoff.txt";
    std::filesystem::create_directories(directory);
    {
        std::ofstream output(file);
        output << "LEDGE_UPDATE_HANDOFF_V99\n1\n";
    }
    UpdateHandoffStore store(file);
    const auto result = store.read();
    CHECK(result.status == UpdateHandoffReadStatus::corrupt);
    CHECK(!std::filesystem::exists(file));
    bool foundBackup = false;
    for (const auto& entry : std::filesystem::directory_iterator(directory)) {
        if (entry.path().filename().string().find("handoff.txt.corrupt-") == 0) {
            foundBackup = true;
        }
    }
    CHECK(foundBackup);

    CHECK(store.clear());
    std::error_code error;
    std::filesystem::remove_all(directory, error);
    CHECK(!error);
    return true;
}

bool testAtomicWriteLeavesNoTemporaryFiles() {
    const auto directory = testDirectory();
    const auto file = directory / "nested" / "handoff.txt";
    UpdateHandoffStore store(file);
    CHECK(store.save({record()}, 1000));
    CHECK(store.read().status == UpdateHandoffReadStatus::valid);
    for (const auto& entry : std::filesystem::directory_iterator(file.parent_path())) {
        CHECK(entry.path().filename().string().find(".tmp-") == std::string::npos);
    }
    CHECK(store.clear());
    CHECK(store.read().status == UpdateHandoffReadStatus::missing);
    std::error_code error;
    std::filesystem::remove_all(directory, error);
    CHECK(!error);
    return true;
}

} // namespace

int main() {
    if (!testRoundTripAndTtl()) return 1;
    if (!testIdentityRemovalOnlyRemovesExactTuple()) return 1;
    if (!testStrictValidationAndBounds()) return 1;
    if (!testCorruptPayloadIsQuarantined()) return 1;
    if (!testAtomicWriteLeavesNoTemporaryFiles()) return 1;
    return 0;
}

#undef CHECK
