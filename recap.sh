#!/bin/sh
set -eu

# Ensure Homebrew binaries are visible in non-interactive shells
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

# OS detection
OS_NAME="$(uname -s)"
is_macos() { [ "$OS_NAME" = "Darwin" ]; }
is_linux() { [ "$OS_NAME" = "Linux" ]; }

### -------------------------
### Config
### -------------------------

CONFIG_DIR="$HOME/.config/recap"
CONFIG_FILE="$CONFIG_DIR/recap.conf"

mkdir -p "$CONFIG_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cat >"$CONFIG_FILE" <<'EOF'
WATCH_DIR="$HOME/recap/recordings"
RESULT_DIR="$HOME/recap/results"
TRANSCRIPT_DIR="$RESULT_DIR/transcripts"
SUMMARY_DIR="$RESULT_DIR/summaries"

WHISPER_MODEL_PATH="$HOME/.cache/whisper/ggml-large-v1.bin"
SUMMARY_MODEL="llama3"
PROMPT_FILE="$HOME/.config/recap/prompt.txt"
# When true and a transcript file already exists, skip re-transcribing
REUSE_TRANSCRIPT="true"
EOF
fi

. "$CONFIG_FILE"

: "${WATCH_DIR:=$HOME/recap/recordings}"
: "${RESULT_DIR:=$HOME/recap/results}"
# If transcripts/summaries not defined by config, derive from RESULT_DIR
: "${TRANSCRIPT_DIR:=$RESULT_DIR/transcripts}"
: "${SUMMARY_DIR:=$RESULT_DIR/summaries}"
: "${WHISPER_MODEL_PATH:=$HOME/.cache/whisper/ggml-large-v1.bin}"
: "${SUMMARY_MODEL:=llama3}"
: "${PROMPT_FILE:=$HOME/.config/recap/prompt.txt}"
# Whether to reuse existing transcript files (skip whisper when present)
: "${REUSE_TRANSCRIPT:=true}"

mkdir -p "$WATCH_DIR" "$TRANSCRIPT_DIR" "$SUMMARY_DIR" "$(dirname "$PROMPT_FILE")"

# Export for child processes (fzf preview, sh -c, etc.)
export WATCH_DIR RESULT_DIR TRANSCRIPT_DIR SUMMARY_DIR WHISPER_MODEL_PATH SUMMARY_MODEL PROMPT_FILE
export REUSE_TRANSCRIPT

HASH_DB="$SUMMARY_DIR/.hashes"
[ -f "$HASH_DB" ] || : >"$HASH_DB"
LOCKS_DIR="$SUMMARY_DIR/.locks"
mkdir -p "$LOCKS_DIR"

IGNORE_FILE="$WATCH_DIR/.recapignore"

[ -f "$PROMPT_FILE" ] || cat >"$PROMPT_FILE" <<'EOF'
Ты — аналитический помощник, который составляет саммари беседы на основе расшифровки разговора.

На основе приведённого ниже текста:
1. Определи участников беседы из контекста (если имена не названы — используй условные обозначения, например «Участник 1», «Менеджер», «Клиент»).
2. Определи общую структуру беседы (этапы, темы, логические блоки).
3. Выдели основные тезисы и ключевые идеи.
4. Отметь принятые решения (если они есть).
5. Выдели важные пункты и договорённости.
6. Перечисли обсуждаемые задачи и действия (если возможно — с указанием ответственных).

Требования к результату:
- Пиши кратко и структурировано.
- Используй простой ASCII-текст, без Markdown.
- Не выдумывай факты — опирайся только на текст беседы.
- Если какая-то информация отсутствует, явно укажи это.
- Результат всегда должен быть на русском языке.

Текст беседы:
EOF

### -------------------------
### Dependency checks
### -------------------------

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1"
    exit 1
  }
}

# Optional alt command checker (any of)
require_any_cmd() {
  for c in "$@"; do
    if command -v "$c" >/dev/null 2>&1; then
      return 0
    fi
  done
  echo "Missing required command (one of): $*" >&2
  exit 1
}

