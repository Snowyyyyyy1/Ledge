#include "ledge/rescue_store.hpp"

#include <algorithm>
#include <atomic>
#include <charconv>
#include <cmath>
#include <cerrno>
#include <cstdlib>
#include <fstream>
#include <iomanip>
#include <limits>
#include <map>
#include <sstream>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

namespace ledge::core {
namespace {

struct JsonValue {
    enum class Kind { nullValue, boolean, number, string, array, object };

    Kind kind = Kind::nullValue;
    std::string text;
    std::vector<JsonValue> array;
    std::map<std::string, JsonValue> object;
};

class JsonParser final {
public:
    explicit JsonParser(std::string_view input) : input_(input) {}

    std::optional<JsonValue> parse() {
        skipWhitespace();
        auto value = parseValue();
        skipWhitespace();
        if (!value.has_value() || position_ != input_.size()) return std::nullopt;
        return value;
    }

private:
    void skipWhitespace() noexcept {
        while (position_ < input_.size()) {
            const char value = input_[position_];
            if (value != ' ' && value != '\t' && value != '\r' && value != '\n') return;
            ++position_;
        }
    }

    bool consume(char expected) noexcept {
        if (position_ >= input_.size() || input_[position_] != expected) return false;
        ++position_;
        return true;
    }

    std::optional<JsonValue> parseValue() {
        skipWhitespace();
        if (position_ >= input_.size()) return std::nullopt;
        switch (input_[position_]) {
            case '{': return parseObject();
            case '[': return parseArray();
            case '"': {
                auto string = parseString();
                if (!string.has_value()) return std::nullopt;
                JsonValue value;
                value.kind = JsonValue::Kind::string;
                value.text = std::move(*string);
                return value;
            }
            case 't':
                if (consumeLiteral("true")) {
                    JsonValue value;
                    value.kind = JsonValue::Kind::boolean;
                    value.text = "true";
                    return value;
                }
                return std::nullopt;
            case 'f':
                if (consumeLiteral("false")) {
                    JsonValue value;
                    value.kind = JsonValue::Kind::boolean;
                    value.text = "false";
                    return value;
                }
                return std::nullopt;
            case 'n': {
                if (!consumeLiteral("null")) return std::nullopt;
                return JsonValue{};
            }
            default: {
                auto number = parseNumber();
                if (!number.has_value()) return std::nullopt;
                JsonValue value;
                value.kind = JsonValue::Kind::number;
                value.text = std::move(*number);
                return value;
            }
        }
    }

    bool consumeLiteral(std::string_view literal) noexcept {
        if (input_.substr(position_, literal.size()) != literal) return false;
        position_ += literal.size();
        return true;
    }

    std::optional<JsonValue> parseObject() {
        if (!consume('{')) return std::nullopt;
        JsonValue value;
        value.kind = JsonValue::Kind::object;
        skipWhitespace();
        if (consume('}')) return value;

        while (position_ < input_.size()) {
            skipWhitespace();
            auto key = parseString();
            if (!key.has_value()) return std::nullopt;
            skipWhitespace();
            if (!consume(':')) return std::nullopt;
            auto child = parseValue();
            if (!child.has_value()) return std::nullopt;
            if (!value.object.emplace(std::move(*key), std::move(*child)).second) {
                return std::nullopt;
            }
            skipWhitespace();
            if (consume('}')) return value;
            if (!consume(',')) return std::nullopt;
        }
        return std::nullopt;
    }

    std::optional<JsonValue> parseArray() {
        if (!consume('[')) return std::nullopt;
        JsonValue value;
        value.kind = JsonValue::Kind::array;
        skipWhitespace();
        if (consume(']')) return value;

        while (position_ < input_.size()) {
            auto child = parseValue();
            if (!child.has_value()) return std::nullopt;
            value.array.push_back(std::move(*child));
            skipWhitespace();
            if (consume(']')) return value;
            if (!consume(',')) return std::nullopt;
        }
        return std::nullopt;
    }

    static int hexValue(char value) noexcept {
        if (value >= '0' && value <= '9') return value - '0';
        if (value >= 'a' && value <= 'f') return value - 'a' + 10;
        if (value >= 'A' && value <= 'F') return value - 'A' + 10;
        return -1;
    }

