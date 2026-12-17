# Draft: move into a tap after the first public release; fill these placeholders.
cask "glue" do
  version "VERSION_PLACEHOLDER"
  sha256 "SHA256_PLACEHOLDER"

  url "https://reasonar.ai/glue/download/glue-#{version}.zip"
  name "glue"
  desc "Attach an AI panel to a Mac window"
  homepage "https://github.com/froggsleep/glue"

  depends_on macos: ">= :sequoia"

  app "glue.app"
  binary "#{appdir}/glue.app/Contents/MacOS/glue"

  zap trash: [
    "~/Library/Application Support/glue",
    "~/Library/Logs/glue",
  ]
end