require_cmd whisper-cli
require_cmd ollama
require_cmd fzf
# watcher: fswatch (macOS) or inotifywait (Linux)
require_any_cmd fswatch inotifywait
# hash: shasum (macOS) or sha256sum (Linux)
require_any_cmd shasum sha256sum

cleanup() {
  # Kill any running whisper-cli started by this user
  pkill -TERM whisper-cli 2>/dev/null || true

  # Kill ollama server if running
  pkill -TERM ollama 2>/dev/null || true
}

trap cleanup EXIT INT TERM

### -------------------------
### Spinner
### -------------------------

with_spinner() {
  msg="$1"
  shift
  ("$@" >/tmp/recap.log 2>&1) &
  pid=$!
  sp='-\|/'
  i=0
  printf "%s " "$msg"
  while kill -0 "$pid" 2>/dev/null; do
    i=$(((i + 1) % 4))
    printf "\b%s" "$(printf "%s" "$sp" | cut -c $((i + 1)))"
    sleep 0.2
  done
  wait "$pid" || {
    printf "\b✗\n"
    cat /tmp/recap.log
    return 1
  }
  printf "\b✓\n"
}

### -------------------------
### Utilities
### -------------------------

sed_inplace() {
  if is_macos; then sed -i '' "$@"; else sed -i "$@"; fi
}

open_text() {
  f="$1"
  if is_macos; then
    open -a TextEdit "$f" 2>/dev/null || open "$f" 2>/dev/null || ${EDITOR:-nano} "$f"
  else
    xdg-open "$f" >/dev/null 2>&1 || ${EDITOR:-nano} "$f"
  fi
}

# Render a simple progress bar: print in-place using carriage return
print_progress_bar() {
  pct=${1:-0}
  width=${2:-30}
  done=$((pct * width / 100))
  [ $done -gt $width ] && done=$width
  rest=$((width - done))
  bar_done=$(printf "%${done}s" "" | tr ' ' '#')
  bar_rest=$(printf "%${rest}s" "" | tr ' ' '-')
  printf "\rTranscribing: [%s%s] %3d%%" "$bar_done" "$bar_rest" "$pct"
}

# Run whisper with --print-progress and render a progress bar.
# Arguments: audio_path transcript_path
transcribe_with_progress() {
  audio="$1"
  t="$2"

  fifo="$(mktemp -u /tmp/recap_wprogress.XXXXXX)"
  mkfifo "$fifo"
  log="$(mktemp /tmp/recap_whisper.XXXXXX.log)"

  # Start whisper-cli and stream its logs into FIFO
  whisper-cli -ng \
    -m "$WHISPER_MODEL_PATH" \
    -f "$audio" \
    -l ru \
    -otxt \
    -of "${t%.txt}" \
    --carry-initial-prompt \
    -np \
    -pp >"$fifo" 2>&1 &
  wpid=$!

  # Consume output, update bar, and tee to log
  pct=0
  while IFS= read -r line; do
    printf "%s\n" "$line" >>"$log"
    last=$(printf "%s" "$line" | awk '{print $NF}')
    case "$last" in
    *%) val=${last%%%}; if [ "$val" -ge 0 ] 2>/dev/null; then pct=$val; print_progress_bar "$pct"; fi ;;
    esac
  done <"$fifo"

  wait "$wpid"
  status=$?
  print_progress_bar 100
  printf "\n"

  rm -f "$fifo"
  if [ $status -ne 0 ]; then
    echo "whisper-cli failed; log (last 200 lines):"
    tail -n 200 "$log" || true
  fi
  rm -f "$log"
  return $status
}

file_hash() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}
already_processed() { grep -q "$1" "$HASH_DB"; }
record_hash() { echo "$1" >>"$HASH_DB"; }

basename_no_ext() {
  bn="$(basename "$1")"
  printf '%s' "${bn%.*}"
}
transcript_path() { echo "$TRANSCRIPT_DIR/$(basename_no_ext "$1").txt"; }
summary_path() { echo "$SUMMARY_DIR/$(basename_no_ext "$1").summary.txt"; }

