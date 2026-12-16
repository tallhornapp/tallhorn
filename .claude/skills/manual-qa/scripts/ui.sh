#!/usr/bin/env bash
# Drive and observe a running macOS app for manual QA (Accessibility + screencapture).
#
#   ui.sh launch <App.app> [--fresh] [--env K=V]…   launch a build from app/build (fresh = isolated data dir);
#                                       --env passes launch hooks, e.g. BISON_SAMPLE_CATALOG=1 or the agents' port/token
#   ui.sh resize <w> <h> [window#]      move the window to (40, 40) and resize it (940x600 is the minimum)
#   ui.sh front                         bring the app to the front
#   ui.sh windows                       list windows (title, position, size)
#   ui.sh tree [depth] [window#]        dump the accessibility tree (default depth 6, window 1)
#   ui.sh find <text>                   list elements whose name/description/value contains text
#   ui.sh click <text> [nth]            AXPress the nth (default 1) element whose name/description equals text
#   ui.sh clickxy <x> <y>               click at screen coordinates
#   ui.sh type <text>                   type text into the focused element
#   ui.sh key <combo>                   e.g. cmd+t, cmd+shift+k, return, escape, tab, down
#   ui.sh menu <Menu> <Item> [Sub]      pick a menu bar item
#   ui.sh shot <name> [window#]         screenshot one window  -> $QA_OUT/shots/<name>.png
#   ui.sh screen <name>                 screenshot the whole screen -> $QA_OUT/shots/<name>.png
#   ui.sh appearance light|dark         switch the system appearance
#   ui.sh quit                          quit the app
#   ui.sh doctor                        check Accessibility / Screen Recording permissions
#
# Env: QA_APP (process name, default Tallhorn), QA_OUT (default ./qa-reports/current).
# The terminal / editor running this needs Accessibility and Screen Recording permission
# (System Settings → Privacy & Security).
#
# The Debug build has the same name and bundle ID as the installed Tallhorn, which holds the user's real connections,
# so every command that touches the app refuses while a Tallhorn that isn't a build from this repo is running.
set -euo pipefail

APP="${QA_APP:-Tallhorn}"
OUT="${QA_OUT:-qa-reports/current}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd -P)"
mkdir -p "$OUT/shots"

# Only a Debug build honours the isolation hooks (BISON_DATA_DIR, BISON_QA); a Release build or archive under
# app/build ignores them and opens the user's real data, and so does a Debug build launched without the hooks (from
# Xcode's Run). Anything but an isolated Debug build of this repo counts as foreign.
DEBUG_BUILD="^$REPO/app/build/[^/]*/Build/Products/Debug/$APP.app/"
foreign_app() { # the first running $APP that isn't an isolated Debug build of this repo, if any
  local pid path
  for pid in $(pgrep -x "$APP" || true); do
    path="$(ps -o comm= -p "$pid" || true)"
    if ! printf '%s\n' "$path" | grep -q "$DEBUG_BUILD" \
      || ! ps -E -ww -o command= -p "$pid" | grep -Eq "(^|[[:space:]])BISON_(QA|UI_TEST)=1([[:space:]]|$)"; then
      echo "$path (pid $pid)"; return
    fi
  done
}

jxa() { osascript -l JavaScript -e "$1" -- "${@:2}"; }

window_bounds() { # prints x y w h of window N
  jxa 'function run(a){const p=Application("System Events").processes.byName(a[0]);
    const w=p.windows[parseInt(a[1])-1]; const [x,y]=w.position(); const [W,H]=w.size();
    return `${x} ${y} ${W} ${H}`;}' "$APP" "${1:-1}"
}

key_combo() { # "cmd+shift+k" -> AppleScript keystroke/key code
  local combo="$1" mods=() key k
  IFS='+' read -ra parts <<<"$combo"
  key="${parts[${#parts[@]}-1]}"
  for k in "${parts[@]:0:${#parts[@]}-1}"; do
    case "$k" in
      cmd|command) mods+=("command down") ;;
      shift) mods+=("shift down") ;;
      opt|option|alt) mods+=("option down") ;;
      ctrl|control) mods+=("control down") ;;
    esac
  done
  local using=""
  if ((${#mods[@]})); then using=" using {$(IFS=,; echo "${mods[*]}")}"; fi
  local code=""
  case "$key" in
    return|enter) code=36 ;; escape|esc) code=53 ;; tab) code=48 ;; space) code=49 ;;
    delete|backspace) code=51 ;; up) code=126 ;; down) code=125 ;; left) code=123 ;; right) code=124 ;;
    pageup) code=116 ;; pagedown) code=121 ;; home) code=115 ;; end) code=119 ;;
  esac
  if [[ -n "$code" ]]; then
    osascript -e "tell application \"System Events\" to key code $code$using"
  else
    osascript -e "tell application \"System Events\" to keystroke \"$key\"$using"
  fi
}

