#pragma once
#include <cstdint>
#include <fs.hpp>
#include <functional>
#include <string>
#include <utility>
#include <vector>

// Files of the game as Riot's own patcher gets them: a release manifest lists
// each file as zstd chunks stored in bundles on Riot's CDN.
namespace lol::riotcdn {
    struct Chunk {
        std::uint64_t bundle;
        std::uint32_t offset;
        std::uint32_t compressed;
        std::uint32_t size;
    };

    struct File {
        std::string path;
        std::uint64_t size;
        std::vector<Chunk> chunks;
    };

    auto http_get(std::string const& url, std::uint64_t offset = 0, std::uint64_t length = 0) -> std::vector<char>;

    auto parse_manifest(std::vector<char> const& data) -> std::vector<File>;

    // Writes each file to its destination (through a .part file, so a cut
    // download never leaves a broken file), several at a time. progress gets
    // bytes done and total; finished gets the index of each file written.
    // Both are called one at a time.
    auto download(std::vector<std::pair<File, fs::path>> const& jobs,
                  std::function<void(std::uint64_t, std::uint64_t)> const& progress,
                  std::function<void(std::size_t)> const& finished) -> void;

    // Identifies a file's content: the same chunks make the same file.
    auto content_key(File const& file) -> std::string;
}