list_files_by_mtime_desc() {
  dir="$1"
  if is_macos; then
    # macOS stat
    find "$dir" -maxdepth 1 -type f ! -name '.*' -exec stat -f '%m %N' {} + |
      sort -nr |
      cut -d' ' -f2-
  else
    # GNU find
    find "$dir" -maxdepth 1 -type f ! -name '.*' -printf '%T@ %p\n' |
      sort -nr |
      cut -d' ' -f2-
  fi
}

clear_artifacts() {
  audio="$1"
  t="$(transcript_path "$audio")"
  s="$(summary_path "$audio")"
  [ -f "$t" ] && rm -f "$t"
  [ -f "$s" ] && rm -f "$s"
  h=$(file_hash "$audio")
  grep -v -F "$h" "$HASH_DB" >"$HASH_DB.tmp" 2>/dev/null || :
  mv "$HASH_DB.tmp" "$HASH_DB"
  # remove any inflight lock
  [ -d "$LOCKS_DIR/$h" ] && rmdir "$LOCKS_DIR/$h" 2>/dev/null || true
}

ollama_running() {
  pgrep -x ollama >/dev/null 2>&1
}

ensure_ollama() {
  if ! ollama_running; then
    ollama serve >/dev/null 2>&1 &
    sleep 2
  fi
}

stop_ollama() {
  pkill -TERM ollama 2>/dev/null || true
}

### -------------------------
### Processing
### -------------------------

process_audio() {
  audio="$1"
  sleep 2

  h=$(file_hash "$audio")
  # Debounce: skip if already processed or currently processing
  [ -d "$LOCKS_DIR/$h" ] && return
  already_processed "$h" && return

  # Acquire lock (mkdir is atomic); if fails, another run is in-flight
  if ! mkdir "$LOCKS_DIR/$h" 2>/dev/null; then
    return
  fi
  remove_lock() { rmdir "$LOCKS_DIR/$h" 2>/dev/null || true; }

  t="$(transcript_path "$audio")"
  s="$(summary_path "$audio")"

  if [ "$REUSE_TRANSCRIPT" = "true" ] && [ -f "$t" ]; then
    echo "Reusing existing transcript: $t"
  else
    transcribe_with_progress "$audio" "$t" || {
      remove_lock
      return
    }
  fi

  ensure_ollama

  with_spinner "Summarizing (ru)" \
    sh -c '
    {
      cat "$1"
      echo
      cat "$2"
    } | ollama run "$3" >"$4"
  ' sh "$PROMPT_FILE" "$t" "$SUMMARY_MODEL" "$s" || {
    remove_lock
    return
  }

  stop_ollama

  record_hash "$h"
  remove_lock
}

### -------------------------
### Actions
### -------------------------

process_interactive() {
  file=$(
    list_files_by_mtime_desc "$WATCH_DIR" |
      fzf --no-sort \
        --prompt="Audio > " \
        --header="Reprocess audio (newest first)" \
        --preview 'p={}; base="${p##*/}"; stem="${base%.*}"; t="$TRANSCRIPT_DIR/$stem.txt"; s="$SUMMARY_DIR/$stem.summary.txt"; echo "=== Transcript: $t ==="; [ -f "$t" ] && sed -n "1,200p" "$t" || echo "(no transcript yet)"; echo; echo "=== Summary: $s ==="; [ -f "$s" ] && sed -n "1,200p" "$s" || echo "(no summary yet)"' \
        --preview-window=right,70% || true
  )
  [ -z "$file" ] && return 0

  # Manual processing respects reuse toggle:
  # - If REUSE_TRANSCRIPT=true: keep transcript, drop summary and hash to force re-summarize
  # - If REUSE_TRANSCRIPT=false: clear all artifacts and fully reprocess
  if [ "$REUSE_TRANSCRIPT" = "true" ]; then
    h=$(file_hash "$file")
    grep -v -F "$h" "$HASH_DB" >"$HASH_DB.tmp" 2>/dev/null || :
    mv "$HASH_DB.tmp" "$HASH_DB"
    s="$(summary_path "$file")"
    [ -f "$s" ] && rm -f "$s"
  else
    clear_artifacts "$file"
  fi
  process_audio "$file"
}

