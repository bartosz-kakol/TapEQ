#!/bin/bash
#
# TapEQ's release tool. "Updates and releases" in CLAUDE.md walks through a release.
#
#   scripts/release.sh --setup                  One-time checks: Sparkle's tools, the
#                                               update signing key, the notary profile,
#                                               the Developer ID certificate
#   scripts/release.sh --bump <version>         Set MARKETING_VERSION and raise
#                                               CURRENT_PROJECT_VERSION by one
#   scripts/release.sh <TapEQ.app> [notes.md]   Check the exported app, build, sign,
#                                               notarize and staple the DMG, and add it
#                                               to appcast.xml
#   scripts/release.sh --verify                 Check the newest appcast entry against
#                                               the file on GitHub, and the live feed
#   scripts/release.sh --dmg <TapEQ.app>        Build an unsigned DMG and open it, to
#                                               work on the window layout
#   scripts/release.sh --background             Redraw scripts/dmg/background.tiff
#
# Environment:
#   TAPEQ_NOTARY_PROFILE    notarytool keychain profile (default: TapEQ)
#   TAPEQ_SPARKLE_ACCOUNT   Keychain account of the EdDSA key (default: ed25519,
#                           the account generate_keys uses unless told otherwise)
#   TAPEQ_NO_OPEN=1         --dmg: build the preview without opening it

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/TapEQ.xcodeproj"
APP_NAME="TapEQ"
BUNDLE_ID="pl.bartekk.TapEQ"
# The branch SUFeedURL reads appcast.xml from. It ships inside every build,
# like the repository name, and can never change after the first release.
BRANCH="master"
NOTARY_PROFILE="${TAPEQ_NOTARY_PROFILE:-TapEQ}"
KEY_ACCOUNT="${TAPEQ_SPARKLE_ACCOUNT:-ed25519}"
DMGBUILD_VERSION="1.6.7"

PACKAGES="$ROOT/build/SourcePackages"
SPARKLE_BIN="$PACKAGES/artifacts/sparkle/Sparkle/bin"
DMG_DIR="$ROOT/scripts/dmg"
VENV="$ROOT/build/dmgbuild-$DMGBUILD_VERSION"
APPCAST="$ROOT/appcast.xml"
SPARKLE_NS="http://www.andymatuschak.org/xml-namespaces/sparkle"

# MARK: - Output

if [[ -t 1 ]]; then
    BOLD=$'\033[1m'; RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RESET=$'\033[0m'
else
    BOLD=""; RED=""; GREEN=""; YELLOW=""; RESET=""
