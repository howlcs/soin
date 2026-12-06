#include "modpkg.hpp"

#include <zstd.h>

#include <cstdint>
#include <cstring>
#include <fstream>
#include <stdexcept>
#include <string>
#include <vector>

// Format (little endian), as written by ltk_modpkg 0.12:
//   "_modpkg_" u32 version(1) u32 signature_size u32 chunk_count
//   signature bytes
//   u32 layer_count  { u32 name_len, name, i32 priority }
//   u32 path_count   { nul-terminated path }
//   u32 wad_count    { nul-terminated wad name }
//   padding to an 8-byte boundary
//   chunk_count x 61-byte records:
//     u64 path_hash, u64 data_offset, u8 compression (0 none, 1 zstd),
//     u64 compressed_size, u64 uncompressed_size, u64 compressed_checksum,
//     u64 uncompressed_checksum, u32 path_index, u32 layer_index, u32 wad_index

namespace {
    constexpr std::uint32_t NONE = 0xFFFFFFFFu;
    constexpr std::uint64_t MAX_CHUNK = 1ull << 31;  // 2 GiB per file, far above real mods

    struct Reader {
        std::ifstream in;
        std::uint64_t size = 0;

        void read(void* dst, std::size_t n) {
            if (!in.read(static_cast<char*>(dst), static_cast<std::streamsize>(n)))
                throw std::runtime_error("modpkg: unexpected end of file");
        }
        template <typename T>
        T get() {
            T v{};
            read(&v, sizeof(T));
            return v;  // macOS targets are little endian
        }
        std::string cstr() {
            std::string s;
            for (char c; in.get(c) && c != '\0';) {
                s.push_back(c);
                if (s.size() > 4096) throw std::runtime_error("modpkg: name too long");
            }
            if (!in) throw std::runtime_error("modpkg: unexpected end of file");
            return s;
        }
        std::uint64_t pos() { return static_cast<std::uint64_t>(in.tellg()); }
    };

    /// A name from the file must stay inside the folder it is unpacked into.
    void check_contained(std::string const& name) {
        if (name.empty()) throw std::runtime_error("modpkg: empty name");
        if (name.front() == '/' || name.front() == '\\' || name.find(':') != std::string::npos)
            throw std::runtime_error("modpkg: refusing path " + name);
        std::size_t start = 0;
        while (start <= name.size()) {
            auto end = name.find_first_of("/\\", start);
            if (end == std::string::npos) end = name.size();
            if (name.compare(start, end - start, "..") == 0 && end - start == 2)
                throw std::runtime_error("modpkg: refusing path " + name);
            start = end + 1;
        }
    }

    std::string json_escape(std::string const& s) {
        std::string out;
        for (unsigned char c : s) {
            if (c == '"' || c == '\\') { out += '\\'; out += static_cast<char>(c); }
            else if (c < 0x20) { char buf[8]; std::snprintf(buf, sizeof buf, "\\u%04x", c); out += buf; }
            else out += static_cast<char>(c);
        }
        return out;
    }
}