    bool parseHexQuad(std::uint32_t& value) noexcept {
        if (position_ + 4 > input_.size()) return false;
        value = 0;
        for (unsigned index = 0; index < 4; ++index) {
            const int digit = hexValue(input_[position_ + index]);
            if (digit < 0) return false;
            value = (value << 4) | static_cast<std::uint32_t>(digit);
        }
        position_ += 4;
        return true;
    }

    static void appendUtf8(std::string& output, std::uint32_t codePoint) {
        if (codePoint <= 0x7F) {
            output.push_back(static_cast<char>(codePoint));
        } else if (codePoint <= 0x7FF) {
            output.push_back(static_cast<char>(0xC0 | (codePoint >> 6)));
            output.push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
        } else if (codePoint <= 0xFFFF) {
            output.push_back(static_cast<char>(0xE0 | (codePoint >> 12)));
            output.push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3F)));
            output.push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
        } else {
            output.push_back(static_cast<char>(0xF0 | (codePoint >> 18)));
            output.push_back(static_cast<char>(0x80 | ((codePoint >> 12) & 0x3F)));
            output.push_back(static_cast<char>(0x80 | ((codePoint >> 6) & 0x3F)));
            output.push_back(static_cast<char>(0x80 | (codePoint & 0x3F)));
        }
    }

    std::optional<std::string> parseString() {
        if (!consume('"')) return std::nullopt;
        std::string result;
        while (position_ < input_.size()) {
            const unsigned char value = static_cast<unsigned char>(input_[position_++]);
            if (value == '"') return result;
            if (value < 0x20) return std::nullopt;
            if (value != '\\') {
                result.push_back(static_cast<char>(value));
                continue;
            }

            if (position_ >= input_.size()) return std::nullopt;
            const char escape = input_[position_++];
            switch (escape) {
                case '"': result.push_back('"'); break;
                case '\\': result.push_back('\\'); break;
                case '/': result.push_back('/'); break;
                case 'b': result.push_back('\b'); break;
                case 'f': result.push_back('\f'); break;
                case 'n': result.push_back('\n'); break;
                case 'r': result.push_back('\r'); break;
                case 't': result.push_back('\t'); break;
                case 'u': {
                    std::uint32_t codePoint = 0;
                    if (!parseHexQuad(codePoint)) return std::nullopt;
                    if (codePoint >= 0xD800 && codePoint <= 0xDBFF) {
                        if (position_ + 2 > input_.size() || input_[position_] != '\\' ||
                            input_[position_ + 1] != 'u') {
                            return std::nullopt;
                        }
                        position_ += 2;
                        std::uint32_t low = 0;
                        if (!parseHexQuad(low) || low < 0xDC00 || low > 0xDFFF) {
                            return std::nullopt;
                        }
                        codePoint = 0x10000 + ((codePoint - 0xD800) << 10) + (low - 0xDC00);
                    } else if (codePoint >= 0xDC00 && codePoint <= 0xDFFF) {
                        return std::nullopt;
                    }
                    appendUtf8(result, codePoint);
                    break;
                }
                default: return std::nullopt;
            }
        }
        return std::nullopt;
    }

    std::optional<std::string> parseNumber() {
        const std::size_t begin = position_;
        if (position_ < input_.size() && input_[position_] == '-') ++position_;

        if (position_ >= input_.size()) return std::nullopt;
        if (input_[position_] == '0') {
            ++position_;
        } else {
            if (input_[position_] < '1' || input_[position_] > '9') return std::nullopt;
            while (position_ < input_.size() && input_[position_] >= '0' &&
                   input_[position_] <= '9') {
                ++position_;
            }
        }

        if (position_ < input_.size() && input_[position_] == '.') {
            ++position_;
            const std::size_t fractionBegin = position_;
            while (position_ < input_.size() && input_[position_] >= '0' &&
                   input_[position_] <= '9') {
                ++position_;
            }
            if (position_ == fractionBegin) return std::nullopt;
        }
        if (position_ < input_.size() && (input_[position_] == 'e' || input_[position_] == 'E')) {
            ++position_;
            if (position_ < input_.size() && (input_[position_] == '+' || input_[position_] == '-')) {
                ++position_;
            }
            const std::size_t exponentBegin = position_;
            while (position_ < input_.size() && input_[position_] >= '0' &&
                   input_[position_] <= '9') {
                ++position_;
            }
            if (position_ == exponentBegin) return std::nullopt;
        }
        return std::string(input_.substr(begin, position_ - begin));
    }

    std::string_view input_;
    std::size_t position_ = 0;
};

