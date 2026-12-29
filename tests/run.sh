#!/usr/bin/env bash
# Tests for llmsessions and llmsetup, run against fake data in a temp folder.
# Nothing outside that folder is read or changed. Usage: tests/run.sh
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export UV_CACHE_DIR=${UV_CACHE_DIR:-$(uv cache dir)}
export UV_PYTHON_INSTALL_DIR=${UV_PYTHON_INSTALL_DIR:-$(uv python dir)}
T=$(cd "$(mktemp -d)" && pwd -P)   # the real path, as Claude records folders
H=$T/home            # fake $HOME
P=$H/work/proj       # a project folder with an llmsetup store
helper=
trap '[[ -n $helper ]] && kill "$helper" 2>/dev/null; rm -rf "${T:?}"' EXIT

fails=0
check() {  # check <description> <bash condition>
  if eval "$2"; then printf '  ok    %s\n' "$1"; else printf '  FAIL  %s\n' "$1"; fails=$((fails + 1)); fi
}

# ---------- fake Claude data ----------
session() {  # session <file> <cwd> <age, e.g. 2H> [extra JSON lines…]
  local file=$1 cwd=$2 age=$3; shift 3
  mkdir -p "$(dirname "$file")"
  { printf '{"type":"attachment","cwd":"%s"}\n' "$cwd"; printf '%s\n' "$@"; } > "$file"
  touch -t "$(date -v-"$age" +%Y%m%d%H%M.%S)" "$file"
}
user='{"type":"user","message":{"content":"hi"}}'
G=$H/.claude
session "$G/projects/-proj/s1.jsonl" "$P" 2H "$user" '{"type":"ai-title","aiTitle":"ai name"}' '{"type":"custom-title","customTitle":"First"}'
session "$G/projects/-proj/s1/subagents/a.jsonl" "$P" 2H "$user"
session "$G/projects/-proj/s2.jsonl" "$P" 3H "$user" '{"type":"ai-title","aiTitle":"Second"}'
session "$G/projects/-proj/s3.jsonl" "$P" 4H                      # no user message: hidden
session "$G/projects/-proj/s4.jsonl" "$P" 1H "$user" '{"type":"custom-title","customTitle":"Open one"}'
session "$G/projects/-other/o1.jsonl" "$H/work/other" 5d "$user"   # folder no longer exists
# Kept where Claude looks for this folder's sessions, but recorded in the folder's old place.
K=$(printf '%s' "$P" | tr -c 'a-zA-Z0-9' -)
session "$G/projects/$K/m1.jsonl" "$H/work/old-name" 6H "$user" '{"type":"custom-title","customTitle":"From before the rename"}'
mkdir -p "$G/file-history/s1" "$G/todos" "$G/sessions" "$G/projects/-proj/memory" "$P/.claude-home"
echo v1 > "$G/file-history/s1/v1"
echo '[]' > "$G/todos/s1-agent.json"
echo '[]' > "$G/todos/s10-agent.json"                             # different session, shared prefix
echo notes > "$G/projects/-proj/memory/MEMORY.md"
sleep 300 & helper=$!                                               # stands in for an open session
printf '{"pid":%d,"sessionId":"s4"}\n' "$helper" > "$G/sessions/$helper.json"
in_home() {  # run a command in the fake home, outside any direnv shell
  env -u CLAUDE_CONFIG_DIR -u DIRENV_DIR -u DIRENV_FILE -u DIRENV_DIFF -u DIRENV_WATCHES \
    HOME="$H" XDG_DATA_HOME="$H/.local/share" XDG_CONFIG_HOME="$H/.config" "$@"
}
# The project is set up the way llmsetup does it, with the real direnv.
mkdir -p "$H/.config/direnv/lib"
ln -s "$repo/direnv/llmsetup.sh" "$H/.config/direnv/lib/llmsetup.sh"
echo 'use llmsetup' > "$P/.envrc"
(cd "$P" && in_home direnv allow)

