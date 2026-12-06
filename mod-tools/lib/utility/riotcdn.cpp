#include "riotcdn.hpp"

#include <curl/curl.h>
#include <zstd.h>

#include <atomic>
#include <cstring>
#include <error.hpp>
#include <fstream>
#include <map>
#include <mutex>
#include <thread>
#include <unordered_map>

using namespace lol;
using namespace lol::riotcdn;

namespace {
    constexpr auto BUNDLE_URL = "https://lol.dyn.riotcdn.net/channels/public/bundles/{:016X}.bundle";

    auto write_body(char* data, std::size_t size, std::size_t count, void* user) -> std::size_t {
        auto& out = *static_cast<std::vector<char>*>(user);
        out.insert(out.end(), data, data + size * count);
        return size * count;
    }

    // A flatbuffer reader for the manifest body: tables, vectors and strings.
    struct Flat {
        std::vector<char> const& b;

        template <typename T>
        auto get(std::size_t pos) const -> T {
            lol_throw_if_msg(pos + sizeof(T) > b.size(), "Manifest is truncated");
            T value;
            std::memcpy(&value, b.data() + pos, sizeof(T));
            return value;
        }

        // Position of field i of the table at pos, or 0 when it is absent.
        auto field(std::size_t table, unsigned i) const -> std::size_t {
            auto const vtable = table - get<std::int32_t>(table);
            auto const vsize = get<std::uint16_t>(vtable);
            if (4 + 2 * i >= vsize) return 0;
            auto const off = get<std::uint16_t>(vtable + 4 + 2 * i);
            return off ? table + off : 0;
        }

        template <typename T>
        auto scalar(std::size_t table, unsigned i) const -> T {
            auto const pos = field(table, i);
            return pos ? get<T>(pos) : T{};
        }

        auto deref(std::size_t pos) const -> std::size_t { return pos + get<std::uint32_t>(pos); }

        auto string(std::size_t table, unsigned i) const -> std::string {
            auto const pos = field(table, i);
            if (!pos) return {};
            auto const at = deref(pos);
            auto const n = get<std::uint32_t>(at);
            lol_throw_if_msg(at + 4 + n > b.size(), "Manifest is truncated");
            return std::string(b.data() + at + 4, n);
        }

        auto tables(std::size_t table, unsigned i) const -> std::vector<std::size_t> {
            auto out = std::vector<std::size_t>{};
            auto const pos = field(table, i);
            if (!pos) return out;
            auto const at = deref(pos);
            auto const n = get<std::uint32_t>(at);
            out.reserve(n);
            for (std::uint32_t k = 0; k != n; ++k) out.push_back(deref(at + 4 + 4 * k));
            return out;
        }

        auto u64s(std::size_t table, unsigned i) const -> std::vector<std::uint64_t> {
            auto out = std::vector<std::uint64_t>{};
            auto const pos = field(table, i);
            if (!pos) return out;
            auto const at = deref(pos);
            auto const n = get<std::uint32_t>(at);
            out.reserve(n);
            for (std::uint32_t k = 0; k != n; ++k) out.push_back(get<std::uint64_t>(at + 4 + 8 * k));
            return out;
        }
    };
}

auto riotcdn::http_get(std::string const& url, std::uint64_t offset, std::uint64_t length) -> std::vector<char> {
    static std::once_flag once;
    std::call_once(once, [] { curl_global_init(CURL_GLOBAL_DEFAULT); });

    auto last = std::string{};
    for (int attempt = 0; attempt != 7; ++attempt) {
        auto body = std::vector<char>{};
        auto* curl = curl_easy_init();
        lol_throw_if_msg(!curl, "Could not start a download");
        auto range = length ? fmt::format("{}-{}", offset, offset + length - 1) : std::string{};
        curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
        if (length) curl_easy_setopt(curl, CURLOPT_RANGE, range.c_str());
        curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
        curl_easy_setopt(curl, CURLOPT_FAILONERROR, 1L);
        curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 20L);
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, 1024L);
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, 30L);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_body);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body);
        auto const result = curl_easy_perform(curl);
        long code = 0;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &code);
        curl_easy_cleanup(curl);
        if (result == CURLE_OK) {
            if (length && code == 200 && body.size() >= offset + length) {
                // The server sent the whole file instead of the range.
                return std::vector<char>(body.begin() + offset, body.begin() + offset + length);
            }
            if (!length || body.size() == length) return body;
            last = fmt::format("got {} bytes instead of {}", body.size(), length);
        } else {
            last = fmt::format("{} (HTTP {})", curl_easy_strerror(result), code);
        }
        // Network hiccups (VPN reconnects, Wi-Fi changes) last a few seconds.
        std::this_thread::sleep_for(std::chrono::seconds(std::min(2 << attempt, 30)));
    }
    lol_throw_msg("Download failed: {}", last);
}

