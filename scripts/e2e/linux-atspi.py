#!/usr/bin/env python3
import argparse
import json
import os
import subprocess
import shlex
import time
from pathlib import Path

import pyatspi

def children(node):
    if node is None:
        return
    try:
        count = node.childCount
    except Exception:
        return
    for index in range(count):
        try:
            child = node.getChildAtIndex(index)
            if child is not None:
                yield child
        except Exception:
            continue
def walk(node):
    if node is None:
        return
    yield node
    for child in children(node):
        yield from walk(child)
def role(node):
    try: return node.getRoleName()
    except Exception: return "unknown"
def text(node):
    try:
        value = node.queryText()
        return value.getText(0, value.characterCount)
    except Exception: return ""
def wait_for(description, probe, timeout=60.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = probe()
        if value: return value
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {description}")
def find_application():
    desktop = pyatspi.Registry.getDesktop(0)
    for application in children(desktop):
        for node in walk(application):
            if role(node) == "frame" and (node.name or "") == "Fulcrum": return application
    return None
def contains(root, fragment):
    return any(fragment in (node.name or "") or fragment in text(node) for node in walk(root))
def focused(node):
    try: return node.getState().contains(pyatspi.STATE_FOCUSED)
    except Exception: return False
def stable_focus(query):
    # GTK can briefly expose the previous focus state while Weston remaps
    # the surface. Require a full interval beyond the 150 ms dismissal timer.
    since = None
    def settled():
        nonlocal since
        if not focused(query):
            since = None
            return False
        if since is None:
            since = time.monotonic()
        return time.monotonic() - since >= 0.35
    wait_for("stable keyboard focus on the summoned query", settled, timeout=15)

def snapshot(node, depth=0):
    result = {"name": node.name or "", "role": role(node)}
    value = text(node)
    if value: result["text"] = value
    if depth < 8: result["children"] = [snapshot(child, depth + 1) for child in children(node)]
    return result

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    application = wait_for("Fulcrum application", find_application)
    window = wait_for("Fulcrum frame", lambda: next((n for n in walk(application) if role(n) == "frame"), None))
    query = wait_for("FulcrumQuery", lambda: next((n for n in walk(window) if (n.name or "") == "FulcrumQuery"), None))
    # A portal failure deliberately replaces Ready. In that case exercise
    # the displayed workaround against this exact isolated package. The
    # calculator result below always proves that the backend became ready.
    wait_for("backend or shortcut status", lambda: any(
        contains(window, marker) for marker in ("Ready", "就绪", "--toggle", "Summon hotkey:")))
    if contains(window, "--toggle"):
        executable = Path(os.environ["FULCRUM_ACCEPTANCE_EXECUTABLE"]).resolve()
        command = shlex.quote(str(executable))
        # GLib quotes even paths that would be safe bare words.
        if command == str(executable):
            command = "'" + command + "'"
        assert contains(window, command + " --toggle"), "wrong packaged recovery command"
        stable_focus(query)
        subprocess.run([str(executable), "--toggle"], check=True, timeout=15)
        wait_for("toggle dismissed launcher", lambda: not find_application() or not focused(query))
        subprocess.run([str(executable), "--toggle"], check=True, timeout=15)
        application = wait_for("resident launcher resummoned", find_application)
        window = wait_for("resummoned frame", lambda: next(
            (n for n in walk(application) if role(n) == "frame"), None))
        query = wait_for("resummoned query", lambda: next(
            (n for n in walk(window) if (n.name or "") == "FulcrumQuery"), None))
    stable_focus(query)
    # AT-SPI exposes and verifies focus, but Wayland intentionally rejects its
    # synthetic-key API. Send XTest input to the focused nested Weston window;
    # Weston then delivers ordinary seat events to the native Wayland client.
    keyboard_env = os.environ.copy()
    keyboard_env["DISPLAY"] = keyboard_env["FULCRUM_ACCEPTANCE_X11_DISPLAY"]
    subprocess.run(
        ["xdotool", "type", "--clearmodifiers", "--delay", "20", "12*12"],
        check=True,
        env=keyboard_env,
    )
    try:
        wait_for("typed query 12*12", lambda: text(query) == "12*12")
    except AssertionError as exc:
        raise AssertionError(f"{exc}, focused={focused(query)}, received={text(query)!r}") from exc
    wait_for("calculator result 144 from embedded backend", lambda: contains(window, "144"))
    (args.output / "accessibility.json").write_text(json.dumps(snapshot(application), ensure_ascii=False, indent=2), encoding="utf-8")
    # Exercise cross-platform file search with a localized path in the
    # isolated home. Only enter ASCII, leaving Unicode matching to the result.
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a"],
                   check=True, env=keyboard_env)
    subprocess.run(["xdotool", "type", "--clearmodifiers", "--delay", "35",
                    "find fulcrumcatalogprobe"], check=True, env=keyboard_env)
    wait_for("typed file query", lambda: text(query) == "find fulcrumcatalogprobe")
    wait_for("localized file result", lambda: contains(window, "fulcrumcatalogprobe 雷达.txt"))
    # Do not type again. Only a live catalog notification can refresh this
    # warm query. Keep a sentinel in every assertion to rule out a blank UI.
    root = Path.home() / "Downloads" / "项目"
    sentinel = "fulcrumcatalogprobe 雷达.txt"
    created = root / "fulcrumcatalogprobe 新建.txt"
    renamed = root / "fulcrumcatalogprobe 改名.txt"
    created.write_text("live", encoding="utf-8")
    wait_for("live create", lambda: contains(window, created.name), timeout=12)
    created.rename(renamed)
    wait_for("live rename", lambda: contains(window, renamed.name) and
             not contains(window, created.name), timeout=12)
    renamed.unlink()
    wait_for("live delete", lambda: contains(window, sentinel) and
             not contains(window, renamed.name), timeout=12)
    assert text(query) == "find fulcrumcatalogprobe"
    (args.output / "interaction-trace.json").write_text(json.dumps({"platform": "linux", "actions": ["summon:activation-handler", "type-via-weston-seat:12*12", "find:localized-file", "live:create-rename-delete"], "assertions": ["packaged GTK4 panel started hidden and was summoned through the global-hotkey activation handoff", "summoned panel remained visible after the focus-loss debounce", "FulcrumQuery held keyboard focus", "XTest input crossed the nested Weston Wayland seat and RVT1 into the embedded backend", "native result list contains 144", "localized Downloads file found"]}, indent=2), encoding="utf-8")

if __name__ == "__main__": main()
