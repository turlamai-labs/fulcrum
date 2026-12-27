#pragma once
#include <algorithm>
#include <cstdint>
#include <optional>
#include <string_view>

namespace launcher {
enum class Display { pointer, active, primary };
inline Display display(std::string_view value) {
  if (value == "active") return Display::active;
  if (value == "primary") return Display::primary;
  return Display::pointer;
}

inline bool file_query(std::wstring_view text) {
  auto const first = text.find_first_not_of(L" \t");
  if (first == text.npos) return false;
  text.remove_prefix(first);
  return text.size() > 5 && (text[0] == L'f' || text[0] == L'F') &&
         (text[1] == L'i' || text[1] == L'I') && (text[2] == L'n' || text[2] == L'N') &&
         (text[3] == L'd' || text[3] == L'D') && text[4] == L' ' &&
         text.find_first_not_of(L" \t", 5) != text.npos;
}

// File titles are basenames. Refreshing an action must preserve its path.
template<class Row>
bool same_action(Row const& selected, Row const& candidate) {
  if (selected.id != candidate.id || selected.title != candidate.title) return false;
  return (selected.id != "file.open" && selected.id != "file.reveal") ||
         selected.arg == candidate.arg;
}

// Resolve fresh candidates before activation. Never persist monitor handles.
template<class Monitor>
Monitor target(Display policy, Monitor pointer, Monitor active, Monitor primary) {
  if (policy == Display::primary && primary) return primary;
  if (policy == Display::active && active) return active;
  return pointer ? pointer : primary;
}

struct Frame { int x, y, width, height; };
inline Frame fit(int left, int top, int workWidth, int workHeight,
                 unsigned dpiX, unsigned dpiY) {
  constexpr int kWorkWidthPercent = 55;
  constexpr int kWorkHeightPercent = 65;
  auto scale = [](int dip, unsigned dpi) {
    return (dip * static_cast<int>(dpi ? dpi : 96) + 48) / 96;
  };
  int width = (std::max)(1, (std::min)(scale(680, dpiX), workWidth * kWorkWidthPercent / 100));
  int height = (std::max)(1, (std::min)(scale(640, dpiY), workHeight * kWorkHeightPercent / 100));
  return {left + (workWidth - width) / 2, top + (workHeight - height) / 4, width, height};
}

// The update dialog has a client-size target. Frame insets and work area
// are already physical pixels, including on monitors left of the primary.
inline Frame fit_update(int left, int top, int workWidth, int workHeight,
                        unsigned dpi, int frameWidth, int frameHeight) {
  auto scale = [dpi](int dip) {
    return (dip * static_cast<int>(dpi ? dpi : 96) + 48) / 96;
  };
  int const margin = scale(16);
  int const width = (std::min)(scale(480) + frameWidth, (std::max)(1, workWidth - 2 * margin));
  int const height = (std::min)(scale(272) + frameHeight, (std::max)(1, workHeight - 2 * margin));
  return {left + (workWidth - width) / 2, top + (workHeight - height) / 2, width, height};
}

// Time and navigation are independent of monitor topology. Duplicate
// deactivation never extends the deadline. A delayed timer cannot clear a
// newer session: always compare against the current hide timestamp.
struct Session {
  using Tick = std::uint64_t;
  unsigned seconds = 30;
  std::optional<Tick> hidden;
  void hide(Tick now) { if (!hidden) hidden = now; }
  Tick remaining(Tick now) const {
    if (!hidden) return 0;
    auto elapsed = now - *hidden;
    Tick duration = seconds * 1000ULL;
    return elapsed < duration ? duration - elapsed : 0;
  }
  bool expire(Tick now) {
    if (!hidden || remaining(now)) return false;
    hidden.reset();
    return true;
  }
  bool summon(Tick now) {
    bool reset = expire(now);
    hidden.reset();
    return reset;
  }
};

enum class Escape { ignore, actions, detail, ai, clear, hide };
inline Escape escape(bool visible, bool focused, bool composing, bool actions,
                     bool detail, bool ai, bool query) {
  if (!visible || !focused || composing) return Escape::ignore;
  if (actions) return Escape::actions;
  if (detail) return Escape::detail;
  if (ai) return Escape::ai;
  return query ? Escape::clear : Escape::hide;
}
}  // namespace launcher
