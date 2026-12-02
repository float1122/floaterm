#!/bin/bash
# Runs on the signing Mac, started by float/release/release.sh over ssh.
#
# Usage: remote-sign.sh <workdir>
# <workdir> holds the app, app.entitlements, release_helpers.py and remote.env
# (written by release.sh: identity, keychain, notary key file locations; no secrets).
# It signs the app inside-out with hardened runtime, notarizes it, staples it,
# and leaves the results in <workdir>/out. release.sh fetches them and removes
# <workdir>.
#
# The keychain password is read from its file by release_helpers.py and lives
# only in that process: never on a command line, in the environment or a log.
# Once unlocked, the keychain is locked again right after signing and, through
# the EXIT trap, whatever happens.
set -euo pipefail

W=${1:?usage: remote-sign.sh <workdir>}
# shellcheck source=/dev/null
. "$W/remote.env"
HELPERS="$W/release_helpers.py"
APP="$W/$APP_NAME"
ENTITLEMENTS="$W/app.entitlements"
OUT="$W/out"

expand_home() { case "$1" in "~") echo "$HOME" ;; "~/"*) echo "$HOME/${1#\~/}" ;; *) echo "$1" ;; esac; }
KEYCHAIN=$(expand_home "${SIGN_KEYCHAIN:-~/Library/Keychains/login.keychain-db}")
# Team IDs are 10 uppercase letters/digits; keep them out of logs.
mask() { sed -E 's/(^|[^A-Za-z0-9])[A-Z0-9]{10}([^A-Za-z0-9]|$)/\1<team-id>\2/g'; }

unlocked=0
lock_keychain() {
  if [ "$unlocked" = 1 ]; then
    security lock-keychain "$KEYCHAIN" || true
    echo "keychain: $(python3 -B "$HELPERS" status "$KEYCHAIN" 2>/dev/null || echo unknown)"
  fi
}
trap lock_keychain EXIT
trap 'exit 130' INT TERM HUP

if [ -n "${SIGN_KEYCHAIN_PASSWORD_FILE:-}" ]; then
  unlocked=1  # set first: lock even if unlocking half-fails
  python3 -B "$HELPERS" unlock "$KEYCHAIN" "$SIGN_KEYCHAIN_PASSWORD_FILE" "${SIGN_KEYCHAIN_PASSWORD_KEY:-PASSWORD}"
fi

sign() { codesign --force --options runtime --timestamp --keychain "$KEYCHAIN" --sign "$SIGN_IDENTITY" "$@"; }

echo "==> codesign (inside-out, hardened runtime)"
python3 -B "$HELPERS" plan "$APP" > "$W/plan.txt"
while IFS=$'\t' read -r kind rel; do
  case "$kind" in
    app)    sign --entitlements "$ENTITLEMENTS" "$APP" ;;
    # Helpers and nested code get hardened runtime only, no entitlements: the app's
    # TCC/Apple Events entitlements stay with the main executable.
    helper|nested) sign "$APP/$rel" ;;
    *) echo "unknown plan entry: $kind" >&2; exit 1 ;;
  esac
  echo "    signed $kind ${rel}"
done < "$W/plan.txt"
codesign --verify --deep --strict --verbose=2 "$APP" 2>&1 | sed "s|$W/||"

mkdir -p "$OUT"
DMG="$OUT/$ARTIFACT_BASE.dmg"
ZIP="$OUT/$ARTIFACT_BASE.zip"
if [ "${MAKE_DMG:-0}" = 1 ]; then
  echo "==> dmg"
  hdiutil create -quiet -volname "${APP_NAME%.app}" -srcfolder "$APP" -fs HFS+ -format UDZO -ov "$DMG"
  sign "$DMG"
  SUBMIT=$DMG
else
  SUBMIT="$W/submit.zip"
  ditto -c -k --keepParent "$APP" "$SUBMIT"
fi
lock_keychain  # signing is done; the notary wait doesn't need the keychain
unlocked=0

echo "==> notarize ($(basename "$SUBMIT"))"
KEY_ID=$(python3 -B "$HELPERS" env "$NOTARY_ENV_FILE" "${NOTARY_KEY_ID_VAR:-ASC_KEY_ID}")
ISSUER=$(python3 -B "$HELPERS" env "$NOTARY_ENV_FILE" "${NOTARY_ISSUER_VAR:-ASC_ISSUER_ID}")
KEY_PATH=$(expand_home "$(python3 -B "$HELPERS" env "$NOTARY_ENV_FILE" "${NOTARY_KEY_PATH_VAR:-ASC_KEY_PATH}")")
notary() { xcrun notarytool "$@" --key "$KEY_PATH" --key-id "$KEY_ID" --issuer "$ISSUER"; }
RESULT=$(notary submit "$SUBMIT" --wait --timeout "${NOTARY_TIMEOUT:-45m}" --output-format json)
STATUS=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')
SUB_ID=$(printf '%s' "$RESULT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')
echo "    submission $SUB_ID: $STATUS"
if [ "$STATUS" != Accepted ]; then
  echo "notarization failed: $STATUS" >&2
  [ -z "$SUB_ID" ] || notary log "$SUB_ID" 2>&1 | mask >&2 || true
  exit 1
fi

echo "==> staple"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
if [ "${MAKE_DMG:-0}" = 1 ]; then
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
fi
[ "$SUBMIT" = "$DMG" ] || rm -f "$SUBMIT"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "==> done: $(cd "$OUT" && ls)"
