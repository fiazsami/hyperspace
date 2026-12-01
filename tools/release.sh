#!/bin/bash
# Builds the disk image people download: Hyperspace.saver and Hyperspace.app,
# signed with a Developer ID, notarized and stapled, so that both open on a
# Mac that has never seen them without a trip to Terminal.
#
#   tools/release.sh --dry-run [<ref>]
#   tools/release.sh --identity "Developer ID Application: NAME (TEAMID)" \
#                    --notary-profile <name> [<ref>]
#
# <ref> is the commit to release, HEAD by default. It is built from a
# `git archive`, never from the working tree: the project copies metal/ into
# the bundles as a folder, stray files and all, and a release must hold what
# was committed and nothing else.
#
# --dry-run signs ad hoc and skips everything that needs Apple: no timestamp,
# no notarization, no stapling, no Gatekeeper assessment. What it makes is the
# real image in every other respect, and it will NOT open once downloaded --
# macOS refuses a quarantined ad-hoc saver outright. It exists to check the
# pipeline, not to be handed to anyone, and its file name says so.
#
# A real run needs, once per machine:
#   - a "Developer ID Application" certificate in the keychain
#       security find-identity -v -p codesigning
#   - notary credentials saved under a profile name
#       xcrun notarytool store-credentials <name> --apple-id <id> --team-id <TEAMID>
# The identity is passed here and nowhere else. It is never written into the
# project file: a committed team breaks the build for everyone without that
# team's certificate, which is everyone.
#
# A real run also refuses:
#   - a <ref> that is not on origin/master, so that what is published can
#     always be found again;
#   - a bundle identifier under com.reallyslick, which belongs to the saver's
#     original author. Signing his identifier with another team would collide
#     with his saver on a user's Mac and vouch for a name that is not ours.
#
# This script publishes nothing. It leaves the image in .release-build/ and
# prints its checksum; uploading it is a separate, deliberate step.
#
# Exit 0 = the image is built and passed every check that applies,
#      1 = a check failed, 2 = usage, or a build or a tool failed.
set -uo pipefail
unset CDPATH
cd "$(dirname "$0")/.." || exit 2

usage() {
    sed -n '2,/^# <ref> is/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//' >&2
    exit 2
}

DRY=0 IDENTITY="" PROFILE="" REF=HEAD
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)        DRY=1 ;;
        --identity)       [ $# -ge 2 ] || usage; IDENTITY=$2; shift ;;
        --notary-profile) [ $# -ge 2 ] || usage; PROFILE=$2; shift ;;
        -h|--help)        usage ;;
        -*)               echo "release: unknown option $1" >&2; usage ;;
        *)                REF=$1 ;;
    esac
    shift
done
if [ $DRY = 1 ]; then
    [ -z "$IDENTITY$PROFILE" ] || { echo "release: --dry-run takes no identity or profile" >&2; exit 2; }
    IDENTITY=-
else
    [ -n "$IDENTITY" ] && [ -n "$PROFILE" ] || usage
    case "$IDENTITY" in
        "Developer ID Application: "*) ;;
        *) echo "release: the identity must be a Developer ID Application certificate, by its full name" >&2; exit 2 ;;
    esac
    # The team is the parenthesised suffix of the certificate's name.
    TEAM=$(printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]\{10\}\))$/\1/p')
    [ -n "$TEAM" ] || { echo "release: no team ID at the end of \"$IDENTITY\"" >&2; exit 2; }
    security find-identity -v -p codesigning | grep -qF "\"$IDENTITY\"" ||
        { echo "release: no valid identity \"$IDENTITY\" in the keychain" >&2; exit 2; }
fi

fail() { echo "release: $*" >&2; exit 1; }
die()  { echo "release: $*" >&2; exit 2; }

sha=$(git rev-parse --verify "$REF^{commit}") || exit 2
if [ $DRY = 0 ]; then
    git fetch -q origin master || die "could not fetch origin/master"
    git merge-base --is-ancestor "$sha" origin/master ||
        fail "$REF (${sha:0:12}) is not on origin/master; release a commit that is"
fi

