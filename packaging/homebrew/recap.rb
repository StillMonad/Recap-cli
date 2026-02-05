class Recap < Formula
  desc "Audio recap CLI (ru) using whisper.cpp and ollama"
  homepage "https://github.com/your/repo"
  url "https://example.com/recap-0.1.0.tar.gz"
  sha256 "REPLACE_ME"
  license "MIT"

  depends_on "fzf"
  depends_on "ollama"
  depends_on "fswatch"
  depends_on "whisper-cpp"

  def install
    bin.install "recap.sh" => "recap"
  end

  def caveats
    <<~EOS
      Configure at ~/.config/recap/recap.conf
      Download a whisper.cpp model to ~/.cache/whisper/ and select via menu.
    EOS
  end
end

