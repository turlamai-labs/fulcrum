from pathlib import Path
p=Path('windows/MainWindow.xaml.h')
s=p.read_text().replace('  void SelectFile(int index);','''  void SelectFile(int index);
  void CommitFileScroll();
  bool file_scroll_pending_{};''')
p.write_text(s)
p=Path('windows/MainWindow.xaml.cpp')
s=p.read_text()
a=s.index('  auto view = file_view_;',s.index('void MainWindow::SelectFile'))
b=s.index('void MainWindow::MoveSelection',a)
s=s[:a]+'''  // ChangeView can force a layout pass while a key event is still on
  // the stack. Bind the selected item immediately but let XAML settle
  // all pending selections before realizing the next viewport.
  if (file_scroll_pending_) return;
  file_scroll_pending_ = true;
  using Target = winrt::Microsoft::UI::Xaml::Media::CompositionTarget;
  auto token = std::make_shared<winrt::event_token>();
  *token = Target::Rendering([weak = get_weak(), token](auto const&, auto const&) {
    Target::Rendering(*token);
    if (auto self = weak.get()) {
      self->file_scroll_pending_ = false;
      self->CommitFileScroll();
    }
  });
}

void MainWindow::CommitFileScroll() {
  if (!files_.active() || actions_mode_ || rows_.empty() || quitting_) return;
  auto const started = fulcrum::files::Clock::now();
  auto list = ResultsList();
  int const index = list.SelectedIndex();
  if (index < 0 || index >= static_cast<int>(rows_.size())) return;
  auto view = file_view_;
  file_scroll_after_ = started + std::chrono::milliseconds{80};
  if (!view || view.ExtentHeight() <= 0 || view.ViewportHeight() <= 0) {
    list.ScrollIntoView(list.SelectedItem());
  } else {
    auto const height = view.ViewportHeight();
    auto const step = view.ExtentHeight() / rows_.size();
    auto const top = view.VerticalOffset();
    auto dest = top;
    if (index * step < top) dest = index * step;
    else if ((index + 1) * step > top + height) dest = (index + 1) * step - height;
    if (dest != top) view.ChangeView(nullptr, dest, nullptr, true);
  }
  if (is_acceptance_run()) files_.page.report(started, "viewport");
}

'''+s[b:]
# Capture phase durations before writing any of their trace records.
s=s.replace('''            nav.page.report(started, more ? "load" : "search");''','''            auto const committed = fulcrum::files::Clock::now();
            nav.page.report(started, more ? "load" : "search", committed);''')
s=s.replace('nav.page.report(bound, "select");','nav.page.report(bound, "selection", committed);')
s=s.replace('nav.page.report(converted, "bindSelect");','nav.page.report(converted, "bind", bound);')
p.write_text(s)
