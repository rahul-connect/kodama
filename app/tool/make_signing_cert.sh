#!/bin/bash
# M7d: make the self-signed code-signing certificate that keeps Kodama's signature stable (see signing.sh), once per
# developer machine. It goes into your login keychain; macOS asks for your login password once to trust it for
# code signing. Then build as usual: build_release_mac.sh and install_dev_app.sh use it by themselves.
#   app/tool/make_signing_cert.sh            # writes app/build/signing/kodama-signing.p12 (+ its password file)
# CI: add the p12 as the repo secret MACOS_SIGN_P12 (base64, printed at the end) and its password as
# MACOS_SIGN_P12_PASSWORD; .github/workflows/release.yml imports it into a temporary keychain.
# Keep the p12 safe and reuse it: a new certificate changes the signature once (users are asked once more).
set -euo pipefail
NAME="${KODAMA_SIGN_IDENTITY:-Kodama Local Signing}"
DIR="$(cd "$(dirname "$0")/.." && pwd)/build/signing"
mkdir -p "$DIR" && chmod 700 "$DIR"
cd "$DIR"
if [ ! -f kodama-signing.p12 ]; then
  cat > cert.cnf <<CNF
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
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout key.pem -out cert.pem -config cert.cnf
  openssl rand -base64 24 > p12-password.txt
  openssl pkcs12 -export -inkey key.pem -in cert.pem -name "$NAME" -out kodama-signing.p12 \
    -passout file:p12-password.txt -legacy 2>/dev/null \
    || openssl pkcs12 -export -inkey key.pem -in cert.pem -name "$NAME" -out kodama-signing.p12 -passout file:p12-password.txt
  rm -f key.pem cert.cnf
  chmod 600 kodama-signing.p12 p12-password.txt
fi
security import kodama-signing.p12 -k "$HOME/Library/Keychains/login.keychain-db" -P "$(cat p12-password.txt)" \
  -T /usr/bin/codesign
security add-trusted-cert -r trustRoot -p codeSign -k "$HOME/Library/Keychains/login.keychain-db" cert.pem
security find-identity -p codesigning | grep "\"$NAME\"" && echo "Ready: builds are now signed with \"$NAME\"."
echo
echo "For CI: secret MACOS_SIGN_P12 = the output of:  base64 -i $DIR/kodama-signing.p12"
echo "        secret MACOS_SIGN_P12_PASSWORD = the content of $DIR/p12-password.txt"
