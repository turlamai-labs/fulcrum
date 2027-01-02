#pragma once

#ifdef _WIN32
#include <windows.h>
#endif

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <utility>
#include <cstdint>
#include <string>
#include <string_view>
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

using Rows = std::vector<std::vector<std::string>>;

// The response owns only a few disjoint ranges. Offsets always refer to
// the immutable ordering of a single query token.
struct WindowBatch {
  struct Span { int begin, end, offset; };
  std::vector<Span> spans;
  Rows rows;

  explicit WindowBatch(Rows wire, int total) {
    auto const& header = wire.at(0);
    int offset = 0, previous = 0;
    for (std::size_t i = 6; i < header.size(); i += 2) {
      int begin = std::stoi(header[i]), end = std::stoi(header.at(i+1));
      if (begin < previous || end <= begin || end > total || end-begin > 512-offset)
        throw std::runtime_error("Invalid file window range");
      spans.push_back({begin, end, offset});
      offset += end-begin;
      previous = end;
    }
    if (wire.size() != static_cast<std::size_t>(offset)+1)
      throw std::runtime_error("Incomplete file window batch");
    wire.erase(wire.begin());
    rows = std::move(wire);
  }

  Span const* covering(int base, int size) const {
    for (auto const& span : spans)
      if (base >= span.begin && span.end-base >= size) return &span;
    return nullptr;
  }

  bool read(int base, int size, Rows& out) const {
    if (auto span = covering(base, size)) {
      auto first = rows.begin() + span->offset + (base-span->begin);
      out.assign(first, first + size);
      return true;
    }
    return false;
  }
};

struct Page {
  std::string token;
  int base{}, count{};
  bool busy{}, failed{};
  long long backend_us{}, rpc_us{};

  // Only two immutable batches survive, even across long key repeats.
  std::shared_ptr<WindowBatch const> batch, neighbor;
  void accept_neighbor(Page const& next) {
    if (!next.busy && !next.failed && next.token == token && next.count == count && next.batch)
      neighbor = next.batch;
  }

  int lookahead(int index, int delta) const {
    if (!batch || busy || failed || index < 0 || !delta || count <= 64) return -1;
    auto span = batch->covering(base, 64);
    if (!span) return -1;
    int boundary = delta > 0 ? span->end : span->begin;
    if (boundary == 0 || boundary == count) return -1;
    if (neighbor && neighbor->covering(boundary - 32, 64)) return -1;
    // Keep enough runway for repeated Page Down, including a cold RPC.
    if (delta > 0) return boundary - (base + index) <= 192 ? boundary : -1;
    return base + index - boundary <= 192 ? (std::max)(0, boundary - 64) : -1;
  }
  bool cached{};

  // The Page holds the immutable batch alive until conversion completes.
  // Do not copy all wire strings into a temporary Rows on a cache hit.
  Rows::const_iterator cached_begin() const {
    auto span = batch->covering(base, (std::min)(64, count));
    return batch->rows.cbegin() + span->offset + (base - span->begin);
  }

  bool select_cached(std::string const& cursor, int position) {
    if (!batch || busy || failed || token.empty() || token != cursor) return false;
    int center = position < 0 ? count : position;
    int next = (std::max)(0, (std::min)(count-64, center-32));
    int size = (std::min)(64, count);
    if (!batch->covering(next, size)) {
      if (!neighbor || !neighbor->covering(next, size)) return false;
      batch.swap(neighbor);
    }
    base = next;
    backend_us = rpc_us = 0;
    cached = true;
    return true;
  }

  bool reuse(std::string const& cursor, int position, Rows& out) {
    if (!select_cached(cursor, position)) return false;
    auto first = cached_begin();
    out.assign(first, first + (std::min)(64, count));
    return true;
  }

  void report(Clock::time_point start, char const* event = "load",
              Clock::time_point stop = Clock::now()) const {
    // Only the isolated accessibility run writes numeric latency samples.
    auto render = std::chrono::duration_cast<std::chrono::microseconds>(stop - start).count();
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
    bool load = std::string_view(event) == "load" || std::string_view(event) == "search";
    out << event << '\t' << base << '\t' << (load ? backend_us : 0)
        << '\t' << (load ? rpc_us : 0) << '\t' << render
        << '\t' << (!load ? "local" : cached ? "cache" : "remote") << '\t' << count << '\n';
  }

  template<bool WithBatch = false, class Api>
  Rows fetch(Api& api, std::string const& text, std::string const& cursor, int position) {
    if (!explicit_find(text)) return api.search(text).get();
    auto start = Clock::now();
    Rows rows;
    if constexpr (WithBatch)
      rows = api.file_window_batch(text, cursor, position).get();
    else
      rows = api.file_window(text, cursor, position).get();
    auto const& h = rows.at(0);
    token = h.at(1);
    base = std::stoi(h.at(2));
    count = std::stoi(h.at(3));
    busy = h.at(4) == "busy";
    failed = h.at(4) == "error";
    backend_us = std::stoll(h.at(5));
    rpc_us = (std::max)(0LL, micros(start) - backend_us);
    if constexpr (WithBatch) {
      if (count > 0) {
        batch = std::make_shared<WindowBatch>(std::move(rows), count);
        Rows visible;
        if (!batch->read(base, (std::min)(count, 64), visible))
          throw std::runtime_error("Missing visible file rows");
        return visible;
      }
    }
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
