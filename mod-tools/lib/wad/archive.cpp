#include <xxh3.h>

#include <cstdlib>
#include <cstring>
#include <error.hpp>
#include <io/file.hpp>
#include <wad/archive.hpp>
#include <numeric>
#include <unordered_map>
#include <fstream>

#ifdef __APPLE__
#    include <sys/clonefile.h>
#endif

using namespace lol;
using namespace lol::wad;

namespace {
    // The header identifies the archive's content: same entries, same checksum.
    // write_to_file and write_to_file_from_base both use it to skip a WAD that
    // is already up to date.
    auto make_header(Archive const& archive) -> TOC::latest_header_t {
        auto header = TOC::latest_header_t{
            .version = TOC::Version::latest(),
            .signature = archive.signature,
            .checksum = {},
            .desc_count = (std::uint32_t)archive.entries.size(),
        };
        auto version = TOC::Version::latest();
        XXH3_state_s hashstate = {};
        XXH3_64bits_reset(&hashstate);
        XXH3_64bits_update(&hashstate, &version, sizeof(version));
        for (auto const& [name, data] : archive.entries) {
            auto const checksum = data.checksum();
            XXH3_64bits_update(&hashstate, &name, sizeof(name));
            XXH3_64bits_update(&hashstate, &checksum, sizeof(checksum));
        }
        auto const hashdigest = XXH3_64bits_digest(&hashstate);
        static_assert(sizeof(header.checksum) == sizeof(hashdigest));
        std::memcpy((char*)&header.checksum, (char const*)&hashdigest, sizeof(header.checksum));
        return header;
    }

    auto is_up_to_date(fs::path const& path, TOC::latest_header_t const& header) -> bool {
        auto in = std::ifstream(path, std::ios::binary);
        auto old = TOC::latest_header_t{};
        return in.read((char*)&old, sizeof(old)) && std::memcmp(&old, &header, sizeof(old)) == 0;
    }
}

auto Archive::read_from_toc(io::Bytes src, TOC const& toc) -> Archive {
    lol_trace_func(lol_trace_var("{}", toc.entries.size()));
    auto descriptors_by_checksum = std::unordered_map<std::uint64_t, EntryData>{};
    descriptors_by_checksum.reserve(toc.entries.size());
    auto archive = Archive{};
    for (auto const& entry : toc.entries) {
        if (entry.loc.checksum) {
            if (auto old = descriptors_by_checksum.find(entry.loc.checksum); old != descriptors_by_checksum.end()) {
                archive.entries[entry.name] = old->second;
                continue;
            }
        }
        auto data = EntryData::from_loc(src, entry.loc);
        archive.entries[entry.name] = data;
        if (entry.loc.checksum) {
            descriptors_by_checksum[entry.loc.checksum] = data;
        }
    }
    archive.signature = toc.signature;
    return archive;
}

auto Archive::read_from_file(fs::path const& path) -> Archive {
    lol_trace_func(lol_trace_var("{}", path));
    auto src = io::Bytes::from_file(path);
    auto toc = TOC{};
    auto const toc_error = toc.read(src);
    lol_throw_if(toc_error);
    return read_from_toc(src, toc);
}

auto Archive::pack_from_directory(fs::path const& dir) -> Archive {
    lol_trace_func(lol_trace_var("{}", dir));
    auto archive = Archive{};
    for (auto const& dirent : fs::recursive_directory_iterator(dir)) {
        if (!dirent.is_regular_file()) continue;
        archive.add_from_directory(dirent.path(), dir);
    }
    return archive;
}

auto Archive::add_from_directory(fs::path const& path, fs::path const& dir) -> void {
    lol_trace_func(lol_trace_var("{}", path), lol_trace_var("{}", dir));
    auto name = hash::Xxh64::from_path(fs::relative(path, dir));
    auto data = EntryData::from_file(path);
    entries.insert_or_assign(name, data);
}

auto Archive::estimate_size() const noexcept -> std::size_t {
    auto estimate = sizeof(TOC::latest_header_t) + sizeof(TOC::latest_entry_t) * entries.size();
    for (auto const& [name, data] : entries) {
        estimate += data.bytes_size();
    }
    return estimate;
}