const JsonValue* Field(const JsonValue& object, std::string_view name) noexcept {
    if (object.kind != JsonValue::Kind::object) return nullptr;
    const auto it = object.object.find(std::string(name));
    return it == object.object.end() ? nullptr : &it->second;
}

bool ReadUnsigned(const JsonValue* value, std::uint64_t& output) noexcept {
    if (!value || value->kind != JsonValue::Kind::number || value->text.empty() ||
        value->text.front() == '-') {
        return false;
    }
    const auto result = std::from_chars(value->text.data(), value->text.data() + value->text.size(), output);
    return result.ec == std::errc{} && result.ptr == value->text.data() + value->text.size();
}

bool ReadSigned(const JsonValue* value, std::int64_t& output) noexcept {
    if (!value || value->kind != JsonValue::Kind::number || value->text.empty()) return false;
    const auto result = std::from_chars(value->text.data(), value->text.data() + value->text.size(), output);
    return result.ec == std::errc{} && result.ptr == value->text.data() + value->text.size();
}

bool ReadDouble(const JsonValue* value, double& output) noexcept {
    if (!value || value->kind != JsonValue::Kind::number || value->text.empty()) return false;
    char* end = nullptr;
    errno = 0;
    output = std::strtod(value->text.c_str(), &end);
    return errno != ERANGE && end == value->text.c_str() + value->text.size() &&
           std::isfinite(output);
}

bool ReadPoint(const JsonValue* value, Point& point) noexcept {
    double x = 0.0;
    double y = 0.0;
    return value && value->kind == JsonValue::Kind::object &&
           ReadDouble(Field(*value, "x"), x) && ReadDouble(Field(*value, "y"), y) &&
           (point = {x, y}, true);
}

bool ReadRect(const JsonValue* value, Rect& rect) noexcept {
    double x = 0.0;
    double y = 0.0;
    double width = 0.0;
    double height = 0.0;
    if (!value || value->kind != JsonValue::Kind::object ||
        !ReadDouble(Field(*value, "x"), x) || !ReadDouble(Field(*value, "y"), y) ||
        !ReadDouble(Field(*value, "width"), width) ||
        !ReadDouble(Field(*value, "height"), height) || width <= 0.0 || height <= 0.0) {
        return false;
    }
    rect = {{x, y}, {width, height}};
    return true;
}

bool ReadRecord(const JsonValue* value, RescueRecord& record) noexcept {
    if (!value || value->kind != JsonValue::Kind::object) return false;
    std::uint64_t processCreationTime = 0;
    std::uint64_t windowHandle = 0;
    std::uint64_t processId = 0;
    std::uint64_t dpi = 0;
    std::int64_t updatedAt = 0;
    const JsonValue* imagePath = Field(*value, "imagePath");
    if (!ReadUnsigned(Field(*value, "windowHandle"), windowHandle) ||
        !ReadUnsigned(Field(*value, "processId"), processId) || processId > UINT32_MAX ||
        !ReadUnsigned(Field(*value, "processCreationTime"), processCreationTime) ||
        !imagePath || imagePath->kind != JsonValue::Kind::string || imagePath->text.empty() ||
        !ReadRect(Field(*value, "visibleFrame"), record.visibleFrame) ||
        !ReadPoint(Field(*value, "safeRestoreOrigin"), record.safeRestoreOrigin) ||
        !ReadRect(Field(*value, "displayFrame"), record.displayFrame) ||
        !ReadRect(Field(*value, "workFrame"), record.workFrame) ||
        !ReadRect(Field(*value, "stowedFrame"), record.stowedFrame) ||
        !ReadUnsigned(Field(*value, "dpi"), dpi) || dpi > UINT32_MAX ||
        !ReadSigned(Field(*value, "updatedAt"), updatedAt)) {
        return false;
    }
    record.windowHandle = windowHandle;
    record.processId = static_cast<std::uint32_t>(processId);
    record.processCreationTime = processCreationTime;
    record.imagePath = imagePath->text;
    record.dpi = static_cast<std::uint32_t>(dpi);
    record.updatedAt = updatedAt;
    return true;
}

