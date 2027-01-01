from pathlib import Path
p=Path('linux/src/main.cpp')
s=p.read_text()
def sub(a,b):
 global s
 assert a in s,a
 s=s.replace(a,b,1)
sub('  struct SearchOutcome {','''  fulcrum::files::Clock::time_point input_at{};
  struct SearchOutcome {
    fulcrum::files::Clock::time_point requested{fulcrum::files::Clock::now()};''')
sub('    std::thread([api_raw, query, boxed, token, target]() mutable {','''    if (more && files.page.select_cached(token, target)) {
      std::unique_ptr<SearchOutcome> answer(boxed);
      boxed->page = files.page;
      auto it = boxed->page.cached_begin();
      for (int i = 0; i < std::min(64, boxed->page.count); ++i)
        boxed->rows.push_back(parse_row(it[i]));
      boxed->ok = true;
      search_pending = false;
      apply_search(std::move(*boxed));
      return;
    }
    std::thread([api_raw, query, boxed, token, target]() mutable {''')
sub('boxed->page.fetch(*api_raw', 'boxed->page.fetch<true>(*api_raw')
sub('    if (result.revision && !result.more && files.stage_refresh', '''    if (result.page.cached) started = result.requested;
    else result.page.rpc_us = std::max(0LL, fulcrum::files::micros(result.requested) - result.page.backend_us);
    if (result.revision && !result.more && files.stage_refresh''')
sub('      files.page.report(started);','''      files.page.report(started, result.more ? "load" : "search");
      if (result.more && std::getenv("FULCRUM_V3_EVIDENCE")) {
        using Stamp = std::pair<fulcrum::files::Page, fulcrum::files::Clock::time_point>;
        gtk_widget_add_tick_callback(GTK_WIDGET(results),
            [](GtkWidget*, GdkFrameClock*, gpointer data) -> gboolean {
              auto& stamp = *static_cast<Stamp*>(data);
              stamp.first.report(stamp.second, "frame");
              return G_SOURCE_REMOVE;
            }, new Stamp(files.page, input_at), [](gpointer data) { delete static_cast<Stamp*>(data); });
      }''')
sub('    files.move(file_index(), delta);','''    input_at = start;
    files.move(file_index(), delta);''')
sub('    if (!rows.empty()) {\n      auto selected = std::find_if','''    if (!rows.empty() && (actions_mode || !files.active() || files.wanted == -2)) {
      auto selected = std::find_if''')
p.write_text(s)