OUT=$PWD/.release-build
SRC=$OUT/src SYM=$OUT/sym STAGE=$OUT/stage
rm -rf "$OUT"; mkdir -p "$SRC" "$STAGE" || exit 2
git archive "$sha" | tar -x -C "$SRC" || die "could not export ${sha:0:12}"

# --- build -------------------------------------------------------------------
# CODE_SIGN_STYLE stays Manual, as committed: an identity is given outright and
# Xcode is not asked to find a team. A secure timestamp is what lets a
# signature outlive its certificate, and notarization requires one; the ad-hoc
# signature of a dry run cannot carry one.
sign_settings=("CODE_SIGN_IDENTITY=$IDENTITY")
if [ $DRY = 0 ]; then
    sign_settings+=("DEVELOPMENT_TEAM=$TEAM" "OTHER_CODE_SIGN_FLAGS=--timestamp")
fi
for target in "Hyperspace" "Hyperspace Application"; do
    echo "building $target at ${sha:0:12}"
    (cd "$SRC" && xcodebuild -project Hyperspace.xcodeproj -target "$target" -configuration Release \
        SYMROOT="$SYM" OBJROOT="$OUT/obj" "${sign_settings[@]}" build) > "$OUT/build-${target// /-}.log" 2>&1 ||
        die "$target failed to build: $OUT/build-${target// /-}.log"
done
SAVER=$SYM/Release/Hyperspace.saver
APP=$SYM/Release/Hyperspace.app
[ -d "$SAVER" ] && [ -d "$APP" ] || die "the build did not leave both bundles in $SYM/Release"

# --- what was built ----------------------------------------------------------
plist() { plutil -extract "$2" raw "$1/Contents/Info.plist"; }

version=$(plist "$SAVER" CFBundleShortVersionString) || die "the saver has no version"
[ "$(plist "$APP" CFBundleShortVersionString)" = "$version" ] ||
    fail "the saver is $version and the app is $(plist "$APP" CFBundleShortVersionString); one release, one version"

saver_id=$(plist "$SAVER" CFBundleIdentifier); app_id=$(plist "$APP" CFBundleIdentifier)
[ "$saver_id" != "$app_id" ] || fail "the saver and the app share the identifier $saver_id, and so their settings"
if [ $DRY = 0 ]; then
    for id in "$saver_id" "$app_id"; do
        case "$id" in com.reallyslick.*) fail "$id is the original author's identifier; a release is not signed under it" ;; esac
    done
fi

# The renderer compiles metal/ from the bundle at run time, so a bundle short
# of a shader builds clean and fails only when it is run.
for bundle in "$SAVER" "$APP"; do
    (cd "$SRC" && parity/bundlecheck.sh "$bundle") || fail "$(basename "$bundle") does not hold the tree's metal/"
done

check_signature() {
    codesign --verify --deep --strict "$1" || fail "$(basename "$1") does not verify"
    local info; info=$(codesign -dvv "$1" 2>&1)
    # Notarization requires the hardened runtime.
    printf '%s\n' "$info" | grep -q '^CodeDirectory.*flags=.*runtime' ||
        fail "$(basename "$1") is not signed with the hardened runtime"
    [ $DRY = 1 ] && return 0
    printf '%s\n' "$info" | grep -qxF "Authority=$IDENTITY" || fail "$(basename "$1") is not signed by $IDENTITY"
    printf '%s\n' "$info" | grep -qxF "TeamIdentifier=$TEAM" || fail "$(basename "$1") does not carry team $TEAM"
    printf '%s\n' "$info" | grep -q '^Timestamp=' || fail "$(basename "$1") has no secure timestamp"
    # A debugging entitlement is the usual reason the notary service says no.
    ! codesign -d --entitlements - --xml "$1" 2>/dev/null | grep -q 'get-task-allow' ||
        fail "$(basename "$1") carries get-task-allow"
}
check_signature "$SAVER"
check_signature "$APP"

