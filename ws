#!/bin/bash
# ws — Window Session manager for macOS
# Save and restore full desktop sessions: all apps, window layouts, app context

set -euo pipefail

SESSIONS_DIR="${HOME}/.window-sessions"
mkdir -p "$SESSIONS_DIR"

usage() {
  cat <<'USAGE'
ws — Window Session Manager

Usage:
  ws save <name>         Save current session (all apps, windows, context)
  ws restore <name>      Restore a saved session
  ws close               Close all apps (except Finder/Terminal) before switching sessions
  ws list                List all saved sessions
  ws show <name>         Show details of a saved session
  ws delete <name>       Delete a saved session

Sessions are stored in ~/.window-sessions/

Note: macOS doesn't expose which Space/virtual desktop a window is on via
public APIs. Windows are restored to the correct monitor via coordinates,
but you may need to manually move them between Spaces.
USAGE
}

# Apps to never close/restore (system-level or session managers)
SKIP_APPS="Finder|Spotlight|Dock|SystemUIServer|Control Center|Notification Center|WindowServer"

cmd_save() {
  local name="$1"
  local file="${SESSIONS_DIR}/${name}.json"

  echo "Capturing session..."

  osascript -l JavaScript <<'JXA' > "$file"
ObjC.import('Foundation');
ObjC.import('AppKit');

const se = Application("System Events");
const session = {
  savedAt: new Date().toISOString(),
  displays: [],
  apps: [],
  windows: []
};

// Capture display layout
try {
  const screens = $.NSScreen.screens;
  for (let i = 0; i < screens.count; i++) {
    const s = screens.objectAtIndex(i);
    const frame = s.frame;
    const visibleFrame = s.visibleFrame;
    session.displays.push({
      index: i,
      x: frame.origin.x,
      y: frame.origin.y,
      width: frame.size.width,
      height: frame.size.height,
      visibleX: visibleFrame.origin.x,
      visibleY: visibleFrame.origin.y,
      visibleWidth: visibleFrame.size.width,
      visibleHeight: visibleFrame.size.height
    });
  }
} catch(e) {}

// Helper: determine which display a point is on
function displayForPoint(x, y) {
  for (let i = 0; i < session.displays.length; i++) {
    const d = session.displays[i];
    if (x >= d.x && x < d.x + d.width && y >= d.y && y < d.y + d.height) {
      return i;
    }
  }
  return 0;
}

const skipApps = /^(Finder|Spotlight|Dock|SystemUIServer|Control Center|Notification Center|WindowServer)$/;

const procs = se.processes.whose({backgroundOnly: false});

for (let i = 0; i < procs.length; i++) {
  const proc = procs[i];
  let appName;
  try { appName = proc.name(); } catch(e) { continue; }

  const appInfo = { name: appName, bundleId: null, context: null };

  try { appInfo.bundleId = proc.bundleIdentifier(); } catch(e) {}

  // App-specific context capture
  try {
    if (appName === "Code" || appName === "Visual Studio Code" || appName === "Cursor") {
      const wins = proc.windows();
      const folders = [];
      for (let j = 0; j < wins.length; j++) {
        try {
          const title = wins[j].name();
          // VS Code/Cursor titles: "filename — folder" or just "folder"
          if (title) {
            const parts = title.split(" — ");
            const folder = parts[parts.length - 1].trim();
            if (folder && folders.indexOf(folder) === -1) folders.push(folder);
          }
        } catch(e) {}
      }
      if (folders.length > 0) appInfo.context = { type: "editor", folders: folders };
    }
    else if (appName === "Google Chrome") {
      try {
        const browser = Application("Google Chrome");
        const windowData = [];
        const bwins = browser.windows();
        for (let j = 0; j < bwins.length; j++) {
          const tabs = bwins[j].tabs();
          const urls = [];
          let activeIdx = 0;
          try { activeIdx = bwins[j].activeTabIndex() - 1; } catch(e) {}
          for (let k = 0; k < tabs.length; k++) {
            try { urls.push(tabs[k].url()); } catch(e) {}
          }
          windowData.push({ urls: urls, activeTab: activeIdx });
        }
        if (windowData.length > 0) appInfo.context = { type: "chrome", windows: windowData };
      } catch(e) {}
    }
    else if (appName === "Safari") {
      try {
        const browser = Application("Safari");
        const windowData = [];
        const bwins = browser.windows();
        for (let j = 0; j < bwins.length; j++) {
          const tabs = bwins[j].tabs();
          const urls = [];
          for (let k = 0; k < tabs.length; k++) {
            try { urls.push(tabs[k].url()); } catch(e) {}
          }
          windowData.push({ urls: urls });
        }
        if (windowData.length > 0) appInfo.context = { type: "safari", windows: windowData };
      } catch(e) {}
    }
    else if (appName === "Finder") {
      try {
        const finder = Application("Finder");
        const fwins = finder.finderWindows();
        const paths = [];
        for (let j = 0; j < fwins.length; j++) {
          try {
            const target = fwins[j].target();
            const url = target.url();
            paths.push(decodeURIComponent(url.replace("file://", "")));
          } catch(e) {}
        }
        if (paths.length > 0) appInfo.context = { type: "finder", paths: paths };
      } catch(e) {}
    }
  } catch(e) {}

  session.apps.push(appInfo);

  // Capture all windows with position, size, display, fullscreen
  try {
    const wins = proc.windows();
    for (let j = 0; j < wins.length; j++) {
      const win = wins[j];
      try {
        const pos = win.position();
        const sz = win.size();
        const title = win.name();

        // Detect fullscreen: window size matches a display's full dimensions
        let fullscreen = false;
        let display = displayForPoint(pos[0], pos[1]);
        for (let d = 0; d < session.displays.length; d++) {
          const disp = session.displays[d];
          if (Math.abs(sz[0] - disp.width) < 2 && Math.abs(sz[1] - disp.height) < 50) {
            if (Math.abs(pos[0] - disp.x) < 2) {
              fullscreen = true;
              display = d;
              break;
            }
          }
        }

        session.windows.push({
          app: appName,
          title: title,
          x: pos[0],
          y: pos[1],
          width: sz[0],
          height: sz[1],
          display: display,
          fullscreen: fullscreen
        });
      } catch(e) {}
    }
  } catch(e) {}
}

JSON.stringify(session, null, 2);
JXA

  # Print summary
  python3 -c "
import json, sys
s = json.load(sys.stdin)
apps = len(s.get('apps', []))
wins = len(s.get('windows', []))
displays = len(s.get('displays', []))
print(f\"Saved session '\033[1m${name}\033[0m': {apps} apps, {wins} windows, {displays} display(s)\")
print(f'  → ${file}')
# List apps
for a in sorted(s.get('apps',[]), key=lambda x: x['name']):
    ctx = ''
    if a.get('context'):
        t = a['context'].get('type','')
        if t == 'editor':
            folders = a['context'].get('folders',[])
            ctx = f' [{', '.join(folders)}]'
        elif t in ('chrome','safari'):
            total = sum(len(w.get('urls',[])) for w in a['context'].get('windows',[]))
            ctx = f' [{total} tabs]'
        elif t == 'finder':
            ctx = f' [{len(a[\"context\"].get(\"paths\",[]))} folders]'
    print(f'  • {a[\"name\"]}{ctx}')
" < "$file"
}

cmd_restore() {
  local name="$1"
  local file="${SESSIONS_DIR}/${name}.json"

  if [ ! -f "$file" ]; then
    echo "Error: session '${name}' not found" >&2
    exit 1
  fi

  echo "Restoring session '${name}'..."

  osascript -l JavaScript - "$file" <<'JXA'
ObjC.import('Foundation');

const path = $.NSProcessInfo.processInfo.arguments.objectAtIndex(4).js;
const data = $.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null).js;
const session = JSON.parse(data);
const se = Application("System Events");
const messages = [];

const skipRestore = /^(Finder|Spotlight|Dock|SystemUIServer|Control Center|Notification Center|WindowServer)$/;

// Phase 1: Open all apps
for (const appInfo of session.apps) {
  if (skipRestore.test(appInfo.name)) continue;
  try {
    // Use context to open specific content
    if (appInfo.context) {
      if (appInfo.context.type === "editor" && appInfo.context.folders) {
        // Open VS Code/Cursor with specific folders
        for (const folder of appInfo.context.folders) {
          try {
            const app = Application.currentApplication();
            app.includeStandardAdditions = true;
            // Use 'open' command which handles VS Code URIs
            const cmd = appInfo.name === "Cursor"
              ? `open -a "Cursor" --args "${folder}"`
              : `open -a "Visual Studio Code" --args "${folder}"`;
            app.doShellScript(cmd);
          } catch(e) {
            messages.push(`  Could not open folder: ${folder}`);
          }
        }
      }
      else if (appInfo.context.type === "chrome" && appInfo.context.windows) {
        try {
          const chrome = Application("Google Chrome");
          chrome.activate();
          delay(1);
          for (const winData of appInfo.context.windows) {
            if (winData.urls && winData.urls.length > 0) {
              // Open first URL in new window, rest as tabs
              chrome.windows.push(chrome.Window({ url: winData.urls[0] }));
              // Slight delay for window creation
              delay(0.5);
              const newWin = chrome.windows[0]; // most recent
              for (let i = 1; i < winData.urls.length; i++) {
                try {
                  const tab = chrome.Tab({ url: winData.urls[i] });
                  newWin.tabs.push(tab);
                } catch(e) {}
              }
            }
          }
        } catch(e) {
          messages.push(`  Could not restore Chrome tabs`);
        }
      }
      else if (appInfo.context.type === "safari" && appInfo.context.windows) {
        try {
          const safari = Application("Safari");
          safari.activate();
          delay(1);
          for (const winData of appInfo.context.windows) {
            if (winData.urls && winData.urls.length > 0) {
              safari.Document().make();
              delay(0.5);
              const newWin = safari.windows[0];
              newWin.currentTab.url = winData.urls[0];
              for (let i = 1; i < winData.urls.length; i++) {
                try {
                  const tab = safari.Tab({ url: winData.urls[i] });
                  newWin.tabs.push(tab);
                } catch(e) {}
              }
            }
          }
        } catch(e) {
          messages.push(`  Could not restore Safari tabs`);
        }
      }
      else if (appInfo.context.type === "finder" && appInfo.context.paths) {
        try {
          const finder = Application("Finder");
          for (const p of appInfo.context.paths) {
            try {
              finder.openFolder(Path(p));
            } catch(e) {}
          }
        } catch(e) {}
      }
      else {
        // Generic: just launch the app
        try {
          const app = Application(appInfo.name);
          app.activate();
        } catch(e) {
          if (appInfo.bundleId) {
            try {
              const ca = Application.currentApplication();
              ca.includeStandardAdditions = true;
              ca.doShellScript(`open -b "${appInfo.bundleId}"`);
            } catch(e2) {
              messages.push(`  Could not open: ${appInfo.name}`);
            }
          }
        }
      }
    } else {
      // No context, just launch
      try {
        const app = Application(appInfo.name);
        app.activate();
      } catch(e) {
        if (appInfo.bundleId) {
          try {
            const ca = Application.currentApplication();
            ca.includeStandardAdditions = true;
            ca.doShellScript(`open -b "${appInfo.bundleId}"`);
          } catch(e2) {
            messages.push(`  Could not open: ${appInfo.name}`);
          }
        }
      }
    }
  } catch(e) {
    messages.push(`  Could not open: ${appInfo.name}`);
  }
}

// Phase 2: Wait for apps to launch
delay(3);

// Phase 3: Reposition windows
let repositioned = 0;
const matched = {};

for (const w of session.windows) {
  try {
    const proc = se.processes.byName(w.app);
    const wins = proc.windows();

    // Find best match by title (avoid reusing same window)
    let target = null;
    let targetIdx = -1;
    for (let i = 0; i < wins.length; i++) {
      const key = `${w.app}:${i}`;
      if (matched[key]) continue;
      try {
        if (wins[i].name() === w.title) {
          target = wins[i];
          targetIdx = i;
          break;
        }
      } catch(e) {}
    }
    // Fallback: first unmatched window
    if (!target) {
      for (let i = 0; i < wins.length; i++) {
        const key = `${w.app}:${i}`;
        if (!matched[key]) {
          target = wins[i];
          targetIdx = i;
          break;
        }
      }
    }

    if (target && targetIdx >= 0) {
      matched[`${w.app}:${targetIdx}`] = true;
      target.position = [w.x, w.y];
      target.size = [w.width, w.height];
      repositioned++;
    }
  } catch(e) {}
}

const result = `Restored: ${session.apps.length} apps, ${repositioned}/${session.windows.length} windows positioned`;
if (messages.length > 0) {
  result + "\n" + messages.join("\n");
} else {
  result;
}
JXA

  echo "Done."
}

