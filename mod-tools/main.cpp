#include <csignal>
#include <cstdio>
#include <error.hpp>
#include <fs.hpp>
#include <hash/dict.hpp>
#include <io/file.hpp>
#include <log.hpp>
#include <patcher/patcher.hpp>
#include <utility/cli.hpp>
#include <utility/modpkg.hpp>
#include <utility/riotcdn.hpp>
#include <utility/zip.hpp>
#include <wad/archive.hpp>
#include <wad/index.hpp>
#include <wad/repair.hpp>
#include <wad/skin_sounds.hpp>
#include <chrono>
#include <fstream>
#include <map>
#include <thread>
#include <unistd.h>
#include <unordered_set>

using namespace lol;

static auto FILTER_NONE(wad::Index::Map::const_reference i) noexcept -> bool { return false; }

static auto FILTER_TFT(wad::Index::Map::const_reference i) noexcept -> bool {
    static constexpr std::string_view BLOCKLIST[] = {"map21", "map22"};
    for (auto const& name : BLOCKLIST)
        if (name == i.first) return true;
    return false;
}

static auto is_wad(fs::path const& path) -> bool {
    auto filename = path.filename().generic_string();
    if (filename.ends_with(".wad") || filename.ends_with(".wad.client")) return true;
    if (fs::exists(path / "data")) return true;
    if (fs::exists(path / "data2")) return true;
    if (fs::exists(path / "levels")) return true;
    if (fs::exists(path / "assets")) return true;
    if (fs::exists(path / "assets")) return true;
    if (fs::exists(path / "OBSIDIAN_PACKED_MAPPING.txt")) return true;
    return false;
}

static auto mod_addwad(fs::path src, fs::path dst, fs::path game, bool noTFT, bool removeUNK) -> void {
    lol_trace_func(lol_trace_var("{}", src), lol_trace_var("{}", dst), lol_trace_var("{}", game));
    lol_throw_if(src.empty());
    lol_throw_if(dst.empty());
    lol_throw_if(!fs::exists(dst / "META" / "info.json"));

    auto mounted = wad::Mounted{src.filename()};
    if (fs::is_directory(src)) {
        mounted.archive = wad::Archive::pack_from_directory(src);
    } else {
        mounted.archive = wad::Archive::read_from_file(src);
    }

    if (!game.empty()) {
        logi("Indexing game wads");
        auto game_index = wad::Index::from_game_folder(game);
        lol_throw_if_msg(game_index.mounts.empty(), "Not a valid Game folder");
        game_index.remove_filter(noTFT ? FILTER_TFT : FILTER_NONE);

        logi("Rebasing");
        auto base = game_index.find_by_mount_name_or_overlap(mounted.name(), mounted.archive);
        lol_throw_if_msg(!base, "Failed to find base wad for: {}", mounted.name());
        if (removeUNK) {
            mounted.remove_unknown(*base);
        }
        mounted.remove_unmodified(*base);
        mounted.relpath = mounted.relpath.parent_path() / base->relpath.filename();
    } else {
        logw("No game folder selected, falling back to manual rename!");
        auto filename = mounted.relpath.filename().generic_string();
        if (!filename.ends_with(".wad.client")) {
            if (filename.ends_with(".wad")) {
                filename.append(".client");
            } else {
                filename.append(".wad.client");
            }
        }
    }

    mounted.archive.write_to_file(dst / "WAD" / mounted.relpath);
}

// Marks an imported mod whose .bin files were already repaired and whose skin
// sounds were already added against the installed game, so mkoverlay does not
// redo that work on every apply.
static constexpr auto PREPARED_MARKER = "soin.prepared";

