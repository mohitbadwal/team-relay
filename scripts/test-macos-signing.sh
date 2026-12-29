#!/bin/sh
# An update has to look like the same app to macOS, or permissions are asked
# again. Uses its own certificate folder and leaves it in the temporary folder.
set -eu
root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/team-relay-signing.XXXXXX")
export TEAM_RELAY_SIGNING_DIR="$work/signing folder"
fail() { printf 'FAIL %s (see %s)\n' "$1" "$work" >&2; exit 1; }
build() { # NAME: a different program each time, as after an update
  mkdir -p "$work/$1/Test.app/Contents/MacOS"
  printf 'int main(void){return %d;}\n' "$2" > "$work/$1/main.c"
  cc "$work/$1/main.c" -o "$work/$1/Test.app/Contents/MacOS/Test"
  cat > "$work/$1/Test.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>io.teamrelay.signing-test</string><key>CFBundleExecutable</key><string>Test</string></dict></plist>
PLIST
}
sign() { sh "$root/scripts/sign-macos-app.sh" "$work/$1/Test.app" 2>&1; }
rule() { codesign -d -r- "$work/$1/Test.app" 2>&1 | sed -n 's/^#* *designated => //p'; }
keychains() { security list-keychains -d user; security default-keychain -d user 2>&1 || true; }

before=$(keychains)
build first 1; build second 2; build third 3; build fourth 4
sign first | grep -q 'once more' || fail 'the first signature has to say that macOS asks once more'
[ -z "$(sign second)" ] || fail 'an update must not make a new certificate'
[ "$(rule first)" = "$(rule second)" ] || fail 'an update looks like another app'
codesign --verify --strict -R="$(rule first)" "$work/second/Test.app" || fail 'macOS would not accept the update as the same app'
cp -R "$work/second/Test.app" "$work/adhoc.app"
codesign --force --sign - "$work/adhoc.app" 2>/dev/null
! codesign --verify -R="$(rule first)" "$work/adhoc.app" 2>/dev/null || fail 'a build without the certificate passes as the app'
[ "$(keychains)" = "$before" ] || fail 'the keychain list of this user changed'
! grep -rlq 'PRIVATE KEY' "$TEAM_RELAY_SIGNING_DIR" || fail 'the private key is in a file'
[ -z "$(find "$TEAM_RELAY_SIGNING_DIR" -perm +077)" ] || fail 'others can read the certificate folder'

# A run that was interrupted before it had a certificate.
mv "$TEAM_RELAY_SIGNING_DIR/password" "$work/password"
sign third | grep -q 'once more' || fail 'an unusable certificate has to be replaced'

# Signing is a convenience: without it, the app still has to be built.
printf 'not a folder\n' > "$work/file"
TEAM_RELAY_SIGNING_DIR="$work/file/signing" sign fourth | grep -q 'may ask' || fail 'has to say when no certificate can be used'
codesign --verify --strict "$work/fourth/Test.app" || fail 'the app has no valid signature without a certificate'
printf 'Signing keeps the identity of the app across updates.\n'
