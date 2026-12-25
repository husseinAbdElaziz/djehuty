# Homebrew formula. It installs the ready programs, so nothing is built on the Mac.
# Made by scripts/release.sh from packaging/djehuty.rb: change it there.
class Djehuty < Formula
  desc "Fast, private AI help in the terminal"
  homepage "https://github.com/husseinAbdElaziz/djehuty"
  url "https://github.com/husseinAbdElaziz/djehuty/releases/download/v@VERSION@/djehuty-@VERSION@-macos-universal.tar.gz"
  sha256 "@SHA256@"
  license "MIT"

  depends_on macos: :tahoe

  def install
    # The helper for the Apple model must sit next to djehuty.
    bin.install "djehuty", "djehuty-apple"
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