auto Archive::write_to_file(fs::path const& path) const -> void {
    lol_trace_func(lol_trace_var("{}", path));
    using HeaderT = TOC::latest_header_t;
    using EntryT = TOC::latest_entry_t;

    auto file = io::File::create(path);

    auto const new_header = make_header(*this);

    if (auto old_header = HeaderT{}; file.readsome(0, &old_header, sizeof(HeaderT)) == sizeof(HeaderT)) {
        if (std::memcmp(&old_header, &new_header, sizeof(HeaderT)) == 0) {
            return;
        }
    }

    // The file is rewritten in place. Invalidate its header first so that a
    // write cut short is never mistaken for an up-to-date file on the next run.
    if (file.size() >= sizeof(HeaderT)) {
        auto const blank = HeaderT{};
        file.write(0, &blank, sizeof(HeaderT));
    }

    auto toc_entries = std::vector<EntryT>{};
    toc_entries.reserve(entries.size());

    std::size_t data_cur = sizeof(HeaderT) + sizeof(EntryT) * entries.size();
    {
        // Order any potential reads by address, this guarantees sequential reads on any memory mapped files.
        auto entries_data = std::vector<std::pair<hash::Xxh64, EntryData>>();
        entries_data.reserve(entries.size());
        entries_data.insert(entries_data.end(), entries.begin(), entries.end());
        std::sort(entries_data.begin(), entries_data.end(), [](auto const& l, auto const& r) -> bool {
            return (std::uintptr_t)l.second.bytes_data() < (std::uintptr_t)r.second.bytes_data();
        });

        // Deduplicate data locations by checksum
        auto loc_by_checksum = std::unordered_map<std::uint64_t, EntryLoc>();
        loc_by_checksum.reserve(entries.size() * 2);

        // Write all entries data and generate TOC
        file.reserve(0, estimate_size());
        for (auto const& entry : entries_data) {
            auto loc = EntryLoc{};
            auto data = entry.second.into_optimal();
            auto checksum = data.checksum();
            if (auto j = loc_by_checksum.find(checksum); j != loc_by_checksum.end()) {
                loc = j->second;
            } else {
                loc = {
                    .type = data.type(),
                    .subchunk_count = data.subchunk_count(),
                    .subchunk_index = data.subchunk_index(),
                    .offset = data_cur,
                    .size = data.bytes_size(),
                    .size_decompressed = data.size_decompressed(),
                    .checksum = checksum,
                };
                lol_throw_if(loc.size >= 4 * io::GiB);
                lol_throw_if(loc.size_decompressed >= 4 * io::GiB);
                lol_throw_if(loc.offset >= 4 * io::GiB);
                file.write(data_cur, data.bytes_data(), data.bytes_size());
                loc_by_checksum.emplace_hint(j, checksum, loc);
                data_cur += loc.size;
            }
            toc_entries.push_back(EntryT{
                .name = entry.first,
                .offset = (std::uint32_t)loc.offset,
                .size = (std::uint32_t)loc.size,
                .size_decompressed = (std::uint32_t)loc.size_decompressed,
                .type = loc.type,
                .subchunk_count = loc.subchunk_count,
                .subchunk_index = loc.subchunk_index,
                .checksum = loc.checksum,
            });
        };
    }

    {
        // TOC entries MUST be sorted by name
        std::sort(toc_entries.begin(), toc_entries.end(), [](auto const& l, auto const& r) -> bool {
            return l.name < r.name;
        });
    }

    // Write TOC after header
    file.write(sizeof(HeaderT), toc_entries.data(), toc_entries.size() * sizeof(EntryT));

    // Write header
    file.write(0, &new_header, sizeof(HeaderT));

    // Trunc data
    file.resize(data_cur);
}

auto Archive::touch() -> void {
    // Order any potential reads by address, this guarantees sequential reads on any memory mapped files.
    auto entries = std::vector<std::pair<hash::Xxh64, EntryData>>();
    entries.reserve(entries.size());
    entries.insert(entries.end(), entries.begin(), entries.end());
    std::sort(entries.begin(), entries.end(), [](auto const& l, auto const& r) -> bool {
        return (std::uintptr_t)l.second.bytes_data() < (std::uintptr_t)r.second.bytes_data();
    });

    for (auto& [name, data] : entries) {
        data.touch();
    }
}

auto Archive::mark_optimal() -> void {
    for (auto& [name, data] : entries) {
        data.mark_optimal(true);
    }
}