cmd_close() {
  echo "Closing all non-essential apps..."

  osascript -l JavaScript <<'JXA'
const se = Application("System Events");
const keep = /^(Finder|Dock|SystemUIServer|Control Center|Notification Center|WindowServer|Spotlight|Terminal|iTerm2?|loginwindow)$/;
const procs = se.processes.whose({backgroundOnly: false});
const closed = [];

for (let i = 0; i < procs.length; i++) {
  try {
    const name = procs[i].name();
    if (keep.test(name)) continue;
    try {
      const app = Application(name);
      app.quit();
      closed.push(name);
    } catch(e) {}
  } catch(e) {}
}

`Closed ${closed.length} apps: ${closed.join(', ')}`;
JXA
}

cmd_list() {
  local found=0
  for file in "${SESSIONS_DIR}"/*.json; do
    [ -f "$file" ] || continue
    found=1
    local name
    name=$(basename "$file" .json)
    python3 -c "
import json, sys
s = json.load(sys.stdin)
apps = len(s.get('apps', []))
wins = len(s.get('windows', []))
saved = s.get('savedAt', 'unknown')[:16].replace('T', ' ')
print(f'  \033[1m${name}\033[0m  {apps} apps, {wins} windows  ({saved})')
" < "$file"
  done
  if [ "$found" -eq 0 ]; then
    echo "No saved sessions. Use 'ws save <name>' to create one."
  fi
}

cmd_show() {
  local name="$1"
  local file="${SESSIONS_DIR}/${name}.json"

  if [ ! -f "$file" ]; then
    echo "Error: session '${name}' not found" >&2
    exit 1
  fi

  python3 -c "
import json, sys
s = json.load(sys.stdin)
saved = s.get('savedAt', 'unknown')[:19].replace('T', ' ')
displays = s.get('displays', [])
apps = s.get('apps', [])
windows = s.get('windows', [])

print(f'Session: \033[1m${name}\033[0m')
print(f'Saved:   {saved}')
print(f'Displays: {len(displays)}')
for i, d in enumerate(displays):
    print(f'  Display {i}: {int(d[\"width\"])}x{int(d[\"height\"])} at ({int(d[\"x\"])},{int(d[\"y\"])})')
print()

# Group windows by app
app_wins = {}
for w in windows:
    app_wins.setdefault(w['app'], []).append(w)

# Build app context map
app_ctx = {}
for a in apps:
    app_ctx[a['name']] = a.get('context')

print(f'Apps ({len(apps)}):')
for a in sorted(apps, key=lambda x: x['name']):
    name = a['name']
    wins = app_wins.get(name, [])
    ctx = a.get('context')

    # Context info
    extra = ''
    if ctx:
        t = ctx.get('type','')
        if t == 'editor':
            folders = ctx.get('folders', [])
            extra = f'  folders: {\", \".join(folders)}'
        elif t in ('chrome', 'safari'):
            for wdata in ctx.get('windows', []):
                urls = wdata.get('urls', [])
                extra += f'  {len(urls)} tabs'
        elif t == 'finder':
            paths = ctx.get('paths', [])
            extra = f'  paths: {\", \".join(paths)}'

    print(f'  {name} ({len(wins)} window{\"s\" if len(wins)!=1 else \"\"})')
    if extra:
        print(f'   {extra}')
    for w in wins:
        title = w.get('title','(untitled)')
        if len(title) > 55:
            title = title[:52] + '...'
        fs = ' [fullscreen]' if w.get('fullscreen') else ''
        disp = f'display {w.get(\"display\", 0)}'
        print(f'    {title}')
        print(f'      {disp}  [{w[\"x\"]},{w[\"y\"]} {w[\"width\"]}x{w[\"height\"]}]{fs}')
" < "$file"
}

cmd_delete() {
  local name="$1"
  local file="${SESSIONS_DIR}/${name}.json"

  if [ ! -f "$file" ]; then
    echo "Error: session '${name}' not found" >&2
    exit 1
  fi

  rm "$file"
  echo "Deleted session '${name}'"
}

# --- Main ---

if [ $# -lt 1 ]; then
  usage
  exit 1
fi

case "$1" in
  save)
    [ $# -ge 2 ] || { echo "Usage: ws save <name>" >&2; exit 1; }
    cmd_save "$2"
    ;;
  restore)
    [ $# -ge 2 ] || { echo "Usage: ws restore <name>" >&2; exit 1; }
    cmd_restore "$2"
    ;;
  close)
    cmd_close
    ;;
  list)
    cmd_list
    ;;
  show)
    [ $# -ge 2 ] || { echo "Usage: ws show <name>" >&2; exit 1; }
    cmd_show "$2"
    ;;
  delete)
    [ $# -ge 2 ] || { echo "Usage: ws delete <name>" >&2; exit 1; }
    cmd_delete "$2"
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    echo "Unknown command: $1" >&2
    usage
    exit 1
    ;;
esac
