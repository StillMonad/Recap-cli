## Overview

Simple CLI to transcribe Russian audio with `whisper.cpp` and summarize with `ollama`.

## Dependencies

- macOS: `brew install whisper-cpp ollama fzf fswatch`
- Linux: `sudo pacman -S ollama fzf inotify-tools` (Arch) or install equivalents; build `whisper.cpp` separately.

The script also uses:

- `shasum` (macOS) or `sha256sum` (Linux)
- `xdg-open` (Linux) or `open` (macOS) to view files

## Whisper model

Download a Whisper model once (example uses `large-v1`):

```sh
mkdir -p ~/.cache/whisper
curl -L -o ~/.cache/whisper/ggml-large-v1.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v1.bin
```

You can change the model later from the menu: "Select whisper model (persistent)".

## Config

On first run a config is created at `~/.config/recap/recap.conf`. Key options:

- `WATCH_DIR`: directory to watch for audio files
- `RESULT_DIR`: base directory to store results
- `TRANSCRIPT_DIR`: derived as `$RESULT_DIR/transcripts`
- `SUMMARY_DIR`: derived as `$RESULT_DIR/summaries`
- `WHISPER_MODEL_PATH`: path to `ggml-*.bin` model file
- `SUMMARY_MODEL`: ollama model name (e.g. `llama3`)
- `REUSE_TRANSCRIPT`: when `true`, skip whisper if transcript already exists

You can change directories via menu items:

- "Select watched directory"
- "Select results directory" — transcripts and summaries are auto-created as subfolders

## Usage

Run the CLI:

```sh
sh ./recap.sh
```

Menu highlights:

- "Reprocess audio (manual)" — pick an audio file (sorted by newest); preview shows existing transcript and summary. If "Reuse transcript" is ON, keeps the transcript, clears only the summary and hash, and re-summarizes; if OFF, clears all artifacts and fully reprocesses. During transcription, a live progress bar is shown based on `whisper-cli -pp` output
- "Reprocess summary (reuse transcript)" — rebuilds summary using existing transcript (skips re-transcription); useful when adjusting prompt or summary model
- "Start watch loop" — automatically processes new audio in `WATCH_DIR`
- "View summaries" — open a summary (newest first) with preview
- "View transcripts" — open a transcript (newest first) with preview
- "Settings" — configuration submenu:
  - "Select summary model (persistent)" — change ollama model
  - "Select whisper model (persistent)" — change whisper.cpp model file
  - "Select watched directory" — change source directory for audio files
  - "Select results directory" — change base directory for transcripts/summaries
  - "Reuse transcript (currently: on/off)" — toggle reusing transcripts when present
  - "Edit prompt" — customize summary prompt

## Linux support

- Uses `inotifywait` if `fswatch` is not available
- Uses `sha256sum` if `shasum` is not available
- Uses `xdg-open` to open files (falls back to `$EDITOR`)

## Packaging (scaffolds)

- Homebrew formula template: `packaging/homebrew/recap.rb`
- Arch Linux PKGBUILD template: `packaging/arch/PKGBUILD`

These are templates; update `url`/`sha256` for your release tarball.
