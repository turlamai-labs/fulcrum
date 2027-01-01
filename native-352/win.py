from pathlib import Path
p=Path("windows/MainWindow.xaml.h")
s=p.read_text().replace('  bool file_scroll_hooked_{};', '''  bool file_scroll_hooked_{};
  winrt::Microsoft::UI::Xaml::Controls::ScrollViewer file_view_{nullptr};
  int decorated_index_{-1};
  std::vector<bool> file_dirty_;
  std::vector<std::string> bound_meta_;
  std::map<std::string, std::vector<std::pair<std::size_t, std::size_t>>> highlights_;
  void BindFile(std::size_t index);
  void SelectFile(int index);
  void FlushFileRepeat();
  int pending_file_steps_{};
  bool repeat_scheduled_{};
  fulcrum::files::Clock::time_point input_at_{};
  void TraceFrame(fulcrum::files::Clock::time_point start);''')
p.write_text(s)
p=Path("windows/MainWindow.xaml.cpp")
s=p.read_text()
def sub(a,b):
 global s
 assert a in s,a
 s=s.replace(a,b,1)
def replace(a,b,c):
 global s
 i=s.index(a); j=s.index(b,i); s=s[:i]+c+s[j:]
sub('    self->file_scroll_hooked_ = true;', '''    self->file_scroll_hooked_ = true;
    self->file_view_ = view;''')
sub('  if (!args.Handled() && files_.active()', '''  auto const input = fulcrum::files::Clock::now();
  if (!args.Handled() && files_.active()''')
sub('      MoveSelection(delta);', '''      if (args.KeyStatus().WasKeyDown && delta >= -8 && delta <= 8) {
        if (pending_file_steps_ && (pending_file_steps_ < 0) != (delta < 0)) FlushFileRepeat();
        if (!pending_file_steps_) input_at_ = input;
        pending_file_steps_ += delta;
        if (!repeat_scheduled_) {
          repeat_scheduled_ = true;
          using Target = winrt::Microsoft::UI::Xaml::Media::CompositionTarget;
          auto token = std::make_shared<winrt::event_token>();
          *token = Target::Rendering([weak = get_weak(), token](auto const&, auto const&) {
            Target::Rendering(*token);
            if (auto self = weak.get()) {
              self->repeat_scheduled_ = false;
              self->FlushFileRepeat();
            }
          });
        }
      } else {
        FlushFileRepeat();
        input_at_ = input;
        MoveSelection(delta);
      }''')
sub('  if (args.Key() != winrt::Windows::System::VirtualKey::Escape', '''  FlushFileRepeat();
  if (args.Key() != winrt::Windows::System::VirtualKey::Escape''')
sub('  auto const generation = search_generation_.fetch_add(1) + 1;\n  search_in_flight_generation_', '''  auto const generation = search_generation_.fetch_add(1) + 1;
  search_in_flight_generation_''')
i=s.index('void MainWindow::QueryBox_TextChanged')
i=s.index('{',i)+1
s=s[:i]+'\n  pending_file_steps_ = 0;'+s[i:]
sub('bool const local = more && page.reuse(token, target, raw_rows);','''bool const local = more && page.select_cached(token, target);''')
replace('    rows.reserve(raw_rows.size());','    auto deliver =', '''    if (local) {
      int const count = (std::min)(64, page.count);
      rows.reserve(count);
      auto first = page.cached_begin();
      // The cursor pins order. Keep typed rows in the overlap, including
      // their strings, instead of re-parsing the wire representation.
      for (int i = 0; i < count; ++i) {
        int const prior = page.base + i - files_.page.base;
        if (prior >= 0 && prior < static_cast<int>(rows_.size()) && !actions_mode_)
          rows.push_back(rows_[prior]);
        else
          rows.push_back(rivet_app::ResultRow::from(first[i]));
      }
    } else {
      rows.reserve(raw_rows.size());
      for (auto const& cells : raw_rows)
        rows.push_back(rivet_app::ResultRow::from(cells));
    }
    auto converted = fulcrum::files::Clock::now();
''')
sub('generation, page, more, requested]', 'generation, page, more, requested, converted]')
sub('          window->HintBar().Text(hint);','          if (!nav.active()) window->HintBar().Text(hint);')
sub('          window->ApplyResults(std::move(rows));','''          window->ApplyResults(std::move(rows));
          auto const bound = fulcrum::files::Clock::now();''')
sub('              window->ResultsList().SelectedIndex(next);\n              window->ResultsList().ScrollIntoView(window->ResultsList().SelectedItem());','              window->SelectFile(next);')
sub('            nav.page.report(started);','''            nav.page.report(started, more ? "load" : "search");
            if (more && is_acceptance_run()) {
              auto const origin = window->input_at_ == fulcrum::files::Clock::time_point{}
                  ? requested : window->input_at_;
              window->TraceFrame(origin);
              nav.page.report(bound, "select");
              if (page.cached) nav.page.report(converted, "bindSelect");
            }''')