static auto mod_copy(fs::path src, fs::path dst, fs::path game, bool noTFT, bool prepare = false) -> void {
    lol_trace_func(lol_trace_var("{}", src), lol_trace_var("{}", dst), lol_trace_var("{}", game));
    lol_throw_if(src.empty());
    lol_throw_if(dst.empty());
    lol_throw_if(!fs::exists(src / "META" / "info.json"));

    if (src == dst) {
        logi("Creating tmp directory");
        auto tmp = fs::tmp_dir{dst.generic_string() + ".tmp"};
        mod_copy(src, tmp.path, game, noTFT, prepare);

        logi("Removing original directory");
        fs::remove_all(src);

        logi("Moving tmp directory");
        tmp.move(src);
        return;
    }

    logi("Indexing mod wads");
    auto mod_index = wad::Index::from_mod_folder(src);

    if (!game.empty()) {
        logi("Indexing game wads");
        auto game_index = wad::Index::from_game_folder(game);
        lol_throw_if_msg(game_index.mounts.empty(), "Not a valid Game folder");
        game_index.remove_filter(noTFT ? FILTER_TFT : FILTER_NONE);

        logi("Rebasing wads");
        mod_index = mod_index.rebase_from_game(game_index);

        if (prepare) {
            auto game_paths = std::unordered_set<std::uint64_t>{};
            if (auto const repaired = wad::repair_outdated_bins(mod_index, game_index, game_paths)) {
                logi("Repaired {} outdated .bin file(s)", repaired);
            }
            wad::add_skin_sounds(mod_index, src, game_index, game);
        }
    }

    logi("Resolving conflicts");
    mod_index.resolve_conflicts(mod_index, false);

    if (fs::exists(dst)) {
        fs::remove_all(dst);
    }

    logi("Copying META files");
    // Recursive: newer mods ship subfolders like META/hashes/, which copy_file rejects.
    fs::create_directories(dst / "META");
    fs::copy(src / "META", dst / "META", fs::copy_options::recursive | fs::copy_options::overwrite_existing);
    fs::remove(dst / "META" / PREPARED_MARKER);
    if (prepare && !game.empty()) {
        io::File::create(dst / "META" / PREPARED_MARKER);
    }

    logi("Writing wads");
    fs::create_directories(dst);
    mod_index.write_to_directory(dst);
}

static auto mod_export(fs::path src, fs::path dst, fs::path game, bool noTFT) -> void {
    lol_trace_func(lol_trace_var("{}", src), lol_trace_var("{}", dst), lol_trace_var("{}", game));
    lol_throw_if(src.empty());
    lol_throw_if(dst.empty());
    lol_throw_if(!fs::exists(src / "META" / "info.json"));

    logi("Creating tmp directory");
    auto tmp = fs::tmp_dir{dst.generic_string() + ".tmp"};

    logi("Optimizing before zipping");
    mod_copy(src, tmp.path, game, noTFT);

    logi("Zipping mod");
    utility::zip(tmp.path, dst);
}

static auto mod_import(fs::path src, fs::path dst, fs::path game, bool noTFT) -> void {
    lol_trace_func(lol_trace_var("{}", src), lol_trace_var("{}", dst), lol_trace_var("{}", game));
    lol_throw_if(src.empty());
    lol_throw_if(dst.empty());

    logi("Creating tmp directory");
    auto tmp = fs::tmp_dir{dst.generic_string() + ".tmp"};

    if (is_wad(src)) {
        auto info_json = fmt::format(
            R"({{ "Author": "Unknown", "Description": "Imported from wad", "Name": "{}", "Version": "1.0.0" }})",
            wad::Mounted::make_name(src));
        auto info = io::File::create(tmp.path / "META" / "info.json");
        info.write(0, info_json.data(), info_json.size());
        mod_addwad(src, tmp.path, game, noTFT, false);
    } else if (auto filename = src.filename().generic_string();
               filename.ends_with(".zip") || filename.ends_with(".fantome")) {
        logi("Unzipping mod");
        utility::unzip(src, tmp.path);

        logi("Optimizing after unzipping");
        mod_copy(tmp.path, tmp.path, game, noTFT, true);
    } else if (fs::exists(src / "META" / "info.json")) {
        mod_copy(src, tmp.path, game, noTFT, true);
    } else {
        lol_throw_msg("Unsuported mod file!");
    }

    if (fs::exists(dst)) {
        logi("Remove existing mod");
        fs::remove_all(dst);
    }

    logi("Moving tmp directory");
    tmp.move(dst);
}

