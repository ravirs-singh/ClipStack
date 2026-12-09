#!/bin/bash
# Builds ClipStack.app (release) into ./dist and relaunches it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=dist/ClipStack.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/ClipStack "$APP/Contents/MacOS/ClipStack"
cp Info.plist "$APP/Contents/Info.plist"
cp Assets/menubar.png Assets/menubar@2x.png "$APP/Contents/Resources/" 2>/dev/null || true
mkdir -p "$APP/Contents/Resources"
iconutil -c icns Assets/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
# Sign with a persistent self-signed identity. An ad-hoc signature has no stable
# identity, so macOS ties Accessibility / Screen Recording grants to the exact binary
# and silently revokes them on every rebuild. A local certificate keeps them.
IDENTITY="ClipStack Dev"
# Look the certificate up by name (not via find-identity, which hides untrusted ones and
# would otherwise mint a brand-new identity on every build, resetting the permissions again).
if ! security find-certificate -c "$IDENTITY" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1; then
    echo "Creating local code-signing certificate '$IDENTITY' (one-time)…"
    TMP=$(mktemp -d)
    cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $IDENTITY
[ext]
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
CNF
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1
    # OpenSSL 3 defaults to AES/PBKDF2 for PKCS#12, which macOS cannot import
    # ("MAC verification failed"); force the legacy algorithms macOS understands.
    openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
        -name "$IDENTITY" -passout pass:clipstack -out "$TMP/dev.p12" \
        -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES >/dev/null 2>&1
    security import "$TMP/dev.p12" -k ~/Library/Keychains/login.keychain-db -P clipstack \
        -T /usr/bin/codesign -T /usr/bin/security >/dev/null
    security set-key-partition-list -S apple-tool:,apple: -s -k "" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1 || true
    # Trust the certificate for code signing so codesign accepts it without a dialog.
    security add-trusted-cert -p codeSign -k ~/Library/Keychains/login.keychain-db "$TMP/cert.pem" 2>/dev/null \
        || sudo security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$TMP/cert.pem"
    rm -rf "$TMP"
fi
if codesign --force --deep --sign "$IDENTITY" "$APP" 2>"$APP.sign.log"; then
    rm -f "$APP.sign.log"
    echo "Signed with '$IDENTITY' (permissions persist across rebuilds)."
else
    echo "WARNING: signing with '$IDENTITY' failed — $(tr '\n' ' ' < "$APP.sign.log")"
    echo "         Falling back to ad-hoc; Accessibility will reset on every rebuild."
    echo "         Fix: open Keychain Access → login → My Certificates → 'ClipStack Dev' → Trust → Code Signing: Always Trust."
    rm -f "$APP.sign.log"
    codesign --force --deep --sign - "$APP"
fi

# `open` on an already-running app just activates the old process, so quit it first.
if pgrep -xq ClipStack; then
    killall ClipStack
    sleep 0.5
fi
open "$APP"
echo "Built and launched $APP ($(date '+%b %d %H:%M'))"
