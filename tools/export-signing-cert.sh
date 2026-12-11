#!/usr/bin/env bash
# Exports the signing certificate install.sh signs with (and only that one, with its private key) to a .p12, for
# setting up another Mac without Xcode or an Apple ID: on that Mac, install.sh imports it (its first install asks for
# the file, or put it at ~/Documents/qmk-hid-host/signing.p12).
#
#   tools/export-signing-cert.sh [out.p12]     default ~/Desktop/qmk-hid-host-signing.p12
#
# Picks the identity as install.sh does (SIGN_IDENTITY, else Developer ID Application, else Apple Development). Asks
# for a password for the .p12 here, then macOS asks for the login keychain's password to allow the export.
# The .p12 is a private key: carry it in a password manager, never in this repo (it's public), and delete the copy
# once it's imported.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$HOME/Desktop/qmk-hid-host-signing.p12}"
die() { echo "error: $*" >&2; exit 1; }

[ ! -e "$OUT" ] || die "$OUT already exists; move it or pass another path"
[ -t 0 ] || die "run this in a terminal: it asks for a password"

# the same choice as install.sh's sign_identity
ids="$(security find-identity -v -p codesigning 2>/dev/null || true)"
line=
if [ -n "${SIGN_IDENTITY:-}" ]; then
    line="$(echo "$ids" | grep -F "$SIGN_IDENTITY" | head -1 || true)"
    [ -n "$line" ] || die "SIGN_IDENTITY $SIGN_IDENTITY isn't a valid signing identity here"
else
    for kind in "Developer ID Application" "Apple Development"; do
        line="$(echo "$ids" | grep -F "\"$kind:" | head -1 || true)"
        [ -z "$line" ] || break
    done
fi
[ -n "$line" ] || die "no valid Developer ID Application or Apple Development certificate in the keychain"
sha1="$(echo "$line" | awk '{ print $2 }')"
name="$(echo "$line" | sed -E 's/^[^"]*"(.*)"$/\1/')"
expires="$(security find-certificate -c "$name" -p | openssl x509 -noout -enddate | cut -d= -f2)"
echo "Exporting: $name"
echo "  SHA-1 $sha1, expires $expires"

while :; do
    read -rsp "Password for the .p12 (at least 8 characters): " password; echo
    [ ${#password} -ge 8 ] || { echo "  too short"; continue; }
    read -rsp "Again: " again; echo
    [ "$password" = "$again" ] && break
    echo "  they don't match"
done

work="$(mktemp -d)"
trap 'rm -rf "${work:?}"' EXIT
swiftc -O -o "$work/export" "$REPO/tools/export-signing-cert.swift" 2>"$work/build.log" || { cat "$work/build.log" >&2; die "couldn't build the exporter"; }
echo "macOS will ask for your login keychain password to allow the export..."
# the password on stdin, not the command line, where other processes could see it
printf '%s\n' "$password" | "$work/export" "$sha1" "$OUT"

# check the file opens with that password and holds this certificate
check="$(printf '%s\n' "$password" | openssl pkcs12 -in "$OUT" -nokeys -passin stdin 2>/dev/null | openssl x509 -noout -fingerprint -sha1 2>/dev/null | cut -d= -f2 | tr -d :)"
[ "$check" = "$sha1" ] || die "the exported file didn't check out (it holds ${check:-nothing readable}); delete $OUT and try again"

echo "Wrote $OUT (readable by you only)."
echo "On the other Mac: pull qmk-hid-host and run ./pipeline.sh deploy; its first install asks for this file (or put it"
echo "at ~/Documents/qmk-hid-host/signing.p12 first). macOS asks for the password above when importing it."
echo "Keep a copy in a password manager for when the certificate expires ($expires), and delete $OUT once it's moved."