replace('    auto theme = ResultsList().ActualTheme();\n    for (std::size_t i', '    auto items = ResultsList().Items();', '''    for (std::size_t i = 0; i < rows.size(); ++i) {
      auto const& prev = rows_[i];
      file_dirty_[i] = file_dirty_[i] || prev.title != rows[i].title ||
          prev.subtitle != rows[i].subtitle || prev.meta != rows[i].meta;
    }
    rows_ = std::move(rows);
    // XAML virtualizes offscreen items. Their Loaded handlers bind the
    // latest snapshot before they appear, including after a wheel gesture.
    for (std::size_t i = 0; i < rows_.size(); ++i)
      if (file_dirty_[i] && file_titles_[i].IsLoaded()) BindFile(i);
  } else {
    rows_ = std::move(rows);
    decorated_index_ = -1;
    file_dirty_.assign(rows_.size(), false);
    bound_meta_.clear();
    highlights_.clear();
''')
sub('      file_titles_.push_back(content.title);','''      auto const slot = file_titles_.size();
      bound_meta_.push_back(row.meta);
      if (row.id == "file.open") {
        content.title.Loaded([weak = get_weak(), slot](auto const&, auto const&) {
          if (auto self = weak.get()) self->BindFile(slot);
        });
      }
      file_titles_.push_back(content.title);''')
sub('    ResultsList().SelectedIndex(preserved >= 0 ? preserved : 0);','''    // A pending page target owns selection. Do not briefly select row zero.
    if (actions || !files_.active() || files_.wanted == -2)
      ResultsList().SelectedIndex(preserved >= 0 ? preserved : 0);''')
sub('  for (std::size_t i = 0; i < enter_chips_.size(); ++i) {','''  auto update = [&](int index) {
    if (index < 0 || index >= static_cast<int>(enter_chips_.size())) return;
    auto const i = static_cast<std::size_t>(index);''')
sub('  }\n}\n\nbool MainWindow::IsImeComposing()', '''  };
  if (decorated_index_ != selected) update(decorated_index_);
  update(selected);
  decorated_index_ = selected;
}

bool MainWindow::IsImeComposing()''')
sub('void MainWindow::MoveSelection(int delta) {','''void MainWindow::FlushFileRepeat() {
  auto steps = std::exchange(pending_file_steps_, 0);
  if (steps && files_.active() && !actions_mode_) MoveSelection(steps);
}

void MainWindow::TraceFrame(fulcrum::files::Clock::time_point start) {
  using Target = winrt::Microsoft::UI::Xaml::Media::CompositionTarget;
  auto token = std::make_shared<winrt::event_token>();
  *token = Target::Rendering([page = files_.page, token, start](auto const&, auto const&) {
    Target::Rendering(*token);
    page.report(start, "frame");
  });
}

void MainWindow::BindFile(std::size_t i) {
  if (i >= rows_.size() || i >= file_dirty_.size() || !file_dirty_[i]) return;
  auto const& row = rows_[i];
  auto const theme = ResultsList().ActualTheme();
  auto bind = [&](auto const& block, std::string const& value, char field) {
    auto const key = field + row.meta;
    if (highlights_.size() >= 256) highlights_.clear();
    auto found = highlights_.find(key);
    if (found == highlights_.end())
      found = highlights_.emplace(key, meta_ranges(row.meta, field)).first;
    auto const& spans = found->second;
    auto const text = to_wide(value);
    if (spans.empty()) {
      if (bound_meta_[i] != row.meta) block.Inlines().Clear();
      block.Text(text);
      return;
    }
    auto runs = block.Inlines();
    // A stable run layout keeps brushes, weights and unchanged text.
    if (bound_meta_[i] == row.meta) {
      std::size_t pos = 0;
      std::uint32_t slot = 0;
      auto set = [&](std::size_t from, std::size_t to) {
        if (to <= from) return;
        if (slot < runs.Size()) {
          auto run = runs.GetAt(slot).template as<winrt::Microsoft::UI::Xaml::Documents::Run>();
          auto part = text.substr(from, to - from);
          if (std::wstring_view(run.Text()) != part) run.Text(part);
        }
        ++slot;
      };
      for (auto const& [begin, length] : spans) {
        if (begin < pos || begin >= text.size()) continue;
        set(pos, begin);
        pos = (std::min)(text.size(), begin + length);
        set(begin, pos);
      }
      set(pos, text.size());
      if (slot == runs.Size()) return;
    }
    runs.Clear();
    fill_highlighted(block, text, spans, theme);
  };
  bind(file_titles_[i], row.title, 't');
  bind(file_paths_[i], row.subtitle.empty() ? row.kind : row.subtitle, 's');
  bound_meta_[i] = row.meta;
  file_dirty_[i] = false;
}

void MainWindow::SelectFile(int index) {
  auto list = ResultsList();
  BindFile(static_cast<std::size_t>(index));
  if (list.SelectedIndex() != index) list.SelectedIndex(index);
  auto view = file_view_;
  if (!view || view.ExtentHeight() <= 0 || view.ViewportHeight() <= 0) {
    list.ScrollIntoView(list.SelectedItem());
    return;
  }
  // Single-line file cells share one height. Only scroll if outside the
  // viewport and avoid ScrollIntoView's synchronous realization pass.
  auto const height = view.ViewportHeight();
  auto const step = view.ExtentHeight() / rows_.size();
  auto const top = view.VerticalOffset();
  auto dest = top;
  if (index * step < top) dest = index * step;
  else if ((index + 1) * step > top + height) dest = (index + 1) * step - height;
  if (dest != top) view.ChangeView(nullptr, dest, nullptr, true);
}

void MainWindow::MoveSelection(int delta) {''')
sub('      ResultsList().SelectedIndex(next);\n      ResultsList().ScrollIntoView(ResultsList().SelectedItem());','      SelectFile(next);')
sub('        owner->MoveSelection((first + last) / 2 - index);','''        owner->input_at_ = fulcrum::files::Clock::now();
        owner->MoveSelection((first + last) / 2 - index);''')
p.write_text(s)
