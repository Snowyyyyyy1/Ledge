#pragma once

#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

#include "ledge/core.hpp"

namespace ledge::core {

// A layout handoff is separate from RescueStore: it is written only for an
// intentional update restart, not for crash recovery. Geometry is duplicated
// deliberately so the native adapter can restore a window without depending on
// the old process or on a live monitor query until identity is verified.
struct UpdateHandoffRecord {
    std::uint64_t windowHandle = 0;
    std::uint32_t processId = 0;
    std::uint64_t processCreationTime = 0;
    std::string imagePath;
    Rect originalFrame{};
    Rect displayFrame{};
    Rect workFrame{};
    Rect stowedFrame{};
    Rect expandedFrame{};
    std::uint32_t dpi = 0;
    Edge edge = Edge::left;
    bool expanded = false;
    bool pinned = false;
    bool temporary = false;
    std::uint32_t order = 0;
    std::int64_t updatedAt = 0;
};

enum class UpdateHandoffReadStatus { missing, valid, ioError, corrupt, tooLarge };

struct UpdateHandoffReadResult {
    UpdateHandoffReadStatus status = UpdateHandoffReadStatus::missing;
    std::vector<UpdateHandoffRecord> records;
};

class UpdateHandoffStore final {
public:
    static constexpr int currentVersion = 1;
    static constexpr std::int64_t recordTTLSeconds = 24 * 60 * 60;
    static constexpr std::size_t maxFileBytes = 1U << 20;
    static constexpr std::size_t maxRecordCount = 32;

    explicit UpdateHandoffStore(std::filesystem::path filePath);

    UpdateHandoffStore(const UpdateHandoffStore&) = delete;
    UpdateHandoffStore& operator=(const UpdateHandoffStore&) = delete;

    // Reads and validates the complete file. Corrupt/oversized files are
    // isolated beside the active path before the status is returned.
    UpdateHandoffReadResult read() const;

    // Returns only records newer than the handoff TTL. Stale records remain on
    // disk until clear/remove/save so diagnostics are not destructive.
    std::vector<UpdateHandoffRecord> loadAll(std::int64_t now) const;

    // Replaces the complete collection atomically. An empty collection removes
    // the active handoff file. Existing corrupt data is never overwritten.
    bool save(std::vector<UpdateHandoffRecord> records, std::int64_t now);

    // Removes exactly one record using the full window identity tuple.
    bool remove(const UpdateHandoffRecord& record);

    // Clears the active handoff file. Corrupt active data is quarantined first.
    bool clear();

private:
    std::filesystem::path filePath_;
    mutable std::mutex lock_;
};

} // namespace ledge::core
