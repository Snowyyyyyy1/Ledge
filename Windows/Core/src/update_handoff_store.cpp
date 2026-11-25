#include "ledge/update_handoff_store.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <fstream>
#include <functional>
#include <iomanip>
#include <limits>
#include <sstream>
#include <string_view>
#include <thread>
#include <utility>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

namespace ledge::core {
namespace {

constexpr std::string_view kHeader = "LEDGE_UPDATE_HANDOFF_V1";
std::atomic<unsigned long long> gTempSerial{0};

bool finite(double value) noexcept { return std::isfinite(value); }

bool validRect(const Rect& rect) noexcept {
    return finite(rect.origin.x) && finite(rect.origin.y) &&
           finite(rect.size.width) && finite(rect.size.height) &&
           rect.size.width > 0.0 && rect.size.height > 0.0;
}

bool validRecord(const UpdateHandoffRecord& record) noexcept {
    return record.windowHandle != 0 && record.processId != 0 &&
           record.processCreationTime != 0 && !record.imagePath.empty() &&
           record.imagePath.find('\n') == std::string::npos &&
           record.imagePath.find('\r') == std::string::npos &&
           validRect(record.originalFrame) && validRect(record.displayFrame) &&
           validRect(record.workFrame) && validRect(record.stowedFrame) &&
           validRect(record.expandedFrame) && record.dpi > 0 &&
           (record.edge == Edge::left || record.edge == Edge::right) &&
           record.updatedAt > 0;
}

bool sameIdentity(const UpdateHandoffRecord& lhs,
                  const UpdateHandoffRecord& rhs) noexcept {
    return lhs.windowHandle == rhs.windowHandle &&
           lhs.processId == rhs.processId &&
           lhs.processCreationTime == rhs.processCreationTime &&
           lhs.imagePath == rhs.imagePath;
}

void writeRect(std::ostream& output, const Rect& rect) {
    output << std::setprecision(std::numeric_limits<double>::max_digits10)
           << rect.origin.x << ' ' << rect.origin.y << ' '
           << rect.size.width << ' ' << rect.size.height;
}

bool readRect(std::istream& input, Rect& rect) {
    return static_cast<bool>(input >> rect.origin.x >> rect.origin.y >>
                             rect.size.width >> rect.size.height);
}

std::string encode(const std::vector<UpdateHandoffRecord>& records) {
    std::ostringstream output;
    output << kHeader << '\n' << records.size() << '\n';
    for (const auto& record : records) {
        output << record.windowHandle << ' ' << record.processId << ' '
               << record.processCreationTime << ' ' << std::quoted(record.imagePath)
               << ' ';
        writeRect(output, record.originalFrame);
        output << ' ';
        writeRect(output, record.displayFrame);
        output << ' ';
        writeRect(output, record.workFrame);
        output << ' ';
        writeRect(output, record.stowedFrame);
        output << ' ';
        writeRect(output, record.expandedFrame);
        output << ' ' << record.dpi << ' ' << (record.edge == Edge::left ? 0 : 1)
               << ' ' << (record.expanded ? 1 : 0) << ' ' << (record.pinned ? 1 : 0)
               << ' ' << (record.temporary ? 1 : 0) << ' ' << record.order << ' '
               << record.updatedAt << '\n';
    }
    return output.str();
}

bool readBoolToken(std::istream& input, bool& value) {
    int token = -1;
    if (!(input >> token) || (token != 0 && token != 1)) return false;
    value = token != 0;
    return true;
}

struct ParsedFile {
    UpdateHandoffReadStatus status = UpdateHandoffReadStatus::missing;
    std::vector<UpdateHandoffRecord> records;
};

ParsedFile parseFile(const std::filesystem::path& path) {
    std::error_code error;
    if (!std::filesystem::exists(path, error)) {
        if (error) return {UpdateHandoffReadStatus::ioError, {}};
        return {UpdateHandoffReadStatus::missing, {}};
    }
    if (error) return {UpdateHandoffReadStatus::ioError, {}};

    const auto size = std::filesystem::file_size(path, error);
    if (error) return {UpdateHandoffReadStatus::ioError, {}};
    if (size > UpdateHandoffStore::maxFileBytes) {
        return {UpdateHandoffReadStatus::tooLarge, {}};
    }

    std::ifstream input(path, std::ios::binary);
    if (!input) return {UpdateHandoffReadStatus::ioError, {}};
    std::string contents(static_cast<std::size_t>(size), '\0');
    if (size > 0) input.read(contents.data(), static_cast<std::streamsize>(size));
    if (!input && !input.eof()) return {UpdateHandoffReadStatus::ioError, {}};

    std::istringstream stream(contents);
    std::string header;
    if (!std::getline(stream, header) || header != kHeader) {
        return {UpdateHandoffReadStatus::corrupt, {}};
    }

    std::size_t count = 0;
    if (!(stream >> count) || count > UpdateHandoffStore::maxRecordCount) {
        return {UpdateHandoffReadStatus::corrupt, {}};
    }
    std::string line;
    std::getline(stream, line); // consume the count line ending

    std::vector<UpdateHandoffRecord> records;
    records.reserve(count);
    for (std::size_t index = 0; index < count; ++index) {
        if (!std::getline(stream, line) || line.size() > UpdateHandoffStore::maxFileBytes) {
            return {UpdateHandoffReadStatus::corrupt, {}};
        }
        std::istringstream row(line);
        UpdateHandoffRecord record;
        int edge = -1;
        if (!(row >> record.windowHandle >> record.processId >> record.processCreationTime >>
              std::quoted(record.imagePath)) ||
            !readRect(row, record.originalFrame) || !readRect(row, record.displayFrame) ||
            !readRect(row, record.workFrame) || !readRect(row, record.stowedFrame) ||
            !readRect(row, record.expandedFrame) || !(row >> record.dpi >> edge) ||
            edge < 0 || edge > 1 || !readBoolToken(row, record.expanded) ||
            !readBoolToken(row, record.pinned) || !readBoolToken(row, record.temporary) ||
            !(row >> record.order >> record.updatedAt) || !validRecord(record)) {
            return {UpdateHandoffReadStatus::corrupt, {}};
        }
        record.edge = edge == 0 ? Edge::left : Edge::right;
        row >> std::ws;
        if (!row.eof()) return {UpdateHandoffReadStatus::corrupt, {}};
        records.push_back(std::move(record));
    }

    stream >> std::ws;
    if (!stream.eof()) return {UpdateHandoffReadStatus::corrupt, {}};
    return {UpdateHandoffReadStatus::valid, std::move(records)};
}

std::filesystem::path quarantine(const std::filesystem::path& path,
                                 std::int64_t now) {
    if (path.empty()) return {};
    const auto serial = gTempSerial.fetch_add(1, std::memory_order_relaxed);
    auto backup = path;
    backup += ".corrupt-" + std::to_string(now) + "-" + std::to_string(serial);
    std::error_code error;
    std::filesystem::rename(path, backup, error);
    return error ? std::filesystem::path{} : backup;
}

bool writeAtomic(const std::filesystem::path& path, std::string_view contents) {
    if (contents.size() > UpdateHandoffStore::maxFileBytes) return false;
    const auto parent = path.parent_path();
    std::error_code error;
    if (!parent.empty()) std::filesystem::create_directories(parent, error);
    if (error) return false;

    const auto serial = gTempSerial.fetch_add(1, std::memory_order_relaxed);
    auto temp = path;
    temp += ".tmp-" + std::to_string(static_cast<unsigned long long>(
        std::hash<std::thread::id>{}(std::this_thread::get_id()))) +
             "-" + std::to_string(serial);
    {
        std::ofstream output(temp, std::ios::binary | std::ios::trunc);
        if (!output) return false;
        output.write(contents.data(), static_cast<std::streamsize>(contents.size()));
        output.flush();
        if (!output) {
            std::error_code removeError;
            std::filesystem::remove(temp, removeError);
            return false;
        }
    }

#if defined(_WIN32)
    HANDLE handle = CreateFileW(temp.c_str(), GENERIC_READ | GENERIC_WRITE,
                                FILE_SHARE_READ, nullptr, OPEN_EXISTING,
                                FILE_ATTRIBUTE_NORMAL, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    const BOOL flushed = FlushFileBuffers(handle);
    CloseHandle(handle);
    if (!flushed || !MoveFileExW(temp.c_str(), path.c_str(),
                                 MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    return true;
#else
    std::filesystem::rename(temp, path, error);
    if (error) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    return true;
#endif
}

bool prepareExisting(const std::filesystem::path& path, std::int64_t now) {
    const auto result = parseFile(path);
    if (result.status == UpdateHandoffReadStatus::missing) return true;
    if (result.status == UpdateHandoffReadStatus::valid) return true;
    if (result.status == UpdateHandoffReadStatus::corrupt ||
        result.status == UpdateHandoffReadStatus::tooLarge) {
        return !quarantine(path, now).empty();
    }
    return false;
}

} // namespace

UpdateHandoffStore::UpdateHandoffStore(std::filesystem::path filePath)
    : filePath_(std::move(filePath)) {}

UpdateHandoffReadResult UpdateHandoffStore::read() const {
    std::lock_guard lock(lock_);
    auto result = parseFile(filePath_);
    if (result.status == UpdateHandoffReadStatus::corrupt ||
        result.status == UpdateHandoffReadStatus::tooLarge) {
        quarantine(filePath_, 0);
    }
    return {result.status, std::move(result.records)};
}

std::vector<UpdateHandoffRecord> UpdateHandoffStore::loadAll(std::int64_t now) const {
    std::lock_guard lock(lock_);
    const auto result = parseFile(filePath_);
    if (result.status != UpdateHandoffReadStatus::valid) {
        if (result.status == UpdateHandoffReadStatus::corrupt ||
            result.status == UpdateHandoffReadStatus::tooLarge) {
            quarantine(filePath_, now);
        }
        return {};
    }
    std::vector<UpdateHandoffRecord> fresh;
    fresh.reserve(result.records.size());
    for (const auto& record : result.records) {
        if (record.updatedAt > 0 && now >= record.updatedAt &&
            now - record.updatedAt <= UpdateHandoffStore::recordTTLSeconds) {
            fresh.push_back(record);
        }
    }
    return fresh;
}

bool UpdateHandoffStore::save(std::vector<UpdateHandoffRecord> records,
                              std::int64_t now) {
    std::lock_guard lock(lock_);
    if (records.size() > UpdateHandoffStore::maxRecordCount) return false;
    for (auto& record : records) {
        if (record.updatedAt <= 0) record.updatedAt = now;
        if (!validRecord(record)) return false;
    }
    if (!prepareExisting(filePath_, now)) return false;
    if (records.empty()) {
        std::error_code error;
        std::filesystem::remove(filePath_, error);
        return !error || error == std::errc::no_such_file_or_directory;
    }
    return writeAtomic(filePath_, encode(records));
}

bool UpdateHandoffStore::remove(const UpdateHandoffRecord& record) {
    std::lock_guard lock(lock_);
    const auto result = parseFile(filePath_);
    if (result.status == UpdateHandoffReadStatus::missing) return true;
    if (result.status != UpdateHandoffReadStatus::valid) {
        if (result.status == UpdateHandoffReadStatus::corrupt ||
            result.status == UpdateHandoffReadStatus::tooLarge) {
            quarantine(filePath_, record.updatedAt);
        }
        return false;
    }
    auto records = result.records;
    const auto match = std::find_if(records.begin(), records.end(),
                                    [&](const auto& value) {
                                        return sameIdentity(value, record);
                                    });
    if (match == records.end()) return true;
    records.erase(match);
    if (records.empty()) {
        std::error_code error;
        std::filesystem::remove(filePath_, error);
        return !error;
    }
    return writeAtomic(filePath_, encode(records));
}

bool UpdateHandoffStore::clear() {
    std::lock_guard lock(lock_);
    const auto result = parseFile(filePath_);
    if (result.status == UpdateHandoffReadStatus::missing) return true;
    if (result.status == UpdateHandoffReadStatus::corrupt ||
        result.status == UpdateHandoffReadStatus::tooLarge) {
        return !quarantine(filePath_, 0).empty();
    }
    if (result.status != UpdateHandoffReadStatus::valid) return false;
    std::error_code error;
    std::filesystem::remove(filePath_, error);
    return !error;
}

} // namespace ledge::core
