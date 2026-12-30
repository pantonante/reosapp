# Re:OS build / install on macOS.
#
# Usage:
#   just           # alias for `just install`
#   just build     # `tauri build` (release, incremental when bundle is up to date)
#   just install   # build + copy ReOS.app into /Applications
#   just uninstall # remove the installed app
#   just dmg       # Apple Silicon .dmg, as CI builds it
#   just mcp       # build the MCP server (`mcp/dist/index.js`)
#   just clean     # remove build artifacts (frontend + rust target)

app_name    := "ReOS.app"
bundle_dir  := "src-tauri/target/release/bundle/macos"
app_bundle  := bundle_dir + "/" + app_name
install_dir := "/Applications"
installed   := install_dir + "/" + app_name

default: install

# List available recipes
help:
    @just --list

# Build the release bundle (skips rebuild if bundle is already newer than sources)
build:
    #!/usr/bin/env zsh
    set -euo pipefail
    if [[ -d "{{app_bundle}}" ]] && [[ -z "$(find src src-tauri/src src-tauri/resources src-tauri/capabilities src-tauri/tauri.conf.json src-tauri/Cargo.toml package.json -newer "{{app_bundle}}" -print -quit 2>/dev/null)" ]]; then
        echo "Bundle is up to date: {{app_bundle}}"
    else
        npm install
        npm run build
    fi

# Force a full release build even if the bundle looks up to date
rebuild:
    npm install
    npm run build

# Build and copy ReOS.app into /Applications
install: build
    #!/usr/bin/env zsh
    set -euo pipefail
    if [[ -d "{{installed}}" ]]; then
        echo "Removing existing {{installed}}…"
        rm -rf "{{installed}}"
    fi
    echo "Copying {{app_name}} to {{install_dir}}…"
    cp -R "{{app_bundle}}" "{{installed}}"
    echo "Clearing macOS quarantine attribute…"
    xattr -dr com.apple.quarantine "{{installed}}" || true
    echo "Installed: {{installed}}"

# Build an Apple Silicon, ad-hoc signed .dmg (same as CI)
dmg:
    npm install
    rustup target add aarch64-apple-darwin
    APPLE_SIGNING_IDENTITY=- npx tauri build --target aarch64-apple-darwin --bundles dmg
    @ls src-tauri/target/aarch64-apple-darwin/release/bundle/dmg/*.dmg

# Build the MCP server
mcp:
    cd mcp && npm install && npm run build

# Remove /Applications/ReOS.app
uninstall:
    #!/usr/bin/env zsh
    set -euo pipefail
    if [[ -d "{{installed}}" ]]; then
        echo "Removing {{installed}}…"
        rm -rf "{{installed}}"
        echo "Removed."
    else
        echo "Not installed: {{installed}}"
    fi

# Remove build artifacts
clean:
    rm -rf build
    rm -rf src-tauri/target

# Run svelte-check
check:
    npm run check

# Verify the installed /Applications/ReOS.app bundle
verify-install:
    @test -d "{{installed}}" && echo "OK: {{installed}} exists" || (echo "MISSING: {{installed}}"; exit 1)
    @test -x "{{installed}}/Contents/MacOS/reos-standalone" && echo "OK: binary executable present" || (echo "MISSING binary"; exit 1)
    @test -d "{{installed}}/Contents/Resources/reos-skills/.claude/skills/summarize-paper" && echo "OK: summarize-paper skill bundled" || (echo "MISSING summarize-paper skill"; exit 1)
    @test -d "{{installed}}/Contents/Resources/reos-skills/.claude/skills/navigate-thread" && echo "OK: navigate-thread skill bundled" || (echo "MISSING navigate-thread skill"; exit 1)
    @/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "{{installed}}/Contents/Info.plist"
    @/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "{{installed}}/Contents/Info.plist"