// Mods named in yielding give way quietly to any later mod that changes the
// same files (soin's language mods under a skin with its own voice lines).
// Mods named in winning override earlier mods that change the same files
// (the user picked them when soin asked). A conflict between two other mods
// prints "Conflict: <earlier> <later>" (their folder names) before failing.
static auto mod_mkoverlay(fs::path src, fs::path dst, fs::path game, fs::names mods, fs::names targets, bool noTFT, bool ignoreConflict,
                          fs::names yielding = {}, fs::names winning = {})
    -> void {
    lol_trace_func(lol_trace_var("{}", src), lol_trace_var("{}", dst), lol_trace_var("{}", game));
    lol_throw_if(src.empty());
    lol_throw_if(dst.empty());
    lol_throw_if(game.empty());

    logi("Indexing game");
    auto game_index = wad::Index::from_game_folder(game);
    lol_throw_if_msg(game_index.mounts.empty(), "Not a valid Game folder");
    game_index.remove_filter(noTFT ? FILTER_TFT : FILTER_NONE);

    auto blocked = std::unordered_set<hash::Xxh64>{};
    for (auto const& [_, mounted] : game_index.mounts) {
        auto subchunk_name = fs::path(mounted.relpath).replace_extension(".SubChunkTOC").generic_string();
        blocked.insert(hash::Xxh64(subchunk_name));
    }
    auto mod_queue = std::vector<wad::Index>{};
    auto mod_yields = std::vector<bool>{};
    auto yielding_names = std::unordered_set<std::string>{};
    for (auto const& name : yielding) yielding_names.insert(name.generic_string());
    auto winning_names = std::unordered_set<std::string>{};
    for (auto const& name : winning) winning_names.insert(name.generic_string());
    auto queue_names = std::vector<std::string>{};
    auto target_nums = std::vector<unsigned>{};
    for (auto const& target : targets) {
        auto value = target.generic_string();
        lol_throw_if_msg(value.empty() || value.find_first_not_of("0123456789") != std::string::npos,
                         "Invalid target skin number: {}", value);
        auto number = std::stoul(value);
        lol_throw_if_msg(number > 999, "Target skin number out of range: {}", number);
        target_nums.push_back((unsigned)number);
    }
    lol_throw_if_msg(!target_nums.empty() && target_nums.size() != std::distance(mods.begin(), mods.end()),
                     "A target skin number is required for every mod");

    // "Progress: <step> <done> <total>" lines on stdout, read by soin.
    auto const progress = [](char const* step, std::size_t done, std::size_t total) {
        fmt::print("Progress: {} {} {}\n", step, done, total);
        fflush(stdout);
    };
    auto const mod_total = (std::size_t)std::distance(mods.begin(), mods.end());

    logi("Reading mods");
    auto game_paths = std::unordered_set<std::uint64_t>{};
    auto mod_number = std::size_t{};
    auto mods_read = std::size_t{};
    for (auto const& mod_name : mods) {
        progress("reading", mods_read++, mod_total);
        auto const target_num = target_nums.empty() ? 0u : target_nums[mod_number++];
        auto mod_index = wad::Index::from_mod_folder(src / mod_name);
        for (auto& [path_, mounted] : mod_index.mounts) {
            std::erase_if(mounted.archive.entries, [&](auto const& kvp) { return blocked.contains(kvp.first); });
        }
        if (mod_index.mounts.empty()) {
            logw("Empty mod: {}", mod_index.name);
            continue;
        }

        // Imports made by this version did both steps already (see PREPARED_MARKER).
        if (!fs::exists(src / mod_name / "META" / PREPARED_MARKER)) {
            if (auto const repaired = wad::repair_outdated_bins(mod_index, game_index, game_paths)) {
                logi("Repaired {} outdated .bin file(s) in {}", repaired, mod_index.name);
            }

            // Rose-packaged skins (LeagueSkins 16.23+) don't ship the game's own sound banks, only a list
            // of them to copy from the player's game WADs. Without this they play with no sound.
            wad::add_skin_sounds(mod_index, src / mod_name, game_index, game);
        }

        if (target_num != 0) {
            wad::retarget_skin_bin(mod_index, game_index, target_num);
        }

        // We have to resolve any conflicts inside mod itself
        mod_index.resolve_conflicts(mod_index, ignoreConflict);

        // We try to resolve conflicts with other mods
        // A file a later mod ships unchanged from the game (skins carry copies
        // of the champion's own voice banks) must not undo a yielding mod.
        for (std::size_t i = 0; i != mod_queue.size(); ++i) {
            if (!mod_yields[i]) continue;
            for (auto& [_, mounted] : mod_index.mounts) {
                std::erase_if(mounted.archive.entries, [&](auto const& entry) {
                    auto yielded = false;
                    for (auto const& [__, own] : mod_queue[i].mounts) {
                        if (own.archive.entries.contains(entry.first)) yielded = true;
                    }
                    if (!yielded) return false;
                    for (auto const& [__, base] : game_index.mounts) {
                        auto const found = base.archive.entries.find(entry.first);
                        if (found == base.archive.entries.end()) continue;
                        return found->second.into_decompressed().checksum() ==
                               entry.second.into_decompressed().checksum();
                    }
                    return false;
                });
            }
        }
        auto const wins = winning_names.contains(mod_name.generic_string());
        for (std::size_t i = 0; i != mod_queue.size(); ++i) {
            try {
                mod_queue[i].resolve_conflicts(mod_index, ignoreConflict || mod_yields[i] || wins);
            } catch (std::exception const&) {
                fmt::print("Conflict: {} {}\n", queue_names[i], mod_name.generic_string());
                fflush(stdout);
                throw;
            }
        }
        mod_queue.push_back(std::move(mod_index));
        mod_yields.push_back(yielding_names.contains(mod_name.generic_string()));
        queue_names.push_back(mod_name.generic_string());
    }

    auto overlay_index = wad::Index{};
    logi("Merging mods");
    for (auto& mod_index : mod_queue) {
        overlay_index.add_overlay_mod(game_index, mod_index);
    }

    progress("reading", mod_total, mod_total);
    logi("Writing wads");
    fs::create_directories(dst);
    progress("writing", 0, overlay_index.mounts.size());
    overlay_index.write_to_directory(dst, game, [&](std::size_t done, std::size_t total) {
        progress("writing", done, total);
    });

    logi("Cleaning up stray wads");
    overlay_index.cleanup_in_directory(dst);
}