void lol::utility::modpkg_to_folder(std::filesystem::path const& src,
                                     std::filesystem::path const& dst,
                                     std::string const& display_name) {
    namespace fs = std::filesystem;
    Reader r;
    r.in.open(src, std::ios::binary);
    if (!r.in) throw std::runtime_error("modpkg: cannot open file");
    r.size = fs::file_size(src);

    char magic[8];
    r.read(magic, 8);
    if (std::memcmp(magic, "_modpkg_", 8) != 0) throw std::runtime_error("Not a .modpkg file");
    if (r.get<std::uint32_t>() != 1) throw std::runtime_error("Unsupported .modpkg version");
    auto signature_size = r.get<std::uint32_t>();
    auto chunk_count = r.get<std::uint32_t>();
    if (signature_size > r.size || static_cast<std::uint64_t>(chunk_count) * 61 > r.size)
        throw std::runtime_error("modpkg: corrupt header");
    r.in.seekg(signature_size, std::ios::cur);

    auto layer_count = r.get<std::uint32_t>();
    if (layer_count > 4096) throw std::runtime_error("modpkg: corrupt layer table");
    std::vector<std::string> layers;
    for (std::uint32_t i = 0; i < layer_count; ++i) {
        auto len = r.get<std::uint32_t>();
        if (len > 4096) throw std::runtime_error("modpkg: corrupt layer name");
        std::string name(len, '\0');
        r.read(name.data(), len);
        r.get<std::int32_t>();  // priority
        check_contained(name);
        layers.push_back(std::move(name));
    }

    auto path_count = r.get<std::uint32_t>();
    if (path_count > r.size) throw std::runtime_error("modpkg: corrupt path table");
    std::vector<std::string> paths;
    for (std::uint32_t i = 0; i < path_count; ++i) {
        auto p = r.cstr();
        for (auto& c : p) if (c == '\\') c = '/';
        check_contained(p);
        paths.push_back(std::move(p));
    }

    auto wad_count = r.get<std::uint32_t>();
    if (wad_count > r.size) throw std::runtime_error("modpkg: corrupt wad table");
    std::vector<std::string> wads;
    for (std::uint32_t i = 0; i < wad_count; ++i) {
        auto w = r.cstr();
        check_contained(w);
        wads.push_back(std::move(w));
    }

    auto p = r.pos();
    r.in.seekg(static_cast<std::streamoff>((8 - (p % 8)) % 8), std::ios::cur);

    struct Chunk {
        std::uint64_t offset, csize, usize;
        std::uint8_t compression;
        std::uint32_t path, layer, wad;
    };
    std::vector<Chunk> chunks;
    chunks.reserve(chunk_count);
    for (std::uint32_t i = 0; i < chunk_count; ++i) {
        Chunk c{};
        r.get<std::uint64_t>();  // path hash
        c.offset = r.get<std::uint64_t>();
        c.compression = r.get<std::uint8_t>();
        c.csize = r.get<std::uint64_t>();
        c.usize = r.get<std::uint64_t>();
        r.get<std::uint64_t>();  // compressed checksum
        r.get<std::uint64_t>();  // uncompressed checksum
        c.path = r.get<std::uint32_t>();
        c.layer = r.get<std::uint32_t>();
        c.wad = r.get<std::uint32_t>();
        chunks.push_back(c);
    }

    std::uint32_t base = NONE;
    for (std::uint32_t i = 0; i < layers.size(); ++i) {
        std::string lower = layers[i];
        for (auto& c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (lower == "base") base = i;
    }
    if (base == NONE) throw std::runtime_error("This .modpkg has no base layer");

    fs::create_directories(dst / "META");
    std::size_t written = 0;
    std::vector<char> raw, out;
    for (auto const& c : chunks) {
        if (c.layer != base) continue;
        if (c.path >= paths.size() || (c.wad != NONE && c.wad >= wads.size()))
            throw std::runtime_error("modpkg: chunk points outside its tables");
        if (c.csize > MAX_CHUNK || c.usize > MAX_CHUNK || c.offset > r.size || c.csize > r.size - c.offset)
            throw std::runtime_error("modpkg: chunk outside the file");

        raw.resize(c.csize);
        r.in.clear();
        r.in.seekg(static_cast<std::streamoff>(c.offset));
        r.read(raw.data(), raw.size());

        char const* data = raw.data();
        std::size_t data_size = raw.size();
        if (c.compression == 1) {
            out.resize(c.usize);
            auto n = ZSTD_decompress(out.data(), out.size(), raw.data(), raw.size());
            if (ZSTD_isError(n) || n != c.usize) throw std::runtime_error("modpkg: bad compressed chunk");
            data = out.data();
            data_size = out.size();
        } else if (c.compression != 0) {
            throw std::runtime_error("modpkg: unknown compression");
        } else if (c.csize != c.usize) {
            throw std::runtime_error("modpkg: size mismatch");
        }

        auto target = dst / "WAD";
        if (c.wad != NONE) target /= wads[c.wad];
        target /= paths[c.path];
        fs::create_directories(target.parent_path());
        std::ofstream f(target, std::ios::binary | std::ios::trunc);
        if (!f.write(data, static_cast<std::streamsize>(data_size)))
            throw std::runtime_error("modpkg: cannot write " + target.string());
        ++written;
    }
    if (written == 0) throw std::runtime_error("This .modpkg has no files in its base layer");

    std::ofstream info(dst / "META" / "info.json", std::ios::trunc);
    info << R"({"Name":")" << json_escape(display_name)
         << R"(","Author":"Unknown","Version":"1.0.0","Description":"Converted from .modpkg"})";
}