sessions() {  # sessions <folder> <CLAUDE_CONFIG_DIR or ""> [args…]
  local dir=$1 cfg=$2; shift 2
  (cd "$dir" && in_home COLUMNS=120 ${cfg:+CLAUDE_CONFIG_DIR="$cfg"} "$repo/bin/llmsessions" "$@" < /dev/null 2>&1)
}
files() { (cd "$H" && find . -type f | sort); }

echo "llmsessions"
out=$(sessions "$P" "")
check "lists this folder's sessions with titles" '[[ $out == *First* && $out == *Second* && $out == *"Open one"* ]]'
check "custom title wins over the AI title" '[[ $out != *"ai name"* ]]'
check "lists a session recorded under the folder's old name" '[[ $out == *"From before the rename"* ]]'
check "hides sessions without a user message" '[[ $(grep -c global <<< "$out") == 4 ]]'
out=$(sessions "$H" "" -a)
check "overview counts sessions per folder" '[[ $out == *"global         4  ~/work/proj"* && $out != *old-name* ]]'
check "overview marks deleted folders" '[[ $out == *"~/work/other (gone)"* ]]'

before=$(files)
out=$(sessions "$P" "" --to-folder -n)
check "dry run changes nothing" '[[ $(files) == "$before" ]]'
check "finds the folder's config through direnv, outside a direnv shell" '[[ $out == *"would move"* ]]'

out=$(sessions "$P" "" --to-folder)
F=$P/.claude-home
check "moves the transcript and its subagents" '[[ -f $F/projects/-proj/s1.jsonl && -f $F/projects/-proj/s1/subagents/a.jsonl ]]'
check "moves the session recorded under the old name" '[[ -f $F/projects/$K/m1.jsonl && ! -e $G/projects/$K/m1.jsonl ]]'
check "moves file-history and todos of the session" '[[ -f $F/file-history/s1/v1 && -f $F/todos/s1-agent.json ]]'
check "leaves another session with the same prefix" '[[ -f $G/todos/s10-agent.json && ! -e $F/todos/s10-agent.json ]]'
check "skips a session that is still open" '[[ $out == *"Open one: still running"* && -f $G/projects/-proj/s4.jsonl ]]'
check "moves Claude's memory for the folder" '[[ -f $F/projects/-proj/memory/MEMORY.md ]]'
check "listing shows the moved sessions in the folder store" '[[ $(grep -c folder <<< "$out") -ge 2 ]]'

sessions "$P" "$P/.claude-home" --to-global > /dev/null
check "moving back restores every file" '[[ $(files) == "$before" ]]'
out=$(sessions "$H/work" "$P/.claude-home" --to-folder)   # CLAUDE_CONFIG_DIR left from another folder
check "refuses --to-folder without an llmsetup store" '[[ $out == *"run llmsetup here first"* ]]'

N=$H/work/notes                    # set up, with only Claude's notes left in ~/.claude
KN=$(printf '%s' "$N" | tr -c 'a-zA-Z0-9' -)
mkdir -p "$N" "$G/projects/$KN/memory" "$N/.claude-home/projects/$KN/memory"   # Claude made an empty one
echo notes > "$G/projects/$KN/memory/MEMORY.md"
echo 'use llmsetup' > "$N/.envrc"
(cd "$N" && in_home direnv allow)
out=$(sessions "$N" "" --to-folder)
check "names the notes when moving them" '[[ $out == *"moved      Claude'"'"'s notes for this folder → folder store"* ]]'
check "moves Claude's notes even with no sessions left" \
  '[[ -f $N/.claude-home/projects/$KN/memory/MEMORY.md && ! -e $G/projects/$KN ]]'