std::string EscapeString(std::string_view input) {
    std::string output;
    output.reserve(input.size() + 2);
    for (const unsigned char value : input) {
        switch (value) {
            case '"': output += "\\\""; break;
            case '\\': output += "\\\\"; break;
            case '\b': output += "\\b"; break;
            case '\f': output += "\\f"; break;
            case '\n': output += "\\n"; break;
            case '\r': output += "\\r"; break;
            case '\t': output += "\\t"; break;
            default:
                if (value < 0x20) {
                    std::ostringstream escaped;
                    escaped << "\\u" << std::hex << std::setw(4) << std::setfill('0')
                            << static_cast<unsigned>(value);
                    output += escaped.str();
                } else {
                    output.push_back(static_cast<char>(value));
                }
                break;
        }
    }
    return output;
}

void WritePoint(std::ostringstream& output, const Point& point) {
    output << "{\"x\":" << std::setprecision(17) << point.x << ",\"y\":" << point.y << "}";
}

void WriteRect(std::ostringstream& output, const Rect& rect) {
    output << "{\"x\":" << std::setprecision(17) << rect.origin.x
           << ",\"y\":" << rect.origin.y
           << ",\"width\":" << rect.size.width
           << ",\"height\":" << rect.size.height << "}";
}

void WriteRecord(std::ostringstream& output, const RescueRecord& value) {
    output << "{\"dpi\":" << value.dpi
           << ",\"displayFrame\":";
    WriteRect(output, value.displayFrame);
    output << ",\"imagePath\":\"" << EscapeString(value.imagePath)
           << "\",\"processCreationTime\":" << value.processCreationTime
           << ",\"processId\":" << value.processId
           << ",\"safeRestoreOrigin\":";
    WritePoint(output, value.safeRestoreOrigin);
    output << ",\"stowedFrame\":";
    WriteRect(output, value.stowedFrame);
    output << ",\"updatedAt\":" << value.updatedAt
           << ",\"visibleFrame\":";
    WriteRect(output, value.visibleFrame);
    output << ",\"windowHandle\":" << value.windowHandle
           << ",\"workFrame\":";
    WriteRect(output, value.workFrame);
    output << "}";
}

std::string Encode(const std::vector<RescueRecord>& records, bool legacyFormat) {
    std::ostringstream output;
    output << "{\n  ";
    if (legacyFormat) {
        output << "\"record\": ";
        if (records.empty()) {
            output << "null";
        } else {
            WriteRecord(output, records.front());
        }
    } else {
        output << "\"records\": [";
        for (std::size_t index = 0; index < records.size(); ++index) {
            if (index != 0) output << ',';
            WriteRecord(output, records[index]);
        }
        output << ']';
    }
    output << ",\n  \"version\":" << RescueStore::currentVersion << "\n}\n";
    return output.str();
}

enum class FileReadStatus { missing, valid, corrupt, ioError, tooLarge };

struct FileReadResult {
    FileReadStatus status = FileReadStatus::missing;
    std::vector<RescueRecord> records;
    bool legacyFormat = true;
};

RescueReadStatus PublicStatus(FileReadStatus status) noexcept {
    switch (status) {
        case FileReadStatus::missing: return RescueReadStatus::missing;
        case FileReadStatus::valid: return RescueReadStatus::valid;
        case FileReadStatus::ioError: return RescueReadStatus::ioError;
        case FileReadStatus::corrupt: return RescueReadStatus::corrupt;
        case FileReadStatus::tooLarge: return RescueReadStatus::tooLarge;
    }
    return RescueReadStatus::ioError;
}