cmd="${1:-}"; shift || true
case "$cmd" in
  doctor|appearance|"") ;;
  *)
    other="$(foreign_app)"
    if [[ -n "$other" ]]; then
      echo "refusing: a $APP that isn't this repo's build is running ($other). It has the user's real data; ask the user to quit it." >&2
      exit 3
    fi ;;
esac
case "$cmd" in
  launch)
    app="${1:?path to .app}"; shift
    fresh=""; extra=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --fresh) fresh=1; shift ;;
        --env) extra+=(--env "${2:?--env K=V}"); shift 2 ;;
        *) echo "unknown launch option $1" >&2; exit 2 ;;
      esac
    done
    if ! printf '%s\n' "$(cd "$app" 2>/dev/null && pwd -P)/" | grep -q "$DEBUG_BUILD"; then
      echo "refusing: $app is not a Debug build under $REPO/app/build (…/Build/Products/Debug/$APP.app); a Release build or an installed $APP opens the user's real data" >&2
      exit 3
    fi
    args=(-ApplePersistenceIgnoreState YES)
    if [[ -n "$fresh" ]]; then
      data="$(mktemp -d /tmp/bison-qa-data.XXXX)"
      echo "BISON_DATA_DIR=$data"
      open -n -F --env BISON_DATA_DIR="$data" --env BISON_QA=1 ${extra[@]+"${extra[@]}"} "$app" --args "${args[@]}"
    else
      open -n --env BISON_QA=1 ${extra[@]+"${extra[@]}"} "$app" --args "${args[@]}"
    fi
    for _ in $(seq 1 50); do
      if jxa 'function run(a){return Application("System Events").processes.byName(a[0]).windows.length}' "$APP" 2>/dev/null | grep -qv '^0$'; then
        echo "launched"; exit 0; fi
      sleep 0.2
    done
    echo "app did not show a window within 10s" >&2; exit 1 ;;
  front) osascript -e "tell application \"$APP\" to activate" ;;
  resize)
    osascript -e "tell application \"System Events\" to tell process \"$APP\" to set position of window ${3:-1} to {40, 40}" \
      -e "tell application \"System Events\" to tell process \"$APP\" to set size of window ${3:-1} to {${1:?width}, ${2:?height}}" >/dev/null
    window_bounds "${3:-1}" | awk '{print $3 "x" $4}' ;;
  windows)
    jxa 'function run(a){const p=Application("System Events").processes.byName(a[0]);
      return p.windows().map((w,i)=>`${i+1}. "${w.name()}" @${w.position()} ${w.size().join("x")}`).join("\n")||"no windows";}' "$APP" ;;
  tree)
    jxa 'function run(a){
      const p=Application("System Events").processes.byName(a[0]); const max=parseInt(a[1]); const out=[];
      const g=(f)=>{try{const v=f();return v==null?"":String(v)}catch(e){return ""}};
      function walk(el,d,ind){
        const role=g(()=>el.role()), name=g(()=>el.name()), desc=g(()=>el.description()),
              val=g(()=>el.value()).slice(0,80).replace(/\n/g," "), pos=g(()=>el.position()), size=g(()=>el.size().join("x"));
        out.push(`${"  ".repeat(ind)}${role}${name?` name="${name}"`:""}${desc?` desc="${desc}"`:""}${val?` value="${val}"`:""} @${pos} ${size}`);
        if(d<=0) return; let kids=[]; try{kids=el.uiElements()}catch(e){}
        kids.slice(0,150).forEach(k=>walk(k,d-1,ind+1));
        if(kids.length>150) out.push(`${"  ".repeat(ind+1)}… ${kids.length-150} more`);
      }
      const w=p.windows[parseInt(a[2])-1]; walk(w,max,0); return out.join("\n");}' "$APP" "${1:-6}" "${2:-1}" ;;
  find)
    jxa 'function run(a){
      const p=Application("System Events").processes.byName(a[0]); const q=a[1].toLowerCase(); const out=[];
      const g=(f)=>{try{const v=f();return v==null?"":String(v)}catch(e){return ""}};
      function walk(el,d){ if(d>12) return;
        const s=[g(()=>el.name()),g(()=>el.description()),g(()=>el.value())].join(" | ");
        if(s.toLowerCase().includes(q)) out.push(`${g(()=>el.role())} "${s.slice(0,120)}" @${g(()=>el.position())}`);
        let kids=[]; try{kids=el.uiElements()}catch(e){} kids.slice(0,300).forEach(k=>walk(k,d+1)); }
      p.windows().forEach(w=>walk(w,0)); return out.join("\n")||"no match";}' "$APP" "${1:?text}" ;;
  click)
    jxa 'function run(a){
      const p=Application("System Events").processes.byName(a[0]); const q=a[1]; let n=parseInt(a[2]);
      const g=(f)=>{try{const v=f();return v==null?"":String(v)}catch(e){return ""}};
      let hit=null;
      function walk(el,d){ if(hit||d>12) return;
        if(g(()=>el.name())===q||g(()=>el.description())===q||g(()=>el.title())===q){ if(--n===0){hit=el;return;} }
        let kids=[]; try{kids=el.uiElements()}catch(e){} for(const k of kids.slice(0,300)){walk(k,d+1); if(hit) return;} }
      p.windows().forEach(w=>walk(w,0));
      if(!hit) throw new Error(`no element named "${q}"`);
      try{ hit.actions.byName("AXPress").perform(); }catch(e){ Application("System Events").click(hit); }
      return `clicked ${g(()=>hit.role())} "${q}"`;}' "$APP" "${1:?text}" "${2:-1}" ;;
  clickxy)
    osascript -e "tell application \"System Events\" to click at {${1:?x}, ${2:?y}}" ;;
  type)
    osascript -e 'on run argv' -e 'tell application "System Events" to keystroke (item 1 of argv)' -e 'end run' -- "${1:?text}" ;;
  key) key_combo "${1:?combo}" ;;
  menu)
    if [[ $# -ge 3 ]]; then
      osascript -e "tell application \"System Events\" to tell process \"$APP\" to click menu item \"$3\" of menu 1 of menu item \"$2\" of menu 1 of menu bar item \"$1\" of menu bar 1"
    else
      osascript -e "tell application \"System Events\" to tell process \"$APP\" to click menu item \"${2:?item}\" of menu 1 of menu bar item \"${1:?menu}\" of menu bar 1"
    fi ;;
  shot)
    name="${1:?name}"; read -r x y w h < <(window_bounds "${2:-1}")
    screencapture -x -o -R "${x},${y},${w},${h}" "$OUT/shots/$name.png"
    echo "$OUT/shots/$name.png" ;;
  screen)
    screencapture -x "$OUT/shots/${1:?name}.png"; echo "$OUT/shots/$1.png" ;;
  appearance)
    case "${1:?light|dark}" in
      dark)  osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true' ;;
      light) osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false' ;;
    esac ;;
  quit) osascript -e "tell application \"$APP\" to quit" ;;
  doctor)
    ok=0
    if osascript -e 'tell application "System Events" to get name of first process' >/dev/null 2>&1; then
      echo "✓ Accessibility / Automation (System Events) works"
    else
      echo "✗ Accessibility: allow your terminal/editor in System Settings → Privacy & Security → Accessibility"; ok=1
    fi
    tmp="$(mktemp -t qa-shot).png"
    if screencapture -x "$tmp" 2>/dev/null && [[ -s "$tmp" ]]; then
      echo "✓ Screen Recording works"
    else
      echo "✗ Screen Recording: allow your terminal/editor in System Settings → Privacy & Security → Screen & System Audio Recording, then restart it"; ok=1
    fi
    rm -f "$tmp"
    command -v npx >/dev/null && echo "✓ npx available" || { echo "✗ Node/npx missing (brew install node)"; ok=1; }
    exit $ok ;;
  *) awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "$0"; exit 2 ;;
esac