# Rebuild summary only, reusing existing transcript if available
process_interactive_reuse_transcript() {
  file=$(
    list_files_by_mtime_desc "$WATCH_DIR" |
      fzf --no-sort \
        --prompt="Audio > " \
        --header="Rebuild summary (reuse transcript)" \
        --preview 'p={}; base="${p##*/}"; stem="${base%.*}"; t="$TRANSCRIPT_DIR/$stem.txt"; s="$SUMMARY_DIR/$stem.summary.txt"; echo "=== Transcript: $t ==="; [ -f "$t" ] && sed -n "1,200p" "$t" || echo "(no transcript yet)"; echo; echo "=== Summary (existing will be overwritten): $s ==="; [ -f "$s" ] && sed -n "1,120p" "$s" || echo "(no summary yet)"' \
        --preview-window=right,70% || true
  )
  [ -z "$file" ] && return 0

  # Ensure this run is not skipped due to existing hash
  h=$(file_hash "$file")
  grep -v -F "$h" "$HASH_DB" >"$HASH_DB.tmp" 2>/dev/null || :
  mv "$HASH_DB.tmp" "$HASH_DB"

  # Do not delete transcript; optionally remove only summary (it will be overwritten anyway)
  s="$(summary_path "$file")"
  [ -f "$s" ] && rm -f "$s"

  # Force reuse transcript for this action regardless of global toggle
  REUSE_TRANSCRIPT=true process_audio "$file"
}

view_summaries() {
  file=$(
    list_files_by_mtime_desc "$SUMMARY_DIR" |
      fzf --no-sort \
        --prompt="Summary > " \
        --header="Summaries (newest first)" \
        --preview 'sed -n "1,200p" {}' \
        --preview-window=right,70% || true
  )
  [ -z "$file" ] && return 0
  open_text "$file"
}

view_transcripts() {
  file=$(
    list_files_by_mtime_desc "$TRANSCRIPT_DIR" |
      fzf --no-sort \
        --prompt="Transcript > " \
        --header="Transcripts (newest first)" \
        --preview 'sed -n "1,200p" {}' \
        --preview-window=right,70% || true
  )
  [ -z "$file" ] && return 0
  open_text "$file"
}

select_summary_model() {
  ensure_ollama
  model=$(
    ollama list | awk 'NR>1 {print $1}' |
      fzf --no-sort --prompt="Model > " --header="Select summary model" || true
  )
  stop_ollama
  [ -z "$model" ] && return
  SUMMARY_MODEL="$model"
  sed_inplace "s/^SUMMARY_MODEL=.*/SUMMARY_MODEL=\"$SUMMARY_MODEL\"/" "$CONFIG_FILE"
}

select_watch_dir() {
  dir=$(
    find "$HOME" -type d ! -name '.*' 2>/dev/null |
      fzf --no-sort --prompt="Directory > " --header="Select watched directory" || true
  )
  [ -z "$dir" ] && return

  WATCH_DIR="$dir"
  mkdir -p "$WATCH_DIR"
  sed_inplace \
    -e "s|^WATCH_DIR=.*|WATCH_DIR=\"$WATCH_DIR\"|" \
    "$CONFIG_FILE"
}

select_results_dir() {
  dir=$(
    find "$HOME" -type d ! -name '.*' 2>/dev/null |
      fzf --no-sort --prompt="Directory > " --header="Select results directory" || true
  )
  [ -z "$dir" ] && return

  RESULT_DIR="$dir"
  TRANSCRIPT_DIR="$RESULT_DIR/transcripts"
  SUMMARY_DIR="$RESULT_DIR/summaries"
  mkdir -p "$TRANSCRIPT_DIR" "$SUMMARY_DIR"
  HASH_DB="$SUMMARY_DIR/.hashes"
  [ -f "$HASH_DB" ] || : >"$HASH_DB"
  LOCKS_DIR="$SUMMARY_DIR/.locks"
  mkdir -p "$LOCKS_DIR"

  sed_inplace \
    -e "s|^RESULT_DIR=.*|RESULT_DIR=\"$RESULT_DIR\"|" \
    -e "s|^TRANSCRIPT_DIR=.*|TRANSCRIPT_DIR=\"$TRANSCRIPT_DIR\"|" \
    -e "s|^SUMMARY_DIR=.*|SUMMARY_DIR=\"$SUMMARY_DIR\"|" \
    "$CONFIG_FILE"
}