fi
die()  { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
warn() { printf '%swarning:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
step() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
ok()   { printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$*"; }

# MARK: - Helpers

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

repository() {
    local repo
    repo=$(sed -nE 's/.*"APP_GITHUB_REPOSITORY": "([^"]+)".*/\1/p' "$PROJECT/project.xcproj" | head -n 1)
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "APP_GITHUB_REPOSITORY is not set to owner/repo in the project."
    printf '%s\n' "$repo"
}

feed_url() { printf 'https://raw.githubusercontent.com/%s/%s/appcast.xml\n' "$(repository)" "$BRANCH"; }

# Resolves the Swift packages into build/SourcePackages, so Sparkle's tools
# are those of the version Package.resolved pins: the version the app links.
resolve_sparkle() {
    local out
    if ! out=$(xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$APP_NAME" \
            -clonedSourcePackagesDirPath "$PACKAGES" 2>&1); then
        printf '%s\n' "$out" >&2
        die "Could not resolve the Swift packages."
    fi
    [[ -x "$SPARKLE_BIN/generate_appcast" ]] || die "Sparkle's tools are missing from $SPARKLE_BIN."
    local version
    version=$(sed -nE 's/.*Sparkle @ ([0-9.]+).*/\1/p' <<<"$out" | head -n 1)
    ok "Sparkle ${version:-(version unknown)} tools in build/SourcePackages"
}

public_key() { "$SPARKLE_BIN/generate_keys" --account "$KEY_ACCOUNT" -p 2>/dev/null || true; }

# Prints the newest entry of an appcast as tab-separated fields:
# build, short version, enclosure URL, length, EdDSA signature.
# Prints nothing for a missing or empty appcast.
newest_entry() {
    [[ -f "$1" ]] || return 0
    python3 -I - "$1" "$SPARKLE_NS" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, ns = sys.argv[1], "{%s}" % sys.argv[2]
best = None
for item in ET.parse(path).iter("item"):
    enclosure = item.find("enclosure")
    if enclosure is None:
        continue
    build = item.findtext(ns + "version") or enclosure.get(ns + "version") or ""
    short = item.findtext(ns + "shortVersionString") or enclosure.get(ns + "shortVersionString") or ""
    if not build.isdigit():
        continue
    row = (int(build), short, enclosure.get("url", ""), enclosure.get("length", ""), enclosure.get(ns + "edSignature", ""))
    if best is None or row[0] > best[0]:
        best = row
if best:
    print("\t".join(str(field) for field in best))
PY
}

json_field() {
    python3 -I -c '
import json, sys
try:
    value = json.loads(sys.stdin.read()).get(sys.argv[1], "")
except Exception:
    value = ""
print(value)' "$1"
}

ensure_dmgbuild() {
    if [[ ! -x "$VENV/bin/dmgbuild" ]]; then
        step "Installing dmgbuild $DMGBUILD_VERSION into build/"
        python3 -m venv "$VENV"
        "$VENV/bin/pip" install --quiet --disable-pip-version-check "dmgbuild==$DMGBUILD_VERSION"
    fi
    [[ -x "$VENV/bin/dmgbuild" ]] || die "dmgbuild did not install."
}

# build_dmg <app> <output.dmg>
build_dmg() {
    ensure_dmgbuild
    [[ -f "$DMG_DIR/background.tiff" ]] || die "scripts/dmg/background.tiff is missing; run --background."
    rm -f "$2"
    local out
    if ! out=$("$VENV/bin/dmgbuild" -s "$DMG_DIR/dmg_settings.py" \
            -D app="$1" -D background="$DMG_DIR/background.tiff" "$APP_NAME" "$2" 2>&1); then
        printf '%s\n' "$out" >&2
        die "dmgbuild failed."
    fi
}

# From macOS 27 on, hdiutil attach is deprecated in favour of diskutil image.
attach_image() {
    if diskutil image attach --help >/dev/null 2>&1; then
        diskutil image attach --readOnly --nobrowse --mountPoint "$2" "$1" >/dev/null
    else
        hdiutil attach "$1" -nobrowse -readonly -noautoopen -mountpoint "$2" >/dev/null
    fi
}

detach_image() {
    diskutil eject "$1" >/dev/null 2>&1 || hdiutil detach "$1" -force -quiet 2>/dev/null || true
}

# Mounts the DMG and checks the app inside: the copy must still verify and
# be the build that was checked.
check_dmg_contents() {
    local dmg=$1 build=$2 mount out
    mount=$(mktemp -d "${TMPDIR:-/tmp}/tapeq-dmg.XXXXXX")
    attach_image "$dmg" "$mount" || die "Could not mount $dmg."
    local inside="$mount/$APP_NAME.app"
    local failed=""
    if [[ ! -d "$inside" ]]; then
        failed="$APP_NAME.app is not in the image"
    elif ! out=$(codesign --verify --deep --strict "$inside" 2>&1); then
        failed="the app in the image does not verify: $out"
    elif [[ "$(plist_value "$inside/Contents/Info.plist" CFBundleVersion)" != "$build" ]]; then
        failed="the app in the image is not build $build"
    elif [[ ! -L "$mount/Applications" ]]; then
        failed="the Applications link is missing"
    fi
    detach_image "$mount"
    rmdir "$mount" 2>/dev/null || true
    [[ -z "$failed" ]] || die "DMG check: $failed."
    ok "The app inside the DMG verifies and is build $build"
}

notarize() {
    local file=$1 out err id status
    err=$(mktemp "${TMPDIR:-/tmp}/tapeq-notary.XXXXXX")
    # notarytool can exit non-zero, or print nothing at all, without a
    # network: judge by the status in its JSON, not by its exit code.
    out=$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait \
        --output-format json 2>"$err") || true
    id=$(json_field id <<<"$out")
    status=$(json_field status <<<"$out")
    if [[ "$status" != "Accepted" ]]; then
        printf '%s\n' "$out" >&2
        cat "$err" >&2
        if [[ -n "$id" ]]; then
            echo "Notary log for $id:" >&2
            xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        fi
        rm -f "$err"
        die "Notarization of $(basename "$file") did not succeed (status: ${status:-none})."
    fi
    rm -f "$err"
    ok "Notarized ($id)"
}

# MARK: - --setup

cmd_setup() {
    local repo
    repo=$(repository)

    step "Repository"
    ok "github.com/$repo, branch $BRANCH"
    ok "Feed: $(feed_url)"

    step "Sparkle"
    resolve_sparkle

    step "Update signing key (Keychain account \"$KEY_ACCOUNT\")"
    local key plist_key
    key=$(public_key)
    if [[ -z "$key" ]]; then
        echo "  No key yet. Creating one; the Keychain may ask for permission."
        "$SPARKLE_BIN/generate_keys" --account "$KEY_ACCOUNT" >/dev/null
        key=$(public_key)
        [[ -n "$key" ]] || die "generate_keys did not create a key."
        ok "Created a key pair. The private half is in your login Keychain."
    else
        ok "A key pair exists in the Keychain."
    fi
    ok "Public key: $key"
    plist_key=$(plist_value "$ROOT/TapEQ/Info.plist" SUPublicEDKey)
    if [[ "$plist_key" == "$key" ]]; then
        ok "TapEQ/Info.plist has this public key."
    elif [[ "$plist_key" == "REPLACE_WITH_PUBLIC_ED_KEY" || -z "$plist_key" ]]; then
        /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $key" "$ROOT/TapEQ/Info.plist"
        ok "Wrote the public key to TapEQ/Info.plist. Commit it."
    else
        warn "TapEQ/Info.plist has a different public key ($plist_key)."
        warn "Builds already released with that key can only be updated with its private half."
    fi
    printf '\n  %sBack up the private key%s: if it is lost, installed copies can never be\n' "$BOLD" "$RESET"
    printf '  updated again. Export it and keep the file in a password manager:\n'
    printf '    "%s" --account %s -x <file>\n' "$SPARKLE_BIN/generate_keys" "$KEY_ACCOUNT"

    step "Developer ID certificate"
    local identities
    identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
    if grep -q "Developer ID Application" <<<"$identities"; then
        ok "$(grep "Developer ID Application" <<<"$identities" | head -n 1 | sed -E 's/^ *[0-9]+\) [0-9A-F]+ //')"
    else
        warn "No Developer ID Application certificate with its private key in the Keychain."
        warn "The DMG is signed with it. Create one in Xcode › Settings › Accounts › Manage Certificates."
    fi

    step "Notarization (keychain profile \"$NOTARY_PROFILE\")"
    if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        ok "The profile works."
    else
        warn "The profile is missing or does not work. Store credentials with:"
        echo "    xcrun notarytool store-credentials \"$NOTARY_PROFILE\" --apple-id <Apple ID> --team-id <team ID>"
        echo "  (it asks for an app-specific password), or pass --key/--key-id/--issuer for an API key."
    fi

    step "dmgbuild"
    ensure_dmgbuild
    ok "dmgbuild $DMGBUILD_VERSION in build/"

    step "GitHub CLI"
    if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
        ok "gh is signed in."
    else
        warn "gh is missing or not signed in. It is optional: it checks that a release is not already uploaded."
    fi
}

# MARK: - --bump

cmd_bump() {
    local version=${1:-}
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die "Usage: --bump <version>, for example --bump 1.1"
    local file="$PROJECT/project.xcproj"
    local current newest next
    current=$(sed -nE 's/.*"CURRENT_PROJECT_VERSION": "([0-9]+)".*/\1/p' "$file" | sort -n | tail -n 1)
    [[ -n "$current" ]] || die "No numeric CURRENT_PROJECT_VERSION in the project."
    newest=$(newest_entry "$APPCAST" | cut -f 1)
    next=$(( (${newest:-0} > current ? ${newest:-0} : current) + 1 ))
    sed -i '' -E \
        -e "s/(\"MARKETING_VERSION\": \")[^\"]*\"/\1$version\"/" \
        -e "s/(\"CURRENT_PROJECT_VERSION\": \")[^\"]*\"/\1$next\"/" \
        "$file"
    /Applications/Xcode.app/Contents/Developer/usr/bin/xcprojformatter --update "$PROJECT" \
        || die "xcprojformatter rejected the project file."
    ok "Version $version, build $next"
    echo "  Commit the change, then archive in Xcode (Product › Archive)."
}

# MARK: - Release

cmd_release() {
    local app=$1 notes=${2:-}
    [[ -d "$app" ]] || die "No app at $app"
    app="$(cd "$app" && pwd)"
    if [[ -n "$notes" ]]; then
        [[ -f "$notes" ]] || die "No release notes at $notes"
        notes="$(cd "$(dirname "$notes")" && pwd)/$(basename "$notes")"
    fi
    local repo info version build out
    repo=$(repository)
    info="$app/Contents/Info.plist"

    step "Checking $(basename "$app")"
    [[ "$(plist_value "$info" CFBundleIdentifier)" == "$BUNDLE_ID" ]] || die "The bundle ID is not $BUNDLE_ID."
    ok "Bundle ID $BUNDLE_ID"
    version=$(plist_value "$info" CFBundleShortVersionString)
    build=$(plist_value "$info" CFBundleVersion)
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]] || die "Unexpected version \"$version\"."
    [[ "$build" =~ ^[0-9]+$ ]] || die "The build number \"$build\" is not a whole number; Sparkle compares it."
    ok "Version $version, build $build"

    [[ "$(plist_value "$info" SUFeedURL)" == "$(feed_url)" ]] \
        || die "SUFeedURL is \"$(plist_value "$info" SUFeedURL)\", expected $(feed_url)."
    ok "Feed $(feed_url)"

    local archs
    archs=$(lipo -archs "$app/Contents/MacOS/$APP_NAME")
    [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || die "Not a universal binary (has: $archs)."
    ok "Universal ($archs)"

    if ! out=$(codesign --verify --deep --strict --verbose=2 "$app" 2>&1); then
        printf '%s\n' "$out" >&2
        die "The app's signature does not verify."
    fi
    ok "Signature verifies (--deep --strict)"

    local details identity
    details=$(codesign -dvv "$app" 2>&1)
    identity=$(sed -nE 's/^Authority=(Developer ID Application: .*)$/\1/p' <<<"$details" | head -n 1)
    [[ -n "$identity" ]] || die "The app is not signed with a Developer ID Application certificate. Export it with Direct Distribution."
    ok "$identity"
    grep -Eq '^CodeDirectory .*flags=.*runtime' <<<"$details" || die "The hardened runtime is off."
    ok "Hardened runtime"

    if ! out=$(xcrun stapler validate "$app" 2>&1); then
        printf '%s\n' "$out" >&2
        die "The app has no stapled notarization ticket. Wait for notarization in Xcode's Organizer, then export."
    fi
    ok "Notarization ticket stapled"

    if ! out=$(spctl --assess --type execute --verbose=2 "$app" 2>&1); then
        printf '%s\n' "$out" >&2
        die "Gatekeeper rejects the app."
    fi
    ok "Gatekeeper accepts it"

    step "Checking the release setup"
    resolve_sparkle
    local key app_key
    key=$(public_key)
    app_key=$(plist_value "$info" SUPublicEDKey)
    [[ -n "$key" ]] || die "No update signing key in the Keychain (account \"$KEY_ACCOUNT\"). Run --setup."
    # generate_appcast would leave the signature out, without an error.
    [[ "$app_key" == "$key" ]] || die "The app's SUPublicEDKey ($app_key) is not the Keychain's public key ($key)."
    ok "The app's SUPublicEDKey matches the signing key"
    [[ "$(plist_value "$info" SURequireSignedFeed)" == "true" ]] && ok "The app requires a signed feed"

    local newest newest_build
    newest=$(newest_entry "$APPCAST")
    newest_build=$(cut -f 1 <<<"$newest")
    if [[ -n "$newest_build" ]]; then
        (( build > newest_build )) || die "Build $build is not newer than build $newest_build, the newest in appcast.xml. Run --bump."
        ok "Newer than the newest in appcast.xml (build $newest_build, version $(cut -f 2 <<<"$newest"))"
    else
        ok "appcast.xml has no entries yet: this is the first release"
    fi
    if [[ -f "$APPCAST" ]] && git -C "$ROOT" ls-files --error-unmatch appcast.xml >/dev/null 2>&1 \
            && ! git -C "$ROOT" diff --quiet HEAD -- appcast.xml; then
        die "appcast.xml has uncommitted changes. Commit or discard them first."
    fi

    local dmg_name="$APP_NAME-$version.dmg"
    if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
        local assets
        assets=$(gh release view "v$version" --repo "$repo" --json assets --jq '.assets[].name' 2>/dev/null || true)
        if grep -Fxq "$dmg_name" <<<"$assets"; then
            die "Release v$version already has $dmg_name. Its signature is in use: never replace it. Release a new version instead."
        fi
        ok "No $dmg_name uploaded to GitHub yet"
    else
        warn "gh is not available: cannot check that v$version has not been uploaded already."
    fi
    if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
        warn "Tag v$version already exists."
    fi

    security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$identity\"" \
        || die "\"$identity\" is not in the Keychain with its private key, so the DMG cannot be signed. Run --setup."
    ok "Signing identity available"
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || die "The notary profile \"$NOTARY_PROFILE\" does not work. Run --setup."
    ok "Notary profile \"$NOTARY_PROFILE\" works"

    local dir="$ROOT/build/release/v$version"
    local dmg="$dir/$dmg_name"
    rm -rf "$dir"
    mkdir -p "$dir"

    step "Building $dmg_name"
    build_dmg "$app" "$dmg"
    ok "Built"
    check_dmg_contents "$dmg" "$build"
    codesign --sign "$identity" --timestamp "$dmg"
    ok "Signed"

    step "Notarizing the DMG (this takes a few minutes)"
    notarize "$dmg"
    xcrun stapler staple -q "$dmg" || die "Could not staple the ticket to the DMG."
    xcrun stapler validate -q "$dmg" || die "The stapled ticket does not validate."
    ok "Stapled"
    if ! out=$(spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg" 2>&1); then
        printf '%s\n' "$out" >&2
        die "Gatekeeper rejects the DMG."
    fi
    ok "Gatekeeper accepts it"

    step "Updating appcast.xml"
    # generate_appcast works on this folder only: the new DMG, its notes,
    # and the current appcast, whose entries keep their own URLs.
    [[ -n "$notes" ]] && cp "$notes" "$dir/$APP_NAME-$version.md"
    [[ -f "$APPCAST" ]] && cp "$APPCAST" "$dir/appcast.xml"
    local prefix="https://github.com/$repo/releases/download/v$version/"
    if ! out=$("$SPARKLE_BIN/generate_appcast" --account "$KEY_ACCOUNT" \
            --download-url-prefix "$prefix" \
            --link "https://github.com/$repo" \
            --embed-release-notes \
            "$dir" 2>&1); then
        printf '%s\n' "$out" >&2
        die "generate_appcast failed."
    fi
    printf '%s\n' "$out" | sed 's/^/  /'

    local entry entry_build entry_url entry_length entry_signature size
    entry=$(newest_entry "$dir/appcast.xml")
    IFS=$'\t' read -r entry_build _ entry_url entry_length entry_signature <<<"$entry"
    size=$(stat -f %z "$dmg")
    [[ "$entry_build" == "$build" ]] || die "The newest entry in the new appcast is build ${entry_build:-none}, not $build."
    [[ "$entry_url" == "$prefix$dmg_name" ]] || die "The new entry points at $entry_url, expected $prefix$dmg_name."
    [[ "$entry_length" == "$size" ]] || die "The new entry says $entry_length bytes, the DMG has $size."
    [[ -n "$entry_signature" ]] || die "The new entry has no sparkle:edSignature."
    "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$dmg" "$entry_signature" >/dev/null 2>&1 \
        || die "The entry's EdDSA signature does not verify against the DMG."
    ok "The new entry has the right URL, length and a valid EdDSA signature"
    local appcast_text
    appcast_text=$(cat "$dir/appcast.xml")
    if [[ "$appcast_text" == *"<!-- sparkle-signatures:"* ]]; then
        "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$dir/appcast.xml" >/dev/null 2>&1 \
            || die "The appcast's own signature does not verify."
        ok "The appcast is signed"
    elif [[ "$(plist_value "$info" SURequireSignedFeed)" == "true" ]]; then
        die "The app requires a signed feed, but the new appcast is not signed."
    fi
    cp "$dir/appcast.xml" "$APPCAST"
    ok "Copied to appcast.xml"

    step "Done. Nothing is published yet. Next:"
    cat <<EOF
  1. Tag and push:
       git tag v$version && git push origin v$version
  2. Create the GitHub release with the DMG, under exactly this name:
       gh release create v$version "$dmg" --repo $repo --title "$APP_NAME $version"${notes:+ --notes-file "$notes"}
     Never rebuild or re-staple it: the appcast's signature covers these bytes.
  3. Check that GitHub serves it:
       scripts/release.sh --verify
  4. Publish the update (installed copies see it from here on):
       git add appcast.xml && git commit -m "Release $APP_NAME $version" && git push
EOF
}

# MARK: - --verify

cmd_verify() {
    local repo entry build version url length signature
    repo=$(repository)
    resolve_sparkle
    entry=$(newest_entry "$APPCAST")
    [[ -n "$entry" ]] || die "appcast.xml has no entries."
    IFS=$'\t' read -r build version url length signature <<<"$entry"

    step "Newest entry: $APP_NAME $version (build $build)"
    local appcast_text
    appcast_text=$(cat "$APPCAST")
    if [[ "$appcast_text" == *"<!-- sparkle-signatures:"* ]]; then
        "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$APPCAST" >/dev/null 2>&1 \
            || die "appcast.xml's signature does not verify. Was it edited by hand?"
        ok "appcast.xml's signature verifies"
    else
        warn "appcast.xml is not signed. Builds that require a signed feed will reject it."
    fi

    local headers status remote_length
    headers=$(curl -sSIL --max-time 60 "$url") || die "Could not reach $url"
    status=$(grep -E '^HTTP/' <<<"$headers" | tail -n 1 | awk '{print $2}')
    remote_length=$(grep -i '^content-length:' <<<"$headers" | tail -n 1 | awk '{print $2}' | tr -d '\r')
    [[ "$status" == "200" ]] || die "$url answers HTTP ${status:-?}. Is the release published, with the DMG under this name?"
    [[ "$remote_length" == "$length" ]] || die "GitHub serves $remote_length bytes, the appcast says $length."
    ok "GitHub serves $(basename "$url") (HTTP 200, $length bytes)"

    local download
    download=$(mktemp "${TMPDIR:-/tmp}/tapeq-verify.XXXXXX")
    curl -sSfL --max-time 600 -o "$download" "$url" || { rm -f "$download"; die "Could not download $url"; }
    if ! "$SPARKLE_BIN/sign_update" --account "$KEY_ACCOUNT" --verify "$download" "$signature" >/dev/null 2>&1; then
        rm -f "$download"
        die "The downloaded file does not match the appcast's EdDSA signature. Was it rebuilt or re-uploaded?"
    fi
    rm -f "$download"
    ok "The downloaded DMG matches the EdDSA signature"

    step "Live feed ($(feed_url))"
    local live live_file live_entry
    live_file=$(mktemp "${TMPDIR:-/tmp}/tapeq-feed.XXXXXX")
    if curl -sSfL --max-time 60 -o "$live_file" "$(feed_url)" 2>/dev/null; then
        live_entry=$(newest_entry "$live_file")
        live=$(cut -f 1 <<<"$live_entry")
        if [[ "$live" == "$build" ]]; then
            ok "Live: installed copies are offered $APP_NAME $version"
        else
            echo "  The live feed's newest build is ${live:-none}. Push appcast.xml to $BRANCH to publish build $build"
            echo "  (raw.githubusercontent.com caches for a few minutes)."
        fi
    else
        echo "  No live feed yet. Push appcast.xml to $BRANCH to publish."
    fi
    rm -f "$live_file"
}

# MARK: - --dmg, --background

cmd_preview() {
    local app=${1:-}
    [[ -d "$app" ]] || die "Usage: --dmg <TapEQ.app>"
    app="$(cd "$app" && pwd)"
    local dmg="$ROOT/build/dmg-preview/$APP_NAME-preview.dmg"
    mkdir -p "$(dirname "$dmg")"
    step "Building an unsigned preview"
    build_dmg "$app" "$dmg"
    ok "$dmg"
    [[ "${TAPEQ_NO_OPEN:-}" == "1" ]] || open "$dmg"
}

cmd_background() {
    local work
    work=$(mktemp -d "${TMPDIR:-/tmp}/tapeq-background.XXXXXX")
    step "Drawing the DMG background"
    swift "$DMG_DIR/draw_background.swift" "$work"
    tiffutil -cathidpicheck "$work/background.png" "$work/background@2x.png" -out "$DMG_DIR/background.tiff" >/dev/null
    rm -rf "$work"
    ok "scripts/dmg/background.tiff"
}

# MARK: - Main

case "${1:-}" in
    --setup)       cmd_setup ;;
    --bump)        cmd_bump "${2:-}" ;;
    --verify)      cmd_verify ;;
    --dmg)         cmd_preview "${2:-}" ;;
    --background)  cmd_background ;;
    ""|-h|--help)  sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//' ;;
    -*)            die "Unknown option $1" ;;
    *)             cmd_release "$1" "${2:-}" ;;
esac
