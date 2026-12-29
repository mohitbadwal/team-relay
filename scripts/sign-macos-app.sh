#!/bin/sh
# Sign an app with a certificate that is made once and stays on this Mac.
#
# macOS remembers Screen Recording and similar permissions by the signature. An
# ad-hoc signature changes with every build, so each update looked like a new
# app and had to be allowed again. The certificate says only "built on this Mac";
# it is not trusted for anything and is never sent anywhere.
set -eu
[ $# -eq 1 ] || { printf 'Usage: %s APP\n' "$0" >&2; exit 2; }
app=$1
dir=${TEAM_RELAY_SIGNING_DIR:-"$HOME/Library/Application Support/team-relay/signing"}
keychain="$dir/signing.keychain-db"
name='Team Relay on this Mac'
umask 077

# codesign only looks in keychains on the user's list. Another HOME gives it a
# list of its own, so the user's keychains and their order stay untouched.
security_here() { HOME="$dir" security "$@"; }
identity() { security_here find-identity -p codesigning "$keychain" 2>/dev/null | sed -n 's/.*) \([0-9A-F]\{40\}\) .*/\1/p' | head -n 1; }
unlock() { printf 'unlock-keychain -p %s "%s"\n' "$(cat "$dir/password")" "$keychain" | security_here -i >/dev/null 2>&1; }

create() {
  mkdir -p "$dir/Library/Preferences"
  chmod 700 "$dir"
  # A half-made one from an interrupted run is moved aside, not used.
  [ ! -e "$keychain" ] || mv "$keychain" "$keychain.unusable-$(date +%Y%m%d%H%M%S)"
  cat > "$dir/certificate.conf" <<'CONF'
[req]
distinguished_name = name
x509_extensions = use
prompt = no
[name]
CN = Team Relay on this Mac
[use]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONF
  /usr/bin/openssl rand -hex 24 > "$dir/password"
  # Commands go in through stdin, so that no password shows in the process list.
  security_here -i >/dev/null 2>&1 <<COMMANDS
create-keychain -p $(cat "$dir/password") "$keychain"
set-keychain-settings "$keychain"
unlock-keychain -p $(cat "$dir/password") "$keychain"
list-keychains -d user -s "$keychain"
COMMANDS
  # The private key goes straight into the keychain and is never in a file. This
  # password only covers the pipe.
  pem=$(/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 7300 -config "$dir/certificate.conf" -keyout /dev/stdout 2>/dev/null)
  printf '%s\n' "$pem" | /usr/bin/openssl pkcs12 -export -passout pass:pipe -name "$name" |
    security_here import /dev/stdin -f pkcs12 -k "$keychain" -P pipe -T /usr/bin/codesign >/dev/null 2>&1
  # Without this, macOS asks for a password each time codesign uses the key.
  printf 'set-key-partition-list -S apple-tool:,apple: -s -k %s "%s"\n' "$(cat "$dir/password")" "$keychain" | security_here -i >/dev/null 2>&1
}

sign_with_certificate() {
  created=
  if [ ! -f "$dir/password" ] || ! unlock || [ -z "$(identity)" ]; then
    create || return 1
    created=1
  fi
  certificate=$(identity)
  [ -n "$certificate" ] || return 1
  HOME="$dir" codesign --force --keychain "$keychain" --sign "$certificate" "$app" >/dev/null 2>&1 || return 1
  codesign --verify --strict "$app" >/dev/null 2>&1 || return 1
  [ -n "$created" ] || return 0
  # What was allowed for an earlier ad-hoc build no longer counts, but System
  # Settings would still show it as on. Clear it, so that macOS asks once more.
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
  tccutil reset ScreenCapture "$bundle_id" >/dev/null 2>&1 || true
  printf 'Signed with a new certificate for this Mac. macOS asks for Screen Recording once more, then keeps it across updates.\n'
}

if ! sign_with_certificate; then
  codesign --force --deep --sign - "$app" >/dev/null 2>&1
  printf 'Could not use a certificate for this Mac, so macOS may ask for permissions again after each update.\n' >&2
fi