auto riotcdn::parse_manifest(std::vector<char> const& data) -> std::vector<File> {
    lol_throw_if_msg(data.size() < 28 || std::memcmp(data.data(), "RMAN", 4) != 0, "Not a release manifest");
    auto header = Flat{data};
    auto const offset = header.get<std::uint32_t>(8);
    auto const length = header.get<std::uint32_t>(12);
    auto const body_size = header.get<std::uint32_t>(24);
    lol_throw_if_msg((std::uint64_t)offset + length > data.size(), "Manifest is truncated");

    auto body = std::vector<char>(body_size);
    auto const got = ZSTD_decompress(body.data(), body.size(), data.data() + offset, length);
    lol_throw_if_msg(ZSTD_isError(got) || got != body_size, "Manifest could not be decompressed");

    auto const f = Flat{body};
    auto const root = f.deref(0);

    auto chunks = std::unordered_map<std::uint64_t, Chunk>{};
    for (auto bundle : f.tables(root, 0)) {
        auto const id = f.scalar<std::uint64_t>(bundle, 0);
        auto at = std::uint32_t{};
        for (auto chunk : f.tables(bundle, 1)) {
            auto const compressed = f.scalar<std::uint32_t>(chunk, 1);
            chunks[f.scalar<std::uint64_t>(chunk, 0)] = Chunk{id, at, compressed, f.scalar<std::uint32_t>(chunk, 2)};
            at += compressed;
        }
    }

    auto dirs = std::unordered_map<std::uint64_t, std::pair<std::uint64_t, std::string>>{};
    for (auto dir : f.tables(root, 3)) {
        dirs[f.scalar<std::uint64_t>(dir, 0)] = {f.scalar<std::uint64_t>(dir, 1), f.string(dir, 2)};
    }
    auto full_path = [&](std::uint64_t dir, std::string name) {
        for (int depth = 0; dir && depth != 64; ++depth) {
            auto const found = dirs.find(dir);
            if (found == dirs.end()) break;
            if (!found->second.second.empty()) name = found->second.second + "/" + name;
            dir = found->second.first;
        }
        return name;
    };

    auto files = std::vector<File>{};
    for (auto file : f.tables(root, 2)) {
        auto out = File{full_path(f.scalar<std::uint64_t>(file, 1), f.string(file, 3)),
                        f.scalar<std::uint32_t>(file, 2),
                        {}};
        for (auto id : f.u64s(file, 7)) {
            auto const found = chunks.find(id);
            lol_throw_if_msg(found == chunks.end(), "Manifest lists an unknown chunk for {}", out.path);
            out.chunks.push_back(found->second);
        }
        files.push_back(std::move(out));
    }
    return files;
}

auto riotcdn::content_key(File const& file) -> std::string {
    auto key = std::uint64_t{0xcbf29ce484222325};
    for (auto const& chunk : file.chunks) {
        for (auto value : {chunk.bundle, (std::uint64_t)chunk.offset, (std::uint64_t)chunk.size}) {
            key = (key ^ value) * 0x100000001b3;
        }
    }
    return fmt::format("{:016x}-{}", key, file.size);
}

auto riotcdn::download(std::vector<std::pair<File, fs::path>> const& jobs,
                       std::function<void(std::uint64_t, std::uint64_t)> const& progress,
                       std::function<void(std::size_t)> const& finished) -> void {
    auto total = std::uint64_t{};
    for (auto const& [file, _] : jobs) total += file.size;
    auto done = std::atomic<std::uint64_t>{};
    auto next = std::atomic<std::size_t>{};
    auto failure = std::string{};
    auto lock = std::mutex{};

    auto report = [&](std::uint64_t bytes) {
        auto const now = done += bytes;
        auto guard = std::lock_guard{lock};
        progress(now, total);
    };

    auto work = [&] {
        for (;;) {
            auto const i = next++;
            if (i >= jobs.size()) return;
            {
                auto guard = std::lock_guard{lock};
                if (!failure.empty()) return;
            }
            auto const& [file, dst] = jobs[i];
            try {
                auto out = std::vector<char>(file.size);
                auto at = std::size_t{};
                // One request per run of chunks that sit back to back in a bundle.
                for (std::size_t c = 0; c != file.chunks.size();) {
                    auto const& first = file.chunks[c];
                    auto end = c + 1;
                    auto length = std::uint64_t{first.compressed};
                    while (end != file.chunks.size() && file.chunks[end].bundle == first.bundle &&
                           file.chunks[end].offset == first.offset + length) {
                        length += file.chunks[end++].compressed;
                    }
                    auto const raw = http_get(fmt::format(BUNDLE_URL, first.bundle), first.offset, length);
                    auto pos = std::size_t{};
                    for (; c != end; ++c) {
                        auto const& chunk = file.chunks[c];
                        lol_throw_if_msg(at + chunk.size > out.size(), "Chunk overflows {}", file.path);
                        auto const got = ZSTD_decompress(out.data() + at, chunk.size, raw.data() + pos, chunk.compressed);
                        lol_throw_if_msg(ZSTD_isError(got) || got != chunk.size, "Bad chunk in {}", file.path);
                        at += chunk.size;
                        pos += chunk.compressed;
                        report(chunk.size);
                    }
                }
                lol_throw_if_msg(at != out.size(), "{} is incomplete", file.path);
                fs::create_directories(dst.parent_path());
                auto part = dst;
                part += ".part";
                {
                    auto stream = std::ofstream(part, std::ios::binary | std::ios::trunc);
                    stream.write(out.data(), (std::streamsize)out.size());
                    lol_throw_if_msg(!stream.good(), "Could not write {}", part.generic_string());
                }
                fs::rename(part, dst);
                auto guard = std::lock_guard{lock};
                finished(i);
            } catch (std::exception const& error) {
                auto guard = std::lock_guard{lock};
                if (failure.empty()) failure = error.what();
                return;
            }
        }
    };

    auto threads = std::vector<std::thread>{};
    for (int t = 0; t != 8; ++t) threads.emplace_back(work);
    for (auto& thread : threads) thread.join();
    lol_throw_if_msg(!failure.empty(), "{}", failure);
}
