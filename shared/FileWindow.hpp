#pragma once

#ifdef _WIN32
#include <windows.h>
#endif

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <cstdint>
#include <string>
#include <vector>

// Both native lists display one overlapping window. The backend owns file
// identity, ordering and the snapshot. All indices here are zero-based.
namespace fulcrum::files {
using Clock = std::chrono::steady_clock;
inline long long micros(Clock::time_point start) {
  return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - start).count();
}

inline bool explicit_find(std::string const& text) {
  auto first = text.find_first_not_of(" \t");
  return first != text.npos && text.size() > first + 5 &&
      (text[first] == 'f' || text[first] == 'F') &&
      (text[first+1] == 'i' || text[first+1] == 'I') &&
      (text[first+2] == 'n' || text[first+2] == 'N') &&
      (text[first+3] == 'd' || text[first+3] == 'D') && text[first+4] == ' ' &&
      text.find_first_not_of(" \t", first+5) != text.npos;
}

struct Page {
  std::string token;
  int base{}, count{};
  bool busy{}, failed{};
  long long backend_us{}, rpc_us{};

  void report(Clock::time_point start, char const* event = "load") const {
    // Only the isolated accessibility run writes numeric latency samples.
    auto render = micros(start);
#ifdef _WIN32
    wchar_t enabled[4]{};
    if (::GetEnvironmentVariableW(L"FULCRUM_V3_EVIDENCE", enabled, 4) != 1 || enabled[0] != L'1') return;
    auto size = ::GetEnvironmentVariableW(L"FULCRUM_DATA_DIR", nullptr, 0);
    if (size < 2) return;
    std::wstring dir(size, L'\0');
    if (::GetEnvironmentVariableW(L"FULCRUM_DATA_DIR", dir.data(), size) != size-1) return;
    dir.resize(size-1);
#else
    if (!std::getenv("FULCRUM_V3_EVIDENCE")) return;
    auto dir = std::getenv("FULCRUM_DATA_DIR");
    if (!dir || !*dir) return;
#endif
    std::ofstream out(std::filesystem::path(dir) / "navigation.tsv", std::ios::app);
    bool load = event[0] == 'l';
    out << event << '\t' << base << '\t' << (load ? backend_us : 0)
        << '\t' << (load ? rpc_us : 0) << '\t' << render << '\n';
  }

  template<class Api>
  auto fetch(Api& api, std::string const& text, std::string const& cursor, int position) {
    if (!explicit_find(text)) return api.search(text).get();
    auto start = Clock::now();
    auto rows = api.file_window(text, cursor, position).get();
    auto const& h = rows.at(0);
    token = h.at(1);
    base = std::stoi(h.at(2));
    count = std::stoi(h.at(3));
    busy = h.at(4) == "busy";
    failed = h.at(4) == "error";
    backend_us = std::stoll(h.at(5));
    rpc_us = (std::max)(0LL, micros(start) - backend_us);
    rows.erase(rows.begin());
    return rows;
  }
};

struct Navigation {
  static constexpr int home = -1000000000, end = 1000000000;
  Page page;
  // Keep a replacement cursor separate from the list the user is
  // navigating. Publish deletions once the replacement is complete.
  std::string staged;
  bool stage_refresh(Page const& next) {
    if (next.busy && next.count < page.count) {
      staged = next.token;
      return true;
    }
    staged.clear();
    return false;
  }
  int wanted{-2}; // -2 follows selection, -1 follows the growing tail.
  bool pinned{}, loading{}, dirty{};
  bool active() const { return !page.token.empty(); }
  int position(int selected) const {
    if (wanted == -1) return -1;
    return wanted >= 0 ? wanted : page.base + (std::max)(0, selected);
  }
  void move(int selected, int delta) {
    if (!staged.empty()) {
      dirty = true;
      staged.clear();
    }
    pinned = delta != home;
    auto current = position(selected);
    if (current < 0) current = (std::max)(0, page.count-1);
    wanted = delta == home ? 0 : delta == end ? -1 : (std::max)(0, current+delta);
  }
  // A local move costs no RPC. Keep a pending destination across rapid
  // repeats, even when a speculative request returns behind the keyboard.
  int resolve(int size) {
    if (!page.count && !page.busy) wanted = -2;
    if (wanted == -2 || !page.count) return -1;
    int last = page.count-1;
    int global = wanted == -1 ? last : (std::min)(last, wanted);
    if (global < page.base || global >= page.base+size) return -1;
    if (!page.busy || (wanted >= 0 && wanted <= last)) wanted = -2;
    return global-page.base;
  }
  bool near_edge(int index, int size) const {
    return (index < 12 && page.base > 0) ||
        (index >= size-12 && page.base+size < page.count);
  }
  std::string label(int index) const {
    if (!page.count) return page.failed ? "!" : "";
    return std::to_string(page.base + (std::max)(index,0) + 1) + " / " +
        std::to_string(page.count) + (page.busy ? "+" : page.failed ? " !" : "");
  }
};
}  // namespace fulcrum::files