# --- notarize the bundles ----------------------------------------------------
# Twice over, bundles first and then the image. A ticket stapled to the image
# vouches for the image; the saver and the app are copied out of it and
# opened on their own, possibly offline, so each carries its own.
notarize() {   # <file to submit>
    local result id status
    result=$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json) ||
        die "notarytool could not submit $(basename "$1")"
    id=$(printf '%s' "$result" | plutil -extract id raw -)
    status=$(printf '%s' "$result" | plutil -extract status raw -)
    if [ "$status" != Accepted ]; then
        xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2
        fail "the notary service answered \"$status\" for $(basename "$1") (submission $id, log above)"
    fi
    echo "notarized $(basename "$1") ($id)"
}
if [ $DRY = 0 ]; then
    # The service takes an archive, not a directory.
    mkdir "$OUT/submit" && cp -R "$SAVER" "$APP" "$OUT/submit/" || exit 2
    ditto -c -k --keepParent "$OUT/submit" "$OUT/bundles.zip" || exit 2
    notarize "$OUT/bundles.zip"
    xcrun stapler staple "$SAVER" || fail "could not staple the saver"
    xcrun stapler staple "$APP" || fail "could not staple the app"
fi

# --- the image ---------------------------------------------------------------
cp -R "$SAVER" "$APP" "$STAGE/" || exit 2
ln -s /Applications "$STAGE/Applications" || exit 2
cp "$SRC/LICENSE.txt" "$STAGE/License.txt" || die "no LICENSE.txt at ${sha:0:12}"
cat > "$STAGE/How to Install.txt" <<TXT
Hyperspace $version

THE SCREEN SAVER
  Double-click "Hyperspace.saver". System Settings opens and asks whether to
  install it; choose Install. Then pick Hyperspace under Screen Saver.

THE APP
  Drag "Hyperspace" onto the Applications folder beside it, then open it from
  Applications. It shows the same picture in a window: Settings is Command-comma,
  Control-Command-F goes full screen, and Esc comes back.

You can install either one without the other. They keep separate settings.

Needs macOS 26 or later on a Mac with Apple silicon.

Hyperspace is free software under the GNU General Public License, version 2;
see License.txt. The source for this build is commit
${sha:0:12} of https://github.com/fiazsami/hyperspace
TXT

name=Hyperspace-$version
[ $DRY = 1 ] && name=$name-DRY-RUN-not-for-download
DMG=$OUT/$name.dmg
hdiutil create -quiet -volname "Hyperspace $version" -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG" ||
    die "hdiutil could not make the image"

if [ $DRY = 0 ]; then
    codesign --sign "$IDENTITY" --timestamp "$DMG" || die "could not sign the image"
    notarize "$DMG"
    xcrun stapler staple "$DMG" || fail "could not staple the image"

    # Gatekeeper's own verdict, which is the one a downloader gets.
    xcrun stapler validate "$DMG"   || fail "the image's ticket does not validate"
    xcrun stapler validate "$SAVER" || fail "the saver's ticket does not validate"
    xcrun stapler validate "$APP"   || fail "the app's ticket does not validate"
    spctl --assess --type open --context context:primary-signature "$DMG" || fail "Gatekeeper rejects the image"
    spctl --assess --type execute "$APP" || fail "Gatekeeper rejects the app"
fi

# --- what is in it -----------------------------------------------------------
# Read back from the image itself, not from the staging folder it was made of.
mount=$(mktemp -d "$OUT/mount.XXXXXX") || exit 2
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$DMG" || die "the image does not mount"
contents=$(ls "$mount" | sort | tr '\n' '|')
ok=1
[ "$contents" = "Applications|How to Install.txt|Hyperspace.app|Hyperspace.saver|License.txt|" ] || ok=0
codesign --verify --deep --strict "$mount/Hyperspace.saver" "$mount/Hyperspace.app" || ok=0
hdiutil detach -quiet "$mount" || echo "release: could not detach $mount" >&2
[ $ok = 1 ] || fail "the image does not hold exactly the saver, the app and their notes (found: $contents)"

echo
echo "$DMG"
echo "  version   $version, commit ${sha:0:12}"
echo "  saver     $saver_id"
echo "  app       $app_id"
echo "  sha256    $(shasum -a 256 "$DMG" | cut -d' ' -f1)"
if [ $DRY = 1 ]; then
    echo "  DRY RUN: signed ad hoc, not notarized. It will not open once downloaded."
else
    echo "  signed by $IDENTITY, notarized and stapled"
fi
