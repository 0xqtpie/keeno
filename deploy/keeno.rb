# frozen_string_literal: true

# Homebrew cask for Keeno: the Mac app, with its own keeno-brain. Homebrew brings mpv and ffmpeg.
#
# This is a template: there is no public release yet. A cask rather than a formula, because a formula
# would have to build Keeno, and Homebrew has no Blood compiler. To release a version:
#
#   scripts/build-app.sh --link-homebrew
#   ditto -c -k --keepParent out/Keeno.app Keeno-0.1.0-arm64.zip
#   shasum -a 256 Keeno-0.1.0-arm64.zip
#
# Attach the zip to the GitHub release v0.1.0, put its checksum below, and copy this file to
# Casks/keeno.rb in a tap, which is a repository called homebrew-something. Then:
#
#   brew install --cask OWNER/something/keeno
cask "keeno" do
  version "0.1.0"
  # Not a real checksum, so nothing can be installed until a release fills it in.
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/0xqtpie/keeno/releases/download/v#{version}/Keeno-#{version}-arm64.zip"
  name "Keeno"
  desc "Self-hosted 4K HDR home cinema"
  homepage "https://github.com/0xqtpie/keeno"

  depends_on arch: :arm64
  depends_on formula: "ffmpeg"
  depends_on formula: "mpv"
  depends_on macos: :sequoia

  app "Keeno.app"

  # The keeno-brain that the app started outlives it, so it has to be stopped too. One that launchd
  # runs from elsewhere is left alone.
  uninstall quit:   "com.keeno.app",
            script: {
              executable:   "/usr/bin/pkill",
              args:         ["-f", "#{appdir}/Keeno.app/Contents/Helpers/keeno-brain"],
              must_succeed: false,
            }

  # Only for `brew uninstall --zap`. The first folder holds the library, the settings and the keys.
  zap trash: [
    "~/Library/Application Support/Keeno",
    "~/Library/Logs/Keeno",
    "~/Library/Preferences/com.keeno.app.plist",
    "~/Library/Saved Application State/com.keeno.app.savedState",
  ]

  caveats <<~EOS
    Keeno is not notarized by Apple, so macOS refuses to open it the first time. If you trust it,
    allow it under System Settings > Privacy & Security > Open Anyway.

    Opening Keeno also starts its server, keeno-brain, on 127.0.0.1:7878. It keeps running after
    you close the app. To stop it:
      pkill -f Keeno.app/Contents/Helpers/keeno-brain

    Its library and settings are in ~/Library/Application Support/Keeno.
  EOS
end
