#include "../windows/LauncherPolicy.h"
#include "../shared/FileWindow.hpp"
#include <cassert>
#include <iostream>

// The head, target and tail must be serviced without an RPC. Gaps,
// changed cursors and unfinished snapshots must go back to the backend.
static void test_file_windows() {
  using namespace fulcrum::files;
  Rows wire{{"file.window", "cursor", "468", "10000", "done", "101",
             "0", "128", "384", "640", "9872", "10000"}};
  for (int i = 0; i < 10000; ++i)
    if (i < 128 || (i >= 384 && i < 640) || i >= 9872)
      wire.push_back({std::to_string(i)});
  Page page;
  page.token = "cursor";
  page.count = 10000;
  page.batch = std::make_shared<WindowBatch>(wire, page.count);
  Rows rows;
  for (int i : {0, 96, 416, 608, 9904, 9999, -1}) {
    assert(page.reuse("cursor", i, rows));
    assert(rows.size() == 64);
    assert(std::stoi(rows.front()[0]) == page.base);
    assert(std::stoi(rows.back()[0]) == page.base + 63);
    assert(page.cached && !page.rpc_us && !page.backend_us);
  }
  for (int i : {97, 300, 415, 609, 9903}) assert(!page.reuse("cursor", i, rows));
  assert(!page.reuse("other", 0, rows));
  assert(page.reuse("cursor", 416, rows));
  assert(page.lookahead(32, -8) == 320);
  assert(page.lookahead(32, 8) == -1);
  assert(page.reuse("cursor", 608, rows));
  assert(page.lookahead(32, 8) == 640);
  Page next = page;
  Rows upcoming{{"file.window", "cursor", "608", "10000", "done", "1", "544", "800"}};
  for (int i = 544; i < 800; ++i) upcoming.push_back({std::to_string(i)});
  next.batch = std::make_shared<WindowBatch>(upcoming, next.count);
  next.token = "stale";
  page.accept_neighbor(next);
  assert(!page.reuse("cursor", 640, rows));
  next.token = "cursor";
  page.accept_neighbor(next);
  assert(page.lookahead(32, 8) == -1);
  assert(page.reuse("cursor", 640, rows) && rows.front()[0] == "608");
  assert(page.reuse("cursor", 416, rows) && rows.front()[0] == "384");
  assert(page.select_cached("cursor", 640));
  assert(page.cached_begin()->at(0) == "608");
  assert((page.cached_begin() + 63)->at(0) == "671");
  auto prior = page.batch;
  assert(!page.select_cached("cursor", 900));
  assert(page.batch == prior && page.base == 608);
  page.busy = true;
  assert(!page.reuse("cursor", 0, rows));
  wire.pop_back();
  bool rejected = false;
  try { WindowBatch bad(wire, page.count); }
  catch (std::runtime_error const&) { rejected = true; }
  assert(rejected);
}

int main() {
  test_file_windows();
  using namespace launcher;
  assert(file_query(L"  FiNd main.c"));
  assert(!file_query(L"find   "));
  assert(!file_query(L"finder"));
  struct Row { std::string_view id, title, arg; };
  Row selected{"file.open", "main.c", R"(D:\src\main.c)"};
  assert(!same_action(selected, Row{"file.open", "main.c", R"(C:\src\main.c)"}));
  assert(same_action(selected, selected));
  assert(same_action(Row{"web.open", "Search", "abc"}, Row{"web.open", "Search", "abcd"}));
  // A is primary, B is left of A, C is above A with a top taskbar.
  enum Screen { missing, A, B, C };
  Session session;
  session.hide(100);
  session.hide(200);
  assert(target(display("pointer"), B, C, A) == B);
  assert(target(display("active"), B, C, A) == C);
  assert(target(display("primary"), B, C, A) == A);
  assert(target(display("stale"), B, C, A) == B);
  assert(target(Display::active, B, missing, A) == B);
  assert(target(Display::active, missing, missing, A) == A);
  assert(target(Display::pointer, missing, C, A) == A);
  assert(target(Display::primary, B, C, missing) == B);
  auto a = fit(0, 0, 1920, 1040, 96, 96);
  auto b = fit(-2560, 0, 2560, 1400, 144, 144);
  auto c = fit(0, -2080, 3840, 2080, 192, 192);
  assert(a.width == 680 && a.height == 640 && a.x == 620 && a.y == 100);
  assert(b.width == 1020 && b.height == 910 && b.x == -1790 && b.y == 122);
  assert(c.width == 1360 && c.height == 1280 && c.x == 1240 && c.y == -1880);
  auto dialog = fit_update(-2560, 40, 2560, 1400, 144, 24, 60);
  assert(dialog.width == 744 && dialog.height == 468);
  assert(dialog.x == -1652 && dialog.y == 506);
  auto small = fit_update(32, -520, 640, 480, 192, 32, 80);
  assert(small.width == 576 && small.height == 416 && small.x == 64 && small.y == -488);
  for (unsigned dpi : {0, 96, 120, 144, 168, 192, 240}) {
    for (int w : {640, 768, 1280, 1920, 3840}) {
      auto update = fit_update(-w, -800, w, 759, dpi, 16, 40);
      assert(update.x >= -w && update.x + update.width <= 0);
      assert(update.y >= -800 && update.y + update.height <= -41);
      assert(update.x == -w + (w - update.width) / 2);
      assert(update.y == -800 + (759 - update.height) / 2);
      auto frame = fit(-w, -800, w, 760, dpi, dpi);
      assert(frame.x >= -w && frame.x + frame.width <= 0);
      assert(frame.y >= -800 && frame.y + frame.height <= -40);
      assert(frame.width <= w * 55 / 100 && frame.height <= 760 * 65 / 100);
    }
  }
  assert(session.remaining(30099) == 1);
  assert(!session.summon(30099));
  assert(!session.expire(30100)); // stale timer after a successful summon
  session.hide(40000);
  assert(!session.expire(40100));
  assert(session.summon(70000)); // overdue timer, deadline inclusive
  for (unsigned seconds = 0; seconds <= 180; ++seconds) {
    session.seconds = seconds;
    session.hide(1000);
    if (seconds) assert(!session.expire(999 + 1000 * seconds));
    assert(session.expire(1000 + 1000 * seconds));
    assert(!session.expire(200000));
  }
  using E = Escape;
  assert(escape(false,true,false,true,true,true,true) == E::ignore);
  assert(escape(true,false,false,true,true,true,true) == E::ignore);
  assert(escape(true,true,true,true,true,true,true) == E::ignore);
  assert(escape(true,true,false,true,true,true,true) == E::actions);
  assert(escape(true,true,false,false,true,true,true) == E::detail);
  assert(escape(true,true,false,false,false,true,true) == E::ai);
  assert(escape(true,true,false,false,false,false,true) == E::clear);
  assert(escape(true,true,false,false,false,false,false) == E::hide);
  std::cout << "Simulated three displays, 35 work-area/DPI cases, 181 delays and Escape passed\n";
}