auto Archive::write_to_file_from_base(fs::path const& path, fs::path const& base_path) const -> bool {
#ifndef __APPLE__
    return false;
#else
    lol_trace_func(lol_trace_var("{}", path), lol_trace_var("{}", base_path));
    using HeaderT = TOC::latest_header_t;
    using EntryT = TOC::latest_entry_t;

    auto ec = std::error_code{};
    if (!fs::is_regular_file(base_path, ec)) return false;
    auto const base_src = io::Bytes::from_file(base_path);
    auto base_toc = TOC{};
    if (base_toc.read(base_src) || base_toc.version != TOC::Version::latest()) return false;

    auto const header = make_header(*this);
    if (is_up_to_date(path, header)) return true;

    // The new table of contents may be longer than the game's and overwrite
    // the start of its data; game entries stored there are written again.
    auto const toc_end = sizeof(HeaderT) + sizeof(EntryT) * entries.size();
    auto base_by_name = std::unordered_map<std::uint64_t, EntryLoc>{};
    auto base_by_checksum = std::unordered_map<std::uint64_t, EntryLoc>{};
    base_by_name.reserve(base_toc.entries.size());
    base_by_checksum.reserve(base_toc.entries.size());
    for (auto const& entry : base_toc.entries) {
        if (!entry.loc.checksum || entry.loc.offset < toc_end) continue;
        base_by_name.emplace((std::uint64_t)entry.name, entry.loc);
        base_by_checksum.emplace(entry.loc.checksum, entry.loc);
    }
    auto const reusable = [](EntryLoc const& loc, EntryData const& data) {
        return loc.checksum == data.checksum() && loc.size == data.bytes_size() && loc.type == data.type() &&
               loc.subchunk_count == data.subchunk_count() && loc.subchunk_index == data.subchunk_index() &&
               loc.size_decompressed == data.size_decompressed();
    };

    auto tmp = path;
    tmp += ".clone";
    fs::create_directories(path.parent_path());
    fs::remove(tmp, ec);
    if (clonefile(base_path.c_str(), tmp.c_str(), 0) != 0) return false;

    try {
        auto toc_entries = std::vector<EntryT>{};
        toc_entries.reserve(entries.size());
        {
            auto file = io::File::create(tmp);
            auto data_cur = (std::size_t)base_src.size();
            auto appended_by_checksum = std::unordered_map<std::uint64_t, EntryLoc>{};
            for (auto const& [name, original] : entries) {
                auto loc = EntryLoc{};
                if (auto b = base_by_name.find((std::uint64_t)name); b != base_by_name.end() && reusable(b->second, original)) {
                    loc = b->second;
                } else if (auto c = base_by_checksum.find(original.checksum()); c != base_by_checksum.end() && reusable(c->second, original)) {
                    loc = c->second;
                } else {
                    auto const data = original.into_optimal();
                    auto const checksum = data.checksum();
                    if (auto j = appended_by_checksum.find(checksum); j != appended_by_checksum.end()) {
                        loc = j->second;
                    } else {
                        loc = {
                            .type = data.type(),
                            .subchunk_count = data.subchunk_count(),
                            .subchunk_index = data.subchunk_index(),
                            .offset = data_cur,
                            .size = data.bytes_size(),
                            .size_decompressed = data.size_decompressed(),
                            .checksum = checksum,
                        };
                        lol_throw_if(loc.size >= 4 * io::GiB);
                        lol_throw_if(loc.size_decompressed >= 4 * io::GiB);
                        lol_throw_if(loc.offset + loc.size >= 4 * io::GiB);
                        file.write(data_cur, data.bytes_data(), data.bytes_size());
                        appended_by_checksum.emplace(checksum, loc);
                        data_cur += loc.size;
                    }
                }
                toc_entries.push_back(EntryT{
                    .name = name,
                    .offset = (std::uint32_t)loc.offset,
                    .size = (std::uint32_t)loc.size,
                    .size_decompressed = (std::uint32_t)loc.size_decompressed,
                    .type = loc.type,
                    .subchunk_count = loc.subchunk_count,
                    .subchunk_index = loc.subchunk_index,
                    .checksum = loc.checksum,
                });
            }
            std::sort(toc_entries.begin(), toc_entries.end(), [](auto const& l, auto const& r) { return l.name < r.name; });
            file.write(sizeof(HeaderT), toc_entries.data(), toc_entries.size() * sizeof(EntryT));
            file.write(0, &header, sizeof(HeaderT));
            // Growing the file may reserve more than written.
            file.resize(data_cur);
        }
        fs::rename(tmp, path);
    } catch (...) {
        fs::remove(tmp, ec);
        throw;
    }
    return true;
#endif
}