FileReadResult ReadFile(const std::filesystem::path& path) {
    std::error_code existsError;
    const bool exists = std::filesystem::exists(path, existsError);
    if (existsError) return {FileReadStatus::ioError, {}, true};
    if (!exists) return {FileReadStatus::missing, {}, true};

    std::error_code sizeError;
    const auto fileSize = std::filesystem::file_size(path, sizeError);
    if (sizeError) return {FileReadStatus::ioError, {}, true};
    if (fileSize > RescueStore::maxFileBytes) return {FileReadStatus::tooLarge, {}, true};

    const auto readLimit = static_cast<std::size_t>(fileSize) + 1;
    std::ifstream input(path, std::ios::binary);
    if (!input) return {FileReadStatus::ioError, {}, true};

    std::string contents(readLimit, '\0');
    input.read(contents.data(), static_cast<std::streamsize>(contents.size()));
    const auto bytesRead = input.gcount();
    if (bytesRead > static_cast<std::streamsize>(RescueStore::maxFileBytes)) {
        return {FileReadStatus::tooLarge, {}, true};
    }
    if (input.bad() || (!input.eof() && input.fail())) {
        return {FileReadStatus::ioError, {}, true};
    }
    if (bytesRead == static_cast<std::streamsize>(contents.size())) {
        const int extraByte = input.peek();
        if (extraByte != std::char_traits<char>::eof()) {
            return {FileReadStatus::tooLarge, {}, true};
        }
        if (input.bad()) return {FileReadStatus::ioError, {}, true};
    }
    contents.resize(static_cast<std::size_t>(bytesRead));

    const auto root = JsonParser(contents).parse();
    std::uint64_t version = 0;
    if (!root.has_value() || root->kind != JsonValue::Kind::object ||
        !ReadUnsigned(Field(*root, "version"), version) ||
        version != RescueStore::currentVersion) {
        return {FileReadStatus::corrupt, {}, true};
    }
    const JsonValue* recordValue = Field(*root, "record");
    const JsonValue* recordsValue = Field(*root, "records");
    if (recordValue && recordsValue) return {FileReadStatus::corrupt, {}, true};
    if (recordsValue) {
        if (recordsValue->kind != JsonValue::Kind::array) {
            return {FileReadStatus::corrupt, {}, false};
        }
        if (recordsValue->array.size() > RescueStore::maxRecordCount) {
            return {FileReadStatus::tooLarge, {}, false};
        }
        FileReadResult result{FileReadStatus::valid, {}, false};
        result.records.reserve(recordsValue->array.size());
        for (const auto& value : recordsValue->array) {
            RescueRecord record;
            if (!ReadRecord(&value, record)) return {FileReadStatus::corrupt, {}, false};
            result.records.push_back(std::move(record));
        }
        return result;
    }
    if (!recordValue) {
        return {FileReadStatus::corrupt, {}, true};
    }
    if (recordValue->kind == JsonValue::Kind::nullValue) {
        return {FileReadStatus::valid, {}, true};
    }
    RescueRecord record;
    if (!ReadRecord(recordValue, record)) return {FileReadStatus::corrupt, {}, true};
    return {FileReadStatus::valid, {std::move(record)}, true};
}

std::filesystem::path::string_type AppendAscii(
    std::filesystem::path::string_type value, std::string_view suffix) {
    for (const char character : suffix) {
        value.push_back(static_cast<std::filesystem::path::value_type>(character));
    }
    return value;
}

std::filesystem::path SiblingPath(const std::filesystem::path& path, std::string_view suffix) {
    return path.parent_path() /
           std::filesystem::path(AppendAscii(path.filename().native(), suffix));
}

std::filesystem::path CorruptBackupPath(const std::filesystem::path& path,
                                        std::string_view suffix) {
    return path.parent_path() /
           std::filesystem::path(AppendAscii(path.stem().native(), suffix));
}

std::atomic_uint64_t gTempCounter = 0;

std::filesystem::path TempPath(const std::filesystem::path& path, std::int64_t now) {
    const auto counter = ++gTempCounter;
    const auto threadHash = std::hash<std::thread::id>{}(std::this_thread::get_id());
    return SiblingPath(path, ".tmp-" + std::to_string(now) + "-" +
                              std::to_string(threadHash) + "-" + std::to_string(counter));
}

bool BackupCorrupt(const std::filesystem::path& path, std::int64_t now) {
    const auto parent = path.parent_path();
    const auto prefix = AppendAscii(path.stem().native(), ".corrupt-");
    std::error_code directoryError;
    if (!std::filesystem::exists(parent.empty() ? std::filesystem::path(".") : parent,
                                 directoryError)) {
        return !directoryError;
    }
    if (directoryError) return false;

    // Keep one copy per corrupt source rather than renaming the source away or
    // creating a new backup on every frequently-called legacy load.
    const auto directory = parent.empty() ? std::filesystem::path(".") : parent;
    std::error_code iteratorError;
    std::filesystem::directory_iterator iterator(directory, iteratorError);
    if (iteratorError) return false;
    const std::filesystem::directory_iterator end;
    for (; iterator != end; iterator.increment(iteratorError)) {
        if (iteratorError) return false;
        const auto filename = iterator->path().filename().native();
        if (filename.rfind(prefix, 0) == 0) return true;
    }
    if (iteratorError) return false;

    const auto backup = CorruptBackupPath(
        path, ".corrupt-" + std::to_string(now) + ".json");
    std::error_code copyError;
    std::filesystem::copy_file(path, backup, std::filesystem::copy_options::none, copyError);
    return !copyError;
}

