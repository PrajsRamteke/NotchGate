#!/usr/bin/env bash
# The fixed, self-signed "NotchGate Release" identity that release builds are signed with.
#
# macOS ties permissions (Accessibility, microphone, folders) to an app's signature. An
# ad-hoc signature is a hash of the build, so every update looks like a new app and loses
# them. With one identity for every release, users allow NotchGate once.
#
#   Scripts/release-identity.sh --setup          # once, by the maintainer: create it and
#                                                # upload it to GitHub Actions' secrets
#   Scripts/release-identity.sh --create         # only create it on this Mac
#   Scripts/release-identity.sh --available      # exit 0 if a build can use it
#   Scripts/release-identity.sh --import FILE    # put it in a new keychain (bundle.sh)
#
# It is read from NOTCHGATE_SIGNING_P12 (base64) and NOTCHGATE_SIGNING_PASSWORD, as on
# GitHub Actions, or else from the folder below. Never commit it: whoever has it can sign an
# app that macOS takes for NotchGate, with the permissions users gave it.
set -euo pipefail

NAME="NotchGate Release"
STORE="${NOTCHGATE_SIGNING_DIR:-$HOME/Library/Application Support/NotchGate Signing}"
P12="$STORE/identity.p12"
PASSWORD_FILE="$STORE/password"
# Apple's LibreSSL writes PKCS#12 files that `security import` reads; OpenSSL 3 doesn't by default.
OPENSSL=/usr/bin/openssl

in_environment() { [[ -n "${NOTCHGATE_SIGNING_P12:-}" && -n "${NOTCHGATE_SIGNING_PASSWORD:-}" ]]; }
on_disk() { [[ -f "$P12" && -f "$PASSWORD_FILE" ]]; }

create() {
    if on_disk; then
        echo "• Already created: $STORE"
        return
    fi
    # Never replace half of an identity: a new one resets every user's permissions.
    [[ ! -e "$P12" && ! -e "$PASSWORD_FILE" ]] || { echo "✗ $STORE is incomplete; restore it from a backup." >&2; exit 1; }
    umask 077
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    cat > "$WORK/cert.conf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
    "$OPENSSL" rand -hex 24 > "$WORK/password"
    "$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$WORK/cert.conf" \
        -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
    "$OPENSSL" pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
        -name "$NAME" -out "$WORK/identity.p12" -passout "file:$WORK/password"
    mkdir -p "$STORE"
    chmod 700 "$STORE"
    cp "$WORK/password" "$PASSWORD_FILE"
    cp "$WORK/identity.p12" "$P12"
    echo "✓ Created the \"$NAME\" identity in $STORE"
    echo "  Back that folder up somewhere private."
}

case "${1:-}" in
--create)
    create
    ;;
--setup)
    command -v gh >/dev/null 2>&1 || { echo "✗ This needs the GitHub CLI (gh), signed in." >&2; exit 1; }
    create
    # Through stdin, so neither shows up in the process list.
    base64 < "$P12" | gh secret set NOTCHGATE_SIGNING_P12
    gh secret set NOTCHGATE_SIGNING_PASSWORD < "$PASSWORD_FILE"
    echo "✓ GitHub Actions signs releases with it from the next push to main."
    ;;
--available)
    in_environment || on_disk
    ;;
--import)
    KEYCHAIN="${2:?usage: release-identity.sh --import KEYCHAIN_FILE}"
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    if in_environment; then
        printf '%s' "$NOTCHGATE_SIGNING_P12" | base64 --decode > "$WORK/identity.p12"
        PASSWORD="$NOTCHGATE_SIGNING_PASSWORD"
    elif on_disk; then
        cp "$P12" "$WORK/identity.p12"
        PASSWORD="$(cat "$PASSWORD_FILE")"
    else
        echo "✗ No release signing identity. Run Scripts/release-identity.sh --setup" >&2
        exit 1
    fi
    # The keychain only lives for one build; bundle.sh deletes it.
    security create-keychain -p "$PASSWORD" "$KEYCHAIN"
    security set-keychain-settings "$KEYCHAIN"
    security unlock-keychain -p "$PASSWORD" "$KEYCHAIN"
    security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign >/dev/null
    # Let codesign use the key without a prompt.
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$PASSWORD" "$KEYCHAIN" >/dev/null
    # macOS 26 and older only find an identity in a listed keychain, whatever `codesign
    # --keychain` says. Only on GitHub's throwaway Macs: nobody's own list is touched.
    if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
        LISTED=("$KEYCHAIN")
        while IFS= read -r line; do LISTED+=("$line"); done \
            < <(security list-keychains -d user | sed -E 's/^ *"(.*)"$/\1/')
        security list-keychains -d user -s "${LISTED[@]}"
    fi
    ;;
*)
    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