# ---------- llmsetup with stand-in claude, codex and direnv ----------
mkdir -p "$T/stub" "$T/state" "$H/work/new"
echo 1 > "$T/state/claude"; echo 1 > "$T/state/codex"     # 1 = not logged in
cat > "$T/stub/claude" <<EOF
#!/bin/sh
echo "claude \$*" >> "$T/calls"
case "\$1 \$2" in
  "auth status") exit \$(cat "$T/state/claude") ;;
  "auth login") echo 0 > "$T/state/claude" ;;
  "plugin install") mkdir -p "\$CLAUDE_CONFIG_DIR/plugins"
    echo '{"plugins":{"codex@openai-codex":[]}}' > "\$CLAUDE_CONFIG_DIR/plugins/installed_plugins.json" ;;
esac
EOF
cat > "$T/stub/codex" <<EOF
#!/bin/sh
echo "codex \$*" >> "$T/calls"
case "\$*" in
  "login status") exit \$(cat "$T/state/codex") ;;
  "login") echo 0 > "$T/state/codex" ;;
esac
EOF
printf '#!/bin/sh\necho "direnv $*" >> "%s/calls"\n' "$T" > "$T/stub/direnv"
cat > "$T/stub/llmsessions" <<EOF
#!/bin/sh
echo "llmsessions \$*" >> "$T/calls"
case "\$*" in
  *-n*) cat "$T/state/preview" ;;
  *) echo 'moved      "Old chat" → folder store (2 items)' ;;
esac
EOF
chmod +x "$T/stub/"*

setup() {  # setup <folder> [args…]: run llmsetup there in a clean zsh
  local dir=$1; shift
  (cd "$dir" && HOME="$H" PATH="$T/stub:$PATH" zsh -f -c \
    "source '$repo/zsh/llmsetup.zsh'; llmsetup $*; print \"leak=\${CLAUDE_CONFIG_DIR-none}\"" 2>&1)
}

at_terminal() {  # at_terminal <folder> <answer>: run llmsetup at a terminal, answer when it asks
  (cd "$1" && HOME="$H" PATH="$T/stub:$PATH" uv run --no-project --quiet python - "$2" \
    zsh -f -c "source '$repo/zsh/llmsetup.zsh'; llmsetup" <<'PY'
import os, pty, sys
answer, argv = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(argv[0], argv)
out, asked = b"", False
while True:
    try:
        data = os.read(fd, 4096)
    except OSError:  # the command finished
        break
    if not data:
        break
    out += data
    if not asked and b"[y/N]" in out:
        os.write(fd, answer.encode() + b"\n")
        asked = True
os.waitpid(pid, 0)
print(out.decode(errors="replace").replace("\r", ""))
PY
  )
}

echo "llmsetup"
out=$(setup "$H/work/new" --help)
check "--help explains it and sets nothing up" '[[ $out == *"Usage: llmsetup"* && ! -e $H/work/new/.envrc && ! -s $T/calls ]]'
out=$(setup "$H/work/new" --bogus)
check "an unknown option is refused" '[[ $out == *"unknown option"* && ! -e $H/work/new/.envrc ]]'
out=$(setup "$H/work/new")
check "writes 'use llmsetup' to .envrc" '[[ $(cat "$H/work/new/.envrc") == "use llmsetup" ]]'
check "adds the Codex plugin to the folder's own config" \
  'grep -q "plugin install codex@openai-codex" "$T/calls" && [[ -f $H/work/new/.claude-home/plugins/installed_plugins.json ]]'
check "signs in to Claude and Codex when needed" 'grep -qx "claude auth login" "$T/calls" && grep -qx "codex login" "$T/calls"'
check "leaves the calling shell's settings alone" '[[ $out == *leak=none* ]]'
check "asks nothing about ~/.claude when not at a terminal" '! grep -q llmsessions "$T/calls"'
mkdir -p "$H/work/move-yes" "$H/work/move-no"
: > "$T/calls"
printf '%s\n' 'would move "Old chat" → folder store (2 items)' \
  "would move Claude's notes for this folder (5 notes) → folder store" > "$T/state/preview"