bool WriteAtomic(const std::filesystem::path& path, std::string_view contents,
                 std::int64_t now) {
    if (contents.size() > RescueStore::maxFileBytes) return false;

    const auto parent = path.parent_path();
    if (!parent.empty()) {
        std::error_code directoryError;
        std::filesystem::create_directories(parent, directoryError);
        if (directoryError) return false;
    }

    const auto temp = TempPath(path, now);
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
    HANDLE handle = CreateFileW(temp.c_str(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ,
                                nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    const BOOL flushed = FlushFileBuffers(handle);
    CloseHandle(handle);
    if (!flushed) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    const BOOL replaced = MoveFileExW(
        temp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
    if (!replaced) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    return true;
#else
    std::error_code renameError;
    std::filesystem::rename(temp, path, renameError);
    if (renameError) {
        std::error_code removeError;
        std::filesystem::remove(temp, removeError);
        return false;
    }
    return true;
#endif
}

bool SameRecord(const RescueRecord& lhs, const RescueRecord& rhs) noexcept {
    return lhs.windowHandle == rhs.windowHandle && lhs.processId == rhs.processId &&
           lhs.processCreationTime == rhs.processCreationTime && lhs.imagePath == rhs.imagePath;
}


} // namespace

RescueStore::RescueStore(std::filesystem::path filePath) : filePath_(std::move(filePath)) {}

RescueReadResult RescueStore::read() const {
    std::lock_guard lock(lock_);
    const FileReadResult result = ReadFile(filePath_);
    return {PublicStatus(result.status), result.records};
}

std::optional<RescueRecord> RescueStore::load(std::int64_t now) const {
    const auto records = loadAll(now);
    if (records.empty()) return std::nullopt;
    return records.front();
}

std::vector<RescueRecord> RescueStore::loadAll(std::int64_t now) const {
    std::lock_guard lock(lock_);
    const FileReadResult result = ReadFile(filePath_);
    if (result.status == FileReadStatus::corrupt) {
        // Keep the legacy empty-result contract, but never rename the source
        // away; maintenance can still inspect the original via read().
        BackupCorrupt(filePath_, now);
        return {};
    }
    if (result.status != FileReadStatus::valid) return {};
    return result.records;
}

bool RescueStore::upsert(RescueRecord record, std::int64_t now) {
    std::lock_guard lock(lock_);
    const FileReadResult result = ReadFile(filePath_);
    if (result.status == FileReadStatus::ioError || result.status == FileReadStatus::tooLarge) {
        return false;
    }
    if (result.status == FileReadStatus::corrupt) {
        // An unreadable file is not an empty store. Preserve it and refuse the
        // mutation rather than silently discarding unknown rescue records.
        BackupCorrupt(filePath_, now);
        return false;
    }
    std::vector<RescueRecord> records;
    bool legacyFormat = true;
    if (result.status == FileReadStatus::valid) {
        records = result.records;
        legacyFormat = result.legacyFormat;
    }
    record.updatedAt = now;
    const auto match = std::find_if(records.begin(), records.end(),
                                    [&](const RescueRecord& value) { return SameRecord(value, record); });
    if (match != records.end()) {
        *match = record;
    } else {
        if (records.size() >= RescueStore::maxRecordCount) return false;
        records.push_back(std::move(record));
    }
    return WriteAtomic(filePath_, Encode(records, legacyFormat && records.size() <= 1), now);
}

bool RescueStore::remove(const RescueRecord& record) {
    std::lock_guard lock(lock_);
    const FileReadResult result = ReadFile(filePath_);
    if (result.status == FileReadStatus::missing) return true;
    if (result.status == FileReadStatus::ioError) return false;
    if (result.status == FileReadStatus::corrupt) {
        const auto now = record.updatedAt > 0 ? record.updatedAt : 0;
        BackupCorrupt(filePath_, now);
        return false;
    }
    if (result.status == FileReadStatus::tooLarge) return false;
    const auto now = record.updatedAt > 0 ? record.updatedAt : 0;
    auto records = result.records;
    const auto oldSize = records.size();
    records.erase(std::remove_if(records.begin(), records.end(),
                                 [&](const RescueRecord& value) { return SameRecord(value, record); }),
                  records.end());
    if (records.size() == oldSize) return true;
    return WriteAtomic(filePath_, Encode(records, result.legacyFormat && records.size() <= 1), now);
}

} // namespace ledge::core
