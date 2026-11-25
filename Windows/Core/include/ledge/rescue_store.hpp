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

// The Windows adapter keeps enough identity and geometry to recover one
// stowed window after Ledge exits unexpectedly. The format is intentionally
// versioned so a future multi-window coordinator can replace it without
// silently interpreting old records.
struct RescueRecord {
    std::uint64_t windowHandle = 0;
    std::uint32_t processId = 0;
    std::uint64_t processCreationTime = 0;
    std::string imagePath;
    Rect visibleFrame{};
    Point safeRestoreOrigin{};
    Rect displayFrame{};
    Rect workFrame{};
    Rect stowedFrame{};
    std::uint32_t dpi = 0;
    std::int64_t updatedAt = 0;
};

enum class RescueReadStatus { missing, valid, ioError, corrupt, tooLarge };

struct RescueReadResult {
    RescueReadStatus status = RescueReadStatus::missing;
    std::vector<RescueRecord> records;
};

class RescueStore final {
public:
    static constexpr int currentVersion = 1;
    // Retained for source compatibility; rescue records are no longer aged out.
    static constexpr std::int64_t recordTTLSeconds = 7 * 24 * 60 * 60;
    static constexpr std::size_t maxFileBytes = 1U << 20;
    static constexpr std::size_t maxRecordCount = 32;

    explicit RescueStore(std::filesystem::path filePath);

    RescueStore(const RescueStore&) = delete;
    RescueStore& operator=(const RescueStore&) = delete;

    // Non-destructive read for maintenance and diagnostics.
    RescueReadResult read() const;

    std::optional<RescueRecord> load(std::int64_t now) const;
    std::vector<RescueRecord> loadAll(std::int64_t now) const;
    bool upsert(RescueRecord record, std::int64_t now);
    bool remove(const RescueRecord& record);

private:
    std::filesystem::path filePath_;
    mutable std::mutex lock_;
};

} // namespace ledge::core
