class DbTunnel < Formula
  desc "Aura database tunnel helper"
  homepage "https://github.com/aura-app/homebrew-tap"
  version "0.5.0"

  url "https://github.com/aura-app/homebrew-tap/releases/download/db-tunnel-v0.5.0/db-tunnel-v0.5.0.tar.gz"
  sha256 "2b3fd5b2e717a92a5efbe2b5da2c3282424f1b8947d080e0944dfa0571581d77"

  depends_on "awscli"
  depends_on "jq"

  def install
    bin.install "bin/db-tunnel"
    bin.install "bin/db-auth-token"
    pkgshare.install "share/db-tunnels.json"
    valentina_hook = buildpath/"share/valentina-pre-connect.py"
    pkgshare.install valentina_hook if valentina_hook.exist?
  end

  def caveats
    <<~EOS
      db-tunnel opens AWS SSM sessions and requires Amazon's Session Manager
      plugin. If it is missing, db-tunnel will offer to install it with:

        brew install --cask session-manager-plugin
    EOS
  end

  test do
    assert_match "Available database tunnels:", shell_output("#{bin}/db-tunnel list")
  end
end