out=$(at_terminal "$H/work/move-yes" y)
check "at a terminal, lists what's still in ~/.claude and asks" '[[ $out == *"Old chat"* && $out == *"[y/N]"* ]]'
check "says it found 1 session and the notes" '[[ $out == *"still has 1 Claude session and Claude'"'"'s notes in ~/.claude:"* ]]'
check "moves it on yes" 'grep -qx "llmsessions --to-folder" "$T/calls"'
: > "$T/calls"
echo "would move Claude's notes for this folder (5 notes) → folder store" > "$T/state/preview"
out=$(at_terminal "$H/work/move-no" n)
check "says when it found only notes" '[[ $out == *"still has Claude'"'"'s notes in ~/.claude (no sessions):"* && $out == *"(5 notes)"* ]]'
check "leaves it on no" '! grep -qx "llmsessions --to-folder" "$T/calls" && [[ $out == *"left them in ~/.claude"* ]]'
: > "$T/calls"
out=$(setup "$H/work/new")
check "second run says it's already set up" '[[ $out == *"already set up"* ]]'
check "second run installs and signs in to nothing" '! grep -qE "install|auth login|^codex login$" "$T/calls"'
out=$(setup "$H")
check "refuses to run in ~" '[[ $out == *"refusing to run in ~"* && ! -e $H/.envrc ]]'

# ---------- codex update in a set-up folder ----------
S=$T/inst/packages/standalone   # a Codex from its own installer, whose home is $T/inst
mkdir -p "$S/releases/1.0/bin" "$T/own/bin" "$T/other/bin"
printf '#!/bin/sh\necho "home=$CODEX_HOME args=$*"\n' | tee "$S/releases/1.0/bin/codex" > "$T/other/bin/codex"
chmod +x "$S/releases/1.0/bin/codex" "$T/other/bin/codex"
ln -s "$S/releases/1.0" "$S/current"
ln -s "$S/current/bin/codex" "$T/own/bin/codex"
codex_in() {  # codex_in <CODEX_HOME> <folder with codex> [args…]: run codex in a clean zsh
  local home=$1 bin=$2; shift 2
  CODEX_HOME=$home PATH="$bin:$PATH" zsh -f -c "source '$repo/zsh/llmsetup.zsh'; codex $*" 2>&1
}

echo "codex update"
check "runs with the home Codex was installed in" \
  '[[ $(codex_in "$P/.codex-home" "$T/own/bin" update) == "home=$T/inst args=update" ]]'
check "other codex commands keep the folder's home" \
  '[[ $(codex_in "$P/.codex-home" "$T/own/bin" login status) == "home=$P/.codex-home args=login status" ]]'
check "a home that isn't llmsetup's is left alone" \
  '[[ $(codex_in "$T/mine" "$T/own/bin" update) == "home=$T/mine args=update" ]]'
check "a Codex installed another way is left alone" \
  '[[ $(codex_in "$P/.codex-home" "$T/other/bin" update) == "home=$P/.codex-home args=update" ]]'

# ---------- agy in a set-up folder ----------
mkdir -p "$T/agy/bin"
printf '#!/bin/sh\necho "args=$*"\n' > "$T/agy/bin/agy"
chmod +x "$T/agy/bin/agy"
agy_in() {  # agy_in <CLAUDE_CONFIG_DIR or ""> [args…]: run agy in a clean zsh
  local cfg=$1; shift
  env -u CLAUDE_CONFIG_DIR ${cfg:+CLAUDE_CONFIG_DIR="$cfg"} PATH="$T/agy/bin:$PATH" \
    zsh -f -c "source '$repo/zsh/llmsetup.zsh'; agy $*" 2>&1
}

echo "agy"
check "uses the folder's own .agy-home" \
  '[[ $(agy_in "$P/.claude-home" -p hi) == "args=--gemini_dir=$P/.agy-home -p hi" ]]'
