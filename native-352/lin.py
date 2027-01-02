from pathlib import Path
p=Path("linux/src/main.cpp")
s=p.read_text()
def sub(a,b):
 global s
 assert a in s,a
 s=s.replace(a,b,1)
sub('''    bool same = files.active() && rows.size() == result.rows.size() &&''','''    // The native list owns only a viewport. The complete logical window
    // remains available for keyboard, wheel and prefetch calculations.
    int const logical_size = static_cast<int>(result.rows.size());
    file_window.clear();
    file_start = 0;
    if (files.active() && logical_size > file_capacity &&
        std::all_of(result.rows.begin(), result.rows.end(), [](auto const& row) {
          return row.id == "file.open" && row.badge.empty();
        })) {
      int target = 0;
      if (files.wanted != -2) {
        target = (files.wanted == -1 ? files.page.count - 1 : files.wanted) - files.page.base;
      } else if (!result.selected_arg.empty()) {
        auto kept = std::find_if(result.rows.begin(), result.rows.end(), [&](auto const& row) {
          return row.id == selected_id && row.arg == result.selected_arg;
        });
        if (kept != result.rows.end()) target = static_cast<int>(kept - result.rows.begin());
      }
      file_window = std::move(result.rows);
      result.rows = project_files(target);
    }
    bool same = files.active() && rows.size() == result.rows.size() &&''')
sub('''      int next = files.resolve(static_cast<int>(rows.size()));
      if (next >= 0) gtk_list_box_select_row(results, gtk_list_box_get_row_at_index(results, next));''','''      int next = files.resolve(logical_size);
      if (next >= 0) select_file(next);''')
sub('''  int file_index() const {
    auto* selected = gtk_list_box_get_selected_row(results);
    return selected ? gtk_list_box_row_get_index(selected) : 0;
  }''','''  // One screen and a page of slack in both directions. Actions, Tab
  // completion and activation always index the currently bound rows.
  static constexpr int file_capacity = 24;
  std::vector<ResultRow> file_window;
  int file_start{};

  std::vector<ResultRow> project_files(int target) {
    file_start = std::clamp(target - file_capacity / 2, 0,
                            static_cast<int>(file_window.size()) - file_capacity);
    auto first = file_window.begin() + file_start;
    return std::vector<ResultRow>(first, first + file_capacity);
  }

  void select_file(int index) {
    if (!file_window.empty() &&
        (index < file_start || index >= file_start + file_capacity)) {
      auto previous = std::move(rows);
      rows = project_files(index);
      if (!rebind_files(&previous)) {
        file_labels.clear();
        build_result_rows();
      }
    }
    auto* selected = gtk_list_box_get_row_at_index(results, index - file_start);
    if (selected) gtk_list_box_select_row(results, selected);
  }

  int file_index() const {
    auto* selected = gtk_list_box_get_selected_row(results);
    return file_start + (selected ? gtk_list_box_row_get_index(selected) : 0);
  }''')
sub('''    int size = static_cast<int>(rows.size());
    int next = files.resolve(size);
    if (next >= 0) {
      gtk_list_box_select_row(results, gtk_list_box_get_row_at_index(results, next));''','''    int size = static_cast<int>(file_window.empty() ? rows.size() : file_window.size());
    int next = files.resolve(size);
    if (next >= 0 && !search_pending && files.near_edge(next, size)) {
      auto probe = files.page;
      int const target = probe.base + next;
      if (probe.select_cached(probe.token, target)) {
        files.wanted = target;
        next = -1;
      }
    }
    if (next >= 0) {
      select_file(next);''')
sub('''    launcher.files = {};''','''    launcher.files = {};
    launcher.file_window.clear();
    launcher.file_start = 0;''')
sub('''      gtk_label_set_text(path, row.subtitle.c_str());
      gtk_label_set_attributes(path, nullptr);''','''      gtk_label_set_text(path, row.subtitle.c_str());
      // The Pango byte ranges of ASCII fields are independent of the
      // containing directory when the hit positions are unchanged.
      if (old && old->meta == row.meta && old->subtitle.size() == row.subtitle.size() &&
          g_str_is_ascii(old->subtitle.c_str()) && g_str_is_ascii(row.subtitle.c_str())) continue;
      gtk_label_set_attributes(path, nullptr);''')
p.write_text(s)
