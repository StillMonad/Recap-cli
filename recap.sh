#!/bin/sh
set -eu

# Ensure Homebrew binaries are visible in non-interactive shells
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

### -------------------------
### Config
### -------------------------

CONFIG_DIR="$HOME/.config/recap"
CONFIG_FILE="$CONFIG_DIR/recap.conf"

mkdir -p "$CONFIG_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cat >"$CONFIG_FILE" <<'EOF'
WATCH_DIR="$HOME/recap/recordings"
TRANSCRIPT_DIR="$HOME/recap/transcripts"
SUMMARY_DIR="$HOME/recap/summaries"

WHISPER_MODEL_PATH="$HOME/.cache/whisper/ggml-large-v1.bin"
SUMMARY_MODEL="llama3"
PROMPT_FILE="$HOME/.config/recap/prompt.txt"
EOF
fi

. "$CONFIG_FILE"

: "${WATCH_DIR:=$HOME/recap/recordings}"
: "${TRANSCRIPT_DIR:=$HOME/recap/transcripts}"
: "${SUMMARY_DIR:=$HOME/recap/summaries}"
: "${WHISPER_MODEL_PATH:=$HOME/.cache/whisper/ggml-large-v1.bin}"
: "${SUMMARY_MODEL:=llama3}"
: "${PROMPT_FILE:=$HOME/.config/recap/prompt.txt}"

mkdir -p "$WATCH_DIR" "$TRANSCRIPT_DIR" "$SUMMARY_DIR" "$(dirname "$PROMPT_FILE")"

HASH_DB="$SUMMARY_DIR/.hashes"
[ -f "$HASH_DB" ] || : >"$HASH_DB"

IGNORE_FILE="$WATCH_DIR/.recapignore"

[ -f "$PROMPT_FILE" ] || cat >"$PROMPT_FILE" <<'EOF'
Составь саммари беседы. Определи:
 - структуру
 - основные тезисы
 - принятые решения
 - важные пункты
 - обсуждаемые задачи.
Результат всегда должен быть на русском языке.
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

require_cmd whisper-cli
require_cmd ollama
require_cmd fzf
require_cmd fswatch
require_cmd shasum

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

file_hash() { shasum -a 256 "$1" | awk '{print $1}'; }
already_processed() { grep -q "$1" "$HASH_DB"; }
record_hash() { echo "$1" >>"$HASH_DB"; }

transcript_path() { echo "$TRANSCRIPT_DIR/$(basename "$1").txt"; }
summary_path() { echo "$SUMMARY_DIR/$(basename "$1").summary.txt"; }

clear_artifacts() {
  audio="$1"
  t="$(transcript_path "$audio")"
  s="$(summary_path "$t")"
  [ -f "$t" ] && rm -f "$t"
  [ -f "$s" ] && rm -f "$s"
  h=$(file_hash "$audio")
  grep -v -F "$h" "$HASH_DB" >"$HASH_DB.tmp" 2>/dev/null || :
  mv "$HASH_DB.tmp" "$HASH_DB"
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
  already_processed "$h" && return

  t="$(transcript_path "$audio")"
  s="$(summary_path "$t")"

  with_spinner "Transcribing (ru)" \
    whisper-cli -ng \
    -m "$WHISPER_MODEL_PATH" \
    -f "$audio" \
    -l ru \
    -otxt \
    -of "${t%.txt}" \
    --carry-initial-prompt \
    -np || return

  ensure_ollama

  with_spinner "Summarizing (ru)" \
    sh -c '
    {
      cat "$1"
      echo
      echo "Сделай краткое связное резюме приведённого ниже текста на русском языке."
      echo
      cat "$2"
    } | ollama run "$3" >"$4"
  ' sh "$PROMPT_FILE" "$t" "$SUMMARY_MODEL" "$s" || return

  stop_ollama

  record_hash "$h"
}

### -------------------------
### Actions
### -------------------------