static auto mod_runoverlay(fs::path overlay, fs::path config_file, fs::path game, fs::names opts) -> void {
    lol_trace_func(lol_trace_var("{}", overlay), lol_trace_var("{}", config_file), lol_trace_var("{}", game));
    lol_throw_if(overlay.empty());
    lol_throw_if(config_file.empty());

    auto lock = new std::atomic_bool(false);
    auto thread = std::thread([lock] {
        setbuf(stdin, nullptr);
        for (;;) {
            int c = fgetc(stdin);
            if (c != '\n' && c != -1) continue;
            patcher::patch_log("runoverlay: shutdown requested (%s), patch_in_flight=%s",
                               c == -1 ? "stdin EOF" : "newline",
                               *lock ? "YES - waiting" : "no");
            // Abort requested (newline), or the parent dropped the pipe (EOF).
            // Either way, never tear down while a patch is in flight: the game
            // is suspended for that window, and a suspend count is not released
            // when the holder exits, so leaving now would freeze the game for
            // good. Wait for the patch to land.
            while (*lock) {
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            patcher::patch_log("runoverlay: exiting now");
            fflush(stdout);
            exit(0);
        }
    });
    thread.detach();

    fmtlog::setLogFile(stdout, false);
    patcher::patch_log("runoverlay: START overlay=%s game=%s", overlay.c_str(), game.c_str());
    auto old_msg = patcher::M_DONE;
    try {
        patcher::run(
            [lock, &old_msg](auto msg, char const* arg) {
                if (msg != old_msg) {
                    old_msg = msg;
                    fprintf(stdout, "Status: %s\n", patcher::STATUS_MSG[msg]);
                    fflush(stdout);
                    if (msg == patcher::M_PATCH || msg == patcher::M_NEED_SAVE) {
                        *lock = true;
                        if (arg && *arg) {
                            fprintf(stdout, "Config: %s\n", arg);
                            fflush(stdout);
                        }
                    } else if (*lock) {
                        *lock = false;
                    }
                }
                if (msg == patcher::M_WAIT_EXIT) {
                    if (arg && *arg) {
                        fprintf(stdout, "[DLL] %s\n", arg);
                        fflush(stdout);
                    }
                }
            },
            overlay,
            config_file,
            game,
            opts);
    } catch (patcher::PatcherAborted const&) {
        // nothing to see here, lol
        lol::error::stack().clear();
        return;
    } catch (...) {
        throw;
    }
}

// The language the game is installed in, from its one localized UI file
// (DATA/FINAL/UI.en_US.wad.client gives "en_US").
static auto game_locale(fs::path const& game) -> std::string {
    auto found = std::string{};
    for (auto const& entry : fs::directory_iterator(game / "DATA" / "FINAL")) {
        auto const name = entry.path().filename().generic_string();
        if (name.starts_with("UI.") && name.ends_with(".wad.client") && name.size() == 3 + 5 + 11) {
            lol_throw_if_msg(!found.empty(), "Several game languages are installed");
            found = name.substr(3, 5);
        }
    }
    lol_throw_if_msg(found.empty(), "Could not tell the game's language");
    return found;
}

static auto lower(std::string text) -> std::string {
    for (auto& c : text) c = (char)std::tolower((unsigned char)c);
    return text;
}

static auto write_info(fs::path const& dir, std::string const& name, std::string const& description) -> void {
    auto const json = fmt::format(
        R"({{ "Author": "soin", "Description": "{}", "Name": "{}", "Version": "1.0.0" }})", description, name);
    fs::create_directories(dir / "META");
    auto info = io::File::create(dir / "META" / "info.json");
    info.write(0, json.data(), json.size());
    io::File::create(dir / "META" / PREPARED_MARKER);
}

// Champion voices and the Summoner's Rift announcer in another language,
// fetched from Riot's servers, as a mod that plays them in place of the
// game's own. Each language's files hold the same paths, so they replace the
// installed language's files as they are. Files already fetched for an
// earlier version are kept when unchanged.
static auto voice_mod(std::string const& manifest_url, fs::path dst, fs::path game, std::string const& locale) -> void {
    lol_throw_if_msg(game.empty(), "Missing --game:");
    lol_throw_if_msg(dst.empty(), "Missing destination");
    lol_throw_if_msg(locale.size() != 5, "Missing --locale:");
    auto const installed = game_locale(game);
    lol_throw_if_msg(lower(installed) == lower(locale), "The game already speaks {}", locale);

    logi("Reading release manifest");
    auto const files = riotcdn::parse_manifest(riotcdn::http_get(manifest_url));

    auto const keys_path = dst / "META" / "soin.keys";
    auto keys = std::map<std::string, std::string>{};
    if (auto stream = std::ifstream(keys_path); stream) {
        for (std::string name, key; stream >> name >> key;) keys[name] = key;
    }

    auto const suffix = "." + locale + ".wad.client";
    auto jobs = std::vector<std::pair<riotcdn::File, fs::path>>{};
    auto wanted = std::map<std::string, std::string>{};
    for (auto const& file : files) {
        auto const path = fs::path(file.path);
        auto const folder = path.parent_path().generic_string();
        auto const name = path.filename().generic_string();
        if (!name.ends_with(suffix)) continue;
        auto const base = name.substr(0, name.size() - suffix.size());
        auto const champion = folder == "DATA/FINAL/Champions";
        auto const map = folder == "DATA/FINAL/Maps/Shipping" && (base == "Map11" || base == "Common");
        if (!champion && !map) continue;
        auto const target = base + "." + installed + ".wad.client";
        if (!fs::exists(game / folder / target)) continue;
        auto const key = riotcdn::content_key(file);
        wanted[target] = key;
        if (keys[target] == key && fs::exists(dst / "WAD" / target)) continue;
        jobs.emplace_back(file, dst / "WAD" / target);
    }
    lol_throw_if_msg(wanted.empty(), "Riot has no {} voices for this game", locale);

    fs::create_directories(dst / "WAD");
    // Files of champions that left the game, or of an earlier layout.
    for (auto const& entry : fs::directory_iterator(dst / "WAD")) {
        if (!wanted.contains(entry.path().filename().generic_string())) fs::remove_all(entry.path());
    }
    fs::remove(dst / "META" / "info.json");

    logi("Downloading {} files", jobs.size());
    auto shown = -1;
    auto save_keys = [&] {
        fs::create_directories(keys_path.parent_path());
        auto stream = std::ofstream(keys_path, std::ios::trunc);
        for (auto const& [name, key] : keys) stream << name << ' ' << key << '\n';
    };
    riotcdn::download(
        jobs,
        [&](std::uint64_t done, std::uint64_t total) {
            auto const step = total ? (int)(done * 1000 / total) : 1000;
            if (step == shown) return;
            shown = step;
            fmt::print("Progress: {} {}\n", done, total);
            fflush(stdout);
        },
        [&](std::size_t i) {
            keys[jobs[i].second.filename().generic_string()] = wanted[jobs[i].second.filename().generic_string()];
            save_keys();
        });
    for (auto it = keys.begin(); it != keys.end();) {
        it = wanted.contains(it->first) ? std::next(it) : keys.erase(it);
    }
    save_keys();
    write_info(dst, fmt::format("Voices ({})", locale), fmt::format("Champion voices and announcer in {}", locale));
}

// The game's font table names a font per family, then one per language for
// some languages. This mod makes the installed language use the fonts of
// another one, by renaming that language's entries to the installed one.
static constexpr const char* LATIN_FONTS[] = {
    "beaufortforlol-light.otf",   "beaufortforlol-regular.otf",      "beaufortforlol-medium.otf",
    "beaufortforlol-bold.otf",    "beaufortforlol-heavy.otf",        "beaufortforlol-lightitalic.otf",
    "beaufortforlol-italic.otf",  "beaufortforlol-mediumitalic.otf", "beaufortforlol-bolditalic.otf",
    "beaufortforlol-heavyitalic.otf", "spiegel-regular.otf",         "spiegel-semibold.otf",
    "spiegel-bold.otf",           "spiegel-regularitalic.otf",       "spiegel-semibolditalic.otf",
    "spiegel-bolditalic.otf",     "gillsansmtpro-medium.otf",        "arial.ttf",
    "arialbd.ttf",                "americana.ttf"};

static auto read_font_file(fs::path const& path) -> wad::EntryData {
    auto stream = std::ifstream(path, std::ios::binary);
    lol_throw_if_msg(!stream, "Could not read {}", path.generic_string());
    auto data = std::vector<char>(std::istreambuf_iterator<char>(stream), {});
    lol_throw_if_msg(data.size() < 12, "{} is not a font", path.generic_string());
    auto const magic = std::string(data.data(), 4);
    lol_throw_if_msg(magic != std::string("\0\1\0\0", 4) && magic != "OTTO" && magic != "true",
                     "{} is not a .ttf or .otf font", path.generic_string());
    return wad::EntryData::from_raw(io::Bytes::from_vector(std::move(data)), 0);
}

// Draws the game's Latin text with fonts of one's own: the regular file for
// light, regular and medium weights, the bold one (or the regular one) for
// the heavier ones.
static auto custom_font_mod(fs::path dst, fs::path game, fs::path regular, fs::path bold) -> void {
    lol_throw_if_msg(game.empty(), "Missing --game:");
    lol_throw_if_msg(dst.empty() || regular.empty(), "Missing destination or --regular:");
    auto const archive = wad::Archive::read_from_file(game / "DATA" / "FINAL" / "UI.wad.client");
    auto const plain = read_font_file(regular);
    auto const heavy = bold.empty() ? plain : read_font_file(bold);

    auto tmp = fs::tmp_dir{dst.generic_string() + ".tmp"};
    write_info(tmp.path, "Fonts (custom)", fmt::format("Game text drawn with {}", regular.filename().generic_string()));
    auto mod = wad::Archive{};
    for (auto const* name : LATIN_FONTS) {
        auto const path = hash::Xxh64(std::string("assets/ux/fonts/") + name);
        if (!archive.entries.contains(path)) continue;
        auto const text = std::string(name);
        auto const is_bold = text.find("bold") != std::string::npos || text.find("heavy") != std::string::npos ||
                             text == "arialbd.ttf";
        mod.entries.emplace(path, is_bold ? heavy : plain);
    }
    fs::create_directories(tmp.path / "WAD");
    mod.write_to_file(tmp.path / "WAD" / "UI.wad.client");
    if (fs::exists(dst)) fs::remove_all(dst);
    tmp.move(dst);
}

static auto font_mod(std::string const& locale, fs::path dst, fs::path game) -> void {
    lol_throw_if_msg(game.empty(), "Missing --game:");
    lol_throw_if_msg(dst.empty(), "Missing destination");
    auto const from = lower(locale);
    auto const to = lower(game_locale(game));
    lol_throw_if_msg(from.size() != 5 || from == to, "Bad font language: {}", locale);

    auto const archive = wad::Archive::read_from_file(game / "DATA" / "FINAL" / "UI.wad.client");
    auto const found = archive.entries.find(hash::Xxh64("ux/fonts"));
    lol_throw_if_msg(found == archive.entries.end(), "The game's font table was not found");
    auto const bytes = found->second.into_decompressed().bytes();
    auto table = std::string(bytes.data(), bytes.size());
    lol_throw_if_msg(!table.starts_with("PROP"), "The game's font table has an unknown format");

    auto replace = [&](std::string const& a, std::string const& b) {
        auto const key = std::string("\x05\x00", 2) + a;
        auto const with = std::string("\x05\x00", 2) + b;
        auto count = 0;
        for (auto at = table.find(key); at != std::string::npos; at = table.find(key, at + with.size())) {
            table.replace(at, key.size(), with);
            ++count;
        }
        return count;
    };
    // Entries for the installed language would come first; park them.
    replace(to, "xx_xx");
    lol_throw_if_msg(replace(from, to) == 0, "The game has no {} fonts", locale);

    auto tmp = fs::tmp_dir{dst.generic_string() + ".tmp"};
    write_info(tmp.path, fmt::format("Fonts ({})", locale), fmt::format("Game text drawn with the {} fonts", locale));
    auto mod = wad::Archive{};
    mod.entries.emplace(hash::Xxh64("ux/fonts"),
                        wad::EntryData::from_raw(io::Bytes::from_vector(std::vector<char>(table.begin(), table.end())), 0));

    // The game does not always pick the variant by language, so the Latin
    // fonts themselves become the Chinese client's main font (the one its font
    // table names for nearly every family in zh_cn).
    if (from == "zh_cn") {
        auto const chinese = archive.entries.find(hash::Xxh64("assets/ux/fonts/fzdhtk.ttf"));
        lol_throw_if_msg(chinese == archive.entries.end(), "The Chinese font is missing from the game");
        auto const font = chinese->second.into_decompressed();
        auto replaced = 0;
        for (auto const* name : LATIN_FONTS) {
            auto const path = hash::Xxh64(std::string("assets/ux/fonts/") + name);
            if (!archive.entries.contains(path)) continue;
            mod.entries.emplace(path, font);
            ++replaced;
        }
        logi("Replaced {} font files", replaced);
    }
    fs::create_directories(tmp.path / "WAD");
    mod.write_to_file(tmp.path / "WAD" / "UI.wad.client");
    if (fs::exists(dst)) fs::remove_all(dst);
    tmp.move(dst);
}

static auto help(fs::path cmd) -> void {
    lol_trace_func(
        "addwad <src> <dst> --game:<path> --noTFT --removeUNK",
        "copy <src> <dst> --game:<path> --noTFT",
        "export <src> <dst> --game:<path> --noTFT",
        "import <src> <dst> --game:<path> --noTFT",
        "mkoverlay <modsdir> <overlay> --game:<path> --mods:<name1>/<name2>/<name3>... --targets:<0>/<skinNum>/... --noTFT --ignoreConflict --yielding:<name>/... --winning:<name>/...",
        "checkgame <game folder>",
        "runoverlay <overlay> <configfile> --game:<path> --opts:<none/configless>...",
        "modpkg <src.modpkg> <dstdir> --name:<display name>",
        "voices <manifest url> <dstdir> --locale:<ko_KR> --game:<path>",
        "fonts <locale> <dstdir> --game:<path>",
        "fonts custom <dstdir> --regular:<font file> --bold:<font file> --game:<path>",
        "help");
    lol_throw_msg("Bad command: {}", cmd);
}

int main(int argc, char** argv) {
    // Don't let a broken stdout pipe (parent reader thread exited, etc.) kill us
    // with SIGPIPE — make writes return EPIPE instead. Without this, fprintf to
    // a closed pipe terminates the process by signal, surfacing in Tauri as
    // "Patcher exited unexpectedly (code -1)". Use sigaction (not std::signal)
    // because std::signal's behavior is unspecified on macOS w.r.t. threads.
    {
        struct sigaction sa = {};
        sa.sa_handler = SIG_IGN;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGPIPE, &sa, nullptr);
    }

    // Patching freezes the game with task_suspend. A suspend count is not
    // released when the holder dies, so being terminated mid-patch would leave
    // the game frozen for good — thaw it before going away.
    {
        struct sigaction sa = {};
        sa.sa_handler = [](int sig) {
            patcher::emergency_resume();
            _exit(128 + sig);
        };
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = 0;
        sigaction(SIGTERM, &sa, nullptr);
        sigaction(SIGINT, &sa, nullptr);
        sigaction(SIGHUP, &sa, nullptr);
    }

    utility::set_binary_io();
    fmtlog::setHeaderPattern("[{l}] ");
    fmtlog::setLogFile(stdout, false);
    lol::init_logging_thread();
    try {
        fs::path exe, cmd, src, dst;
        auto flags = utility::argv_parse(utility::argv_fix(argc, argv), exe, cmd, src, dst);
        // soin installs this binary as a root helper that may run only the
        // patcher. Everything else (unzipping, parsing and writing mods) must
        // stay with the user.
        if (geteuid() == 0) {
            lol_throw_if_msg(cmd != "runoverlay", "Refusing to run {} as root", cmd);
            lol_throw_if_msg(!src.is_absolute() || !fs::is_directory(src),
                             "Overlay must be an existing absolute directory");
        }
        if (cmd == "addwad") {
            mod_addwad(src, dst, flags["--game:"], flags.contains("--noTFT"), flags.contains("--removeUNK"));
        } else if (cmd == "copy") {
            mod_copy(src, dst, flags["--game:"], flags.contains("--noTFT"));
        } else if (cmd == "export") {
            mod_export(src, dst, flags["--game:"], flags.contains("--noTFT"));
        } else if (cmd == "import") {
            mod_import(src, dst, flags["--game:"], flags.contains("--noTFT"));
        } else if (cmd == "mkoverlay") {
            mod_mkoverlay(src,
                          dst,
                          flags["--game:"],
                          flags["--mods:"],
                          flags["--targets:"],
                          flags.contains("--noTFT"),
                          flags.contains("--ignoreConflict"),
                          flags["--yielding:"],
                          flags["--winning:"]);
        } else if (cmd == "modpkg") {
            utility::modpkg_to_folder(src, dst, flags["--name:"].empty() ? src.stem().string() : flags["--name:"].string());
        } else if (cmd == "voices") {
            voice_mod(src.generic_string(), dst, flags["--game:"], flags["--locale:"].generic_string());
        } else if (cmd == "fonts" && src == "custom") {
            custom_font_mod(dst, flags["--game:"], flags["--regular:"], flags["--bold:"]);
        } else if (cmd == "fonts") {
            font_mod(src.generic_string(), dst, flags["--game:"]);
        } else if (cmd == "checkgame") {
            patcher::check(src);
            fmt::print("Supported: {}\n", src.generic_string());
        } else if (cmd == "runoverlay") {
            mod_runoverlay(src, dst, flags["--game:"], flags["--opts:"]);
        } else {
            help(cmd);
        }
        logi("Done!");
    } catch (std::exception const& error) {
        fmtlog::poll(true);
        fflush(stdout);

        fmt::print(stderr, "backtrace: {}\nerror: {}\n", lol::error::stack_trace(), error);
        fflush(stderr);
        return EXIT_FAILURE;
    }

    fmtlog::poll(true);
    fflush(stdout);
    return EXIT_SUCCESS;
}
