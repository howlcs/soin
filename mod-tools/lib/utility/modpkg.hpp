#pragma once
#include <filesystem>

namespace lol::utility {
    /// Unpacks the "base" layer of a .modpkg (LeagueToolkit's mod format) into a
    /// mod folder: dst/META/info.json and dst/WAD/<wad>/<path>. Optional layers are
    /// left out, like the rest of the pipeline expects.
    void modpkg_to_folder(std::filesystem::path const& src,
                          std::filesystem::path const& dst,
                          std::string const& display_name);
}
