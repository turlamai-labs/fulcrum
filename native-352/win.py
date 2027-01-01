from pathlib import Path
p=Path('windows/MainWindow.xaml.cpp')
s=p.read_text().replace('  auto bind = [&](auto const& block,', '  auto bind = [&](auto& block,')
s=s.replace('  pending_file_steps_ = 0;\n  ++navigation_epoch_;', '''  pending_file_steps_ = 0;
  input_at_ = {};
  ++navigation_epoch_;''')
s=s.replace('    if (next >= 0) {\n      SelectFile(next);\n    }\n    if (next >= 0) files_.page.report(start, "move");','''    // A cached boundary resolves in this event. Avoid scrolling to an
    // intermediate slot just before centering the same file in the new window.
    bool const edge = next >= 0 && files_.near_edge(next, count);
    if (edge && !files_.loading) {
      auto probe = files_.page;
      int const absolute = probe.base + next;
      if (probe.select_cached(probe.token, absolute)) {
        files_.wanted = absolute;
        next = -1;
      }
    }
    if (next >= 0) {
      SelectFile(next);
      files_.page.report(start, "move");
    }''')
s=s.replace('    if (!files_.loading && (next < 0 || files_.near_edge(next, count))) {','    if (!files_.loading && (next < 0 || edge)) {')
s=s.replace('    if (dest != top) view.ChangeView','    if (dest != top) view.ChangeView')
s=s.replace('    if (local) {\n      int const count', '    if (local) {\n      int const count')
s=s.replace('            if (more && is_acceptance_run()) {','            if (more && is_acceptance_run() && window->input_at_ != fulcrum::files::Clock::time_point{}) {')
s=s.replace('''              auto const origin = window->input_at_ == fulcrum::files::Clock::time_point{}
                  ? requested : window->input_at_;
              window->TraceFrame(origin);''','''              window->TraceFrame(window->input_at_);''')
p.write_text(s)