manual_process() {
  file=$(
    find "$WATCH_DIR" -maxdepth 1 -type f ! -name '.*' |
      fzf --no-sort --prompt="Audio > " --header="Manual process" || true
  )
  [ -z "$file" ] && return
  process_audio "$file"
}

reprocess_audio() {
  file=$(
    find "$WATCH_DIR" -maxdepth 1 -type f ! -name '.*' |
      fzf --no-sort --prompt="Reprocess > " --header="Clear + reprocess" || true
  )
  [ -z "$file" ] && return
  clear_artifacts "$file"
  process_audio "$file"
}

view_summaries() {
  file=$(
    find "$SUMMARY_DIR" -maxdepth 1 -type f ! -name '.*' |
      fzf --no-sort --prompt="Summary > " --header="Summaries" || true
  )
  [ -z "$file" ] && return
  open -a TextEdit "$file"
}

select_model() {
  model=$(
    ollama list | awk 'NR>1 {print $1}' |
      fzf --no-sort --prompt="Model > " --header="Select summary model" || true
  )
  [ -z "$model" ] && return
  SUMMARY_MODEL="$model"
  sed -i '' "s/^SUMMARY_MODEL=.*/SUMMARY_MODEL=\"$SUMMARY_MODEL\"/" "$CONFIG_FILE"
}

select_watch_dir() {
  dir=$(
    find "$HOME" -type d ! -name '.*' 2>/dev/null |
      fzf --no-sort --prompt="Directory > " --header="Select watched directory" || true
  )
  [ -z "$dir" ] && return

  WATCH_DIR="$dir"
  TRANSCRIPT_DIR="$WATCH_DIR/transcripts"
  SUMMARY_DIR="$WATCH_DIR/summaries"

  mkdir -p "$TRANSCRIPT_DIR" "$SUMMARY_DIR"
  HASH_DB="$SUMMARY_DIR/.hashes"
  [ -f "$HASH_DB" ] || : >"$HASH_DB"

  sed -i '' \
    -e "s|^WATCH_DIR=.*|WATCH_DIR=\"$WATCH_DIR\"|" \
    -e "s|^TRANSCRIPT_DIR=.*|TRANSCRIPT_DIR=\"$TRANSCRIPT_DIR\"|" \
    -e "s|^SUMMARY_DIR=.*|SUMMARY_DIR=\"$SUMMARY_DIR\"|" \
    "$CONFIG_FILE"
}

watch_loop() {
  echo "Watching directory:"
  echo "  $WATCH_DIR"
  echo "Press Ctrl+C to return to menu."
  echo

  trap 'echo; echo "Stopped watching."; trap - INT; return' INT

  fswatch -0 "$WATCH_DIR" | while IFS= read -r -d '' path; do
    case "$path" in
    *.mp3 | *.wav | *.m4a | *.flac | *.ogg) process_audio "$path" ;;
    esac
  done

  trap - INT
}

edit_prompt() {
  open -a TextEdit "$PROMPT_FILE"
}

### -------------------------
### Main menu
### -------------------------

while :; do
  choice=$(
    printf "%s\n" \
      "Manual process audio" \
      "Reprocess audio (clear artifacts)" \
      "View summaries" \
      "Select model (persistent)" \
      "Select watched directory" \
      "Start watch loop" \
      "Edit prompt" \
      "Quit" |
      fzf --no-sort --tac --prompt="recap > " --header="Audio recap CLI (ru)" || true
  )

  [ -z "$choice" ] && continue

  case "$choice" in
  "Manual process audio") manual_process ;;
  "Reprocess audio (clear artifacts)") reprocess_audio ;;
  "View summaries") view_summaries ;;
  "Select model (persistent)") select_model ;;
  "Select watched directory") select_watch_dir ;;
  "Start watch loop") watch_loop ;;
  "Edit prompt") edit_prompt ;;
  "Quit") exit 0 ;;
  esac
done
