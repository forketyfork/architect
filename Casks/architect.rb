cask "architect" do
  version "0.75.0"
  sha256 "dbadb0accf79f896d22961bf0d68f31d4a0b93ec65532380b3d4b67043afce42"

  url "https://github.com/forketyfork/architect/releases/download/v#{version}/architect-macos-arm64.tar.gz"
  name "Architect"
  desc "Terminal window manager with AI-powered workspace orchestration"
  homepage "https://github.com/forketyfork/architect"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :monterey"

  app "Architect.app"
  binary "#{appdir}/Architect.app/Contents/MacOS/architect-mcp"
end
