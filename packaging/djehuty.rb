# Homebrew formula. Before publishing: set `url`, `sha256` and `homepage` for your repository.
class Djehuty < Formula
  desc "Fast, private AI help in the terminal"
  homepage "https://example.com/djehuty" # TODO: repository URL
  url "https://example.com/djehuty/archive/v0.1.0.tar.gz" # TODO: release archive URL
  sha256 "0000000000000000000000000000000000000000000000000000000000000000" # TODO
  license "MIT"

  depends_on "zig" => :build
  depends_on xcode: ["26.0", :build]
  depends_on macos: :tahoe

  def install
    system "zig", "build", "-Doptimize=safe", "-Dversion=#{version}", "--prefix", prefix
  end

  def caveats
    <<~EOS
      Set it up with:
        djehuty init
      After an upgrade:
        djehuty daemon restart
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/djehuty version")
    assert_match "_dj_on_redraw", shell_output("#{bin}/djehuty init zsh")
  end
end
