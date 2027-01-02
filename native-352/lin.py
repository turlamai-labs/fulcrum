from pathlib import Path
p=Path('linux/src/main.cpp')
s=p.read_text()
def sub(a,b):
 global s
 assert a in s,a
 s=s.replace(a,b,1)
sub('    if (more && files.page.select_cached(token, target)) {','''    // Keep the live base unchanged until apply_search captures the old selection.
    if (more) boxed->page = files.page;
    if (more && boxed->page.select_cached(token, target)) {''')
sub('      boxed->page = files.page;\n      auto it', '      auto it')
sub('    std::thread([api_raw, query, boxed, token, target]', '''    boxed->page = {};
    std::thread([api_raw, query, boxed, token, target]''')
sub('  void move_file(int delta) {','''  std::string warming_token;
  void warm_file_batch(int delta) {
    if (search_pending || !api || shutting_down.load()) return;
    auto token = files.page.token;
    if (token.empty() || token == warming_token) return;
    int target = files.page.lookahead(file_index(), delta);
    if (target < 0) return;
    warming_token = token;
    std::string query = gtk_editable_get_text(GTK_EDITABLE(search));
    auto* client = api.get();
    std::thread([client, token, query, target] {
      using Answer = std::pair<std::string, fulcrum::files::Page>;
      auto* answer = new Answer;
      answer->first = token;
      try {
        answer->second.fetch<true>(*client, query, token, target);
      } catch (std::exception const&) {
        // An ordinary foreground load can still satisfy the next gesture.
      }
      g_idle_add([](gpointer data) -> gboolean {
        std::unique_ptr<Answer> reply(static_cast<Answer*>(data));
        auto& launcher = Launcher::instance();
        if (launcher.warming_token == reply->first) {
          launcher.warming_token.clear();
          launcher.files.page.accept_neighbor(reply->second);
        }
        return G_SOURCE_REMOVE;
      }, answer);
    }).detach();
  }

  void move_file(int delta) {''')
sub('      request_files();\n    }\n  }\n\n  void scroll_to_selection', '''      request_files();
    }
    warm_file_batch(delta);
  }

  void scroll_to_selection''')
sub('      rows = std::move(result.rows);\n      refresh_results(result.selected_arg, selected_id);','''      auto previous = std::move(rows);
      rows = std::move(result.rows);
      refresh_results(result.selected_arg, selected_id, &previous);''')
sub('  bool rebind_files() {','  bool rebind_files(std::vector<ResultRow> const* previous) {')
sub('      gtk_label_set_text(title, row.title.c_str());','''      auto* old = previous && previous->size() == rows.size() ? &(*previous)[i] : nullptr;
      if (!old || old->title != row.title || old->meta != row.meta) {
        gtk_label_set_text(title, row.title.c_str());
        gtk_label_set_attributes(title, nullptr);
        apply_hit_attributes(title, row.meta, 't', row.title);
      }
      if (old && old->subtitle == row.subtitle && old->meta == row.meta) continue;''')
sub('      gtk_label_set_attributes(title, nullptr);\n      gtk_label_set_attributes(path, nullptr);\n      apply_hit_attributes(title, row.meta, \'t\', row.title);','      gtk_label_set_attributes(path, nullptr);')
sub('                       std::string const& selected_id = "settings.set") {\n    if (!rebind_files())', '''                       std::string const& selected_id = "settings.set",
                       std::vector<ResultRow> const* previous = nullptr) {
    if (!rebind_files(previous))''')
sub('    pango_attr_list_insert(attrs, pango_attr_weight_new(\n        static_cast<PangoWeight>(650)));\n    pango_attr_list_insert(\n        attrs, pango_attr_foreground_new(','''    auto* weight = pango_attr_weight_new(static_cast<PangoWeight>(650));
    auto* foreground = pango_attr_foreground_new(''')
sub('dark ? 0x4B4B : 0x0606));','''dark ? 0x4B4B : 0x0606);
    weight->start_index = foreground->start_index = static_cast<guint>(begin);
    weight->end_index = foreground->end_index = static_cast<guint>(end);
    pango_attr_list_insert(attrs, weight);
    pango_attr_list_insert(attrs, foreground);''')
p.write_text(s)