check "outside a set-up folder, agy is left alone" '[[ $(agy_in "" -p hi) == "args=-p hi" ]]'
check "a config folder that isn't llmsetup's is left alone" '[[ $(agy_in "$T/mine" -p hi) == "args=-p hi" ]]'

# ---------- install.sh / uninstall.sh, the way curl runs them ----------
src=$T/src                      # this checkout's current files as a git repo to install from
mkdir -p "$src"
(cd "$repo" && tar --exclude=.git -cf - .) | (cd "$src" && tar -xf -)
git -C "$src" init -q -b main
git -C "$src" add -A
git -C "$src" -c user.name=test -c user.email=test@example.invalid commit -q -m test
I=$T/fresh                      # another fake home
mkdir -p "$I/.local/bin" "$I/work/p" "$I/.local/share/direnv/allow"
echo 'export KEEP=1' > "$I/.zshrc"
echo 'my own script' > "$I/.local/bin/llmsessions"
echo 'use llmsetup' > "$I/work/p/.envrc"
echo "$I/work/p/.envrc" > "$I/.local/share/direnv/allow/p"

piped() {  # piped <script>: run it like `curl … | bash`, in the fake home
  env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u ZDOTDIR -u LLMSETUP_DIR HOME="$I" GIT_CONFIG_NOSYSTEM=1 \
    LLMSETUP_REPO="file://$src" bash < "$src/$1" 2>&1
}
copy=$I/.local/share/llmsetup

echo "install / uninstall"
out=$(piped install.sh)
check "one-liner downloads llmsetup" '[[ -f $copy/zsh/llmsetup.zsh ]]'
check "links llmsessions and the direnv helper into the copy" \
  '[[ $(readlink "$I/.local/bin/llmsessions") == "$copy/bin/llmsessions" && $(readlink "$I/.config/direnv/lib/llmsetup.sh") == "$copy/direnv/llmsetup.sh" ]]'
check "keeps a different existing llmsessions as .bak" '[[ $(cat "$I/.local/bin/llmsessions.bak") == "my own script" ]]'
check "adds the zsh line and keeps the rest of .zshrc" 'grep -q "zsh/llmsetup.zsh" "$I/.zshrc" && grep -qx "export KEEP=1" "$I/.zshrc"'
check "adds its entries to the global gitignore" \
  'grep -qx .claude-home/ "$I/.config/git/ignore" && grep -qx .codex-home/ "$I/.config/git/ignore" && grep -qx .agy-home/ "$I/.config/git/ignore"'
out=$(piped install.sh)
check "running it again updates instead of downloading" '[[ $out == *"updated ~/.local/share/llmsetup"* ]]'
check "running it again adds nothing twice" \
  '[[ $(grep -c llmsetup.zsh "$I/.zshrc") == 1 && $(grep -cx .claude-home/ "$I/.config/git/ignore") == 1 ]]'

out=$(piped uninstall.sh)
check "uninstall removes the links and puts back the old file" \
  '[[ ! -e $I/.config/direnv/lib/llmsetup.sh && $(cat "$I/.local/bin/llmsessions") == "my own script" && ! -e $I/.local/bin/llmsessions.bak ]]'
check "uninstall removes only the llmsetup line from .zshrc" '! grep -q llmsetup.zsh "$I/.zshrc" && grep -qx "export KEEP=1" "$I/.zshrc"'
check "uninstall deletes the downloaded copy" '[[ ! -e $copy ]]'
check "uninstall lists folders that still use llmsetup" '[[ $out == *"~/work/p"* ]]'
check "uninstall keeps the gitignore entries" 'grep -qx .claude-home/ "$I/.config/git/ignore"'
out=$(piped uninstall.sh); status=$?
check "running uninstall again is harmless" '[[ $status == 0 && $(cat "$I/.local/bin/llmsessions") == "my own script" ]]'

echo
if (( fails )); then echo "$fails failed"; exit 1; fi
echo "all passed"
