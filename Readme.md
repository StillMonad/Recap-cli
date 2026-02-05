## Dependencies
brew install whisper-cpp ollama fzf fswatch

mkdir -p ~/.cache/whisper
curl -L -o ~/.cache/whisper/ggml-large-v1.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v1.bin