select_whisper_model() {
  models_dir="${WHISPER_MODELS_DIR:-$HOME/.cache/whisper}"
  mkdir -p "$models_dir"
  model_file=$(find "$models_dir" -maxdepth 1 -type f -name 'ggml-*.bin' 2>/dev/null | sed 's#.*/##' |
    fzf --no-sort --prompt="Whisper > " --header="Select whisper model (from $models_dir)" || true)
  [ -z "$model_file" ] && return
  WHISPER_MODEL_PATH="$models_dir/$model_file"
  sed_inplace "s|^WHISPER_MODEL_PATH=.*|WHISPER_MODEL_PATH=\"$WHISPER_MODEL_PATH\"|" "$CONFIG_FILE"
}

toggle_reuse_transcript() {
  if [ "$REUSE_TRANSCRIPT" = "true" ]; then
    REUSE_TRANSCRIPT="false"
  else
    REUSE_TRANSCRIPT="true"
  fi
  sed_inplace "s/^REUSE_TRANSCRIPT=.*/REUSE_TRANSCRIPT=\"$REUSE_TRANSCRIPT\"/" "$CONFIG_FILE"
  echo "Reuse transcript is now: $REUSE_TRANSCRIPT"
}

watch_loop() {
  echo "Watching directory:"
  echo "  $WATCH_DIR"
  echo "Press Ctrl+C to return to menu."
  echo

  trap 'echo; echo "Stopped watching."; trap - INT; return 0' INT

  if command -v fswatch >/dev/null 2>&1; then
    fswatch -0 "$WATCH_DIR" | while IFS= read -r -d '' path; do
      case "$path" in
      *.mp3 | *.wav | *.m4a | *.flac | *.ogg) process_audio "$path" ;;
      esac
    done
  elif command -v inotifywait >/dev/null 2>&1; then
    inotifywait -m -e close_write,create,move --format '%w%f' "$WATCH_DIR" | while IFS= read -r path; do
      case "$path" in
      *.mp3 | *.wav | *.m4a | *.flac | *.ogg) process_audio "$path" ;;
      esac
    done
  else
    echo "No watcher available (install fswatch or inotify-tools)." >&2
  fi

  trap - INT
}

edit_prompt() {
  open_text "$PROMPT_FILE"
}

settings_menu() {
  while :; do
    reuse_label="Reuse transcript (currently: ${REUSE_TRANSCRIPT})"
    choice=$(
      printf "%s\n" \
        "Select summary model (persistent)" \
        "Select whisper model (persistent)" \
        "Select watched directory" \
        "Select results directory" \
        "$reuse_label" \
        "Edit prompt" \
        "Back" |
        fzf --no-sort --tac --prompt="settings > " --header="Settings" || true
    )

    [ -z "$choice" ] && break

    case "$choice" in
    "Select summary model (persistent)") select_summary_model ;;
    "Select whisper model (persistent)") select_whisper_model ;;
    "Select watched directory") select_watch_dir ;;
    "Select results directory") select_results_dir ;;
    "$reuse_label") toggle_reuse_transcript ;;
    "Edit prompt") edit_prompt ;;
    "Back") break ;;
    esac
  done
  return 0
}

### -------------------------
### Main menu
### -------------------------

while :; do
  choice=$(
    printf "%s\n" \
      "Reprocess audio (transcript and summary)" \
      "Reprocess summary (reuse transcript)" \
      "View summaries" \
      "View transcripts" \
      "Settings" \
      "Start watch loop" \
      "Quit" |
      fzf --no-sort --tac --prompt="recap > " --header="Audio recap CLI (ru)" || true
  )

  [ -z "$choice" ] && continue

  case "$choice" in
  "Reprocess audio (transcript and summary)") process_interactive ;;
  "Reprocess summary (reuse transcript)") process_interactive_reuse_transcript ;;
  "View summaries") view_summaries ;;
  "View transcripts") view_transcripts ;;
  "Settings") settings_menu ;;
  "Start watch loop") watch_loop ;;
  "Quit") exit 0 ;;
  esac
done
