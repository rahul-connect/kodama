#!/bin/bash
# M7d: one stable code signature for every build, so the Keychain does not ask again after an update.
#
# Why: macOS lets an app read its Keychain items without asking only while the app's "designated requirement" is
# the same. An ad-hoc signature (codesign --sign -) has no certificate, so its requirement is the build's own hash:
# every new build looks like a different app and macOS asks for the login password again. Signed with one
# self-signed certificate, the requirement is "this bundle id, signed by this certificate", which stays the same
# across builds and updates.
#
# Trade-off: a self-signed certificate does not make Gatekeeper trust the app (first open still needs right-click →
# Open, as with ad-hoc), and the certificate must be kept: a new one changes the requirement once (one more prompt).
# A Developer ID certificate (M7) replaces it later with the same mechanism and adds notarization.
#
# Usage (sourced by build_release_mac.sh / install_dev_app.sh):  source signing.sh; kodama_sign <app or binary>...
# KODAMA_SIGN_IDENTITY: the certificate's name (default "Kodama Local Signing", made by make_signing_cert.sh; CI
# imports it from the repo secret MACOS_SIGN_P12). Without it the build is signed ad hoc, with a warning.
KODAMA_SIGN_IDENTITY="${KODAMA_SIGN_IDENTITY:-Kodama Local Signing}"

kodama_identity() {
  if security find-identity -p codesigning ${KODAMA_SIGN_KEYCHAIN:+"$KODAMA_SIGN_KEYCHAIN"} 2>/dev/null \
      | grep -q "\"$KODAMA_SIGN_IDENTITY\""; then
    echo "$KODAMA_SIGN_IDENTITY"
  else
    echo "-"
  fi
}

kodama_sign() {
  local id
  id="$(kodama_identity)"
  if [ "$id" = "-" ]; then
    echo "warning: signing ad hoc (no \"$KODAMA_SIGN_IDENTITY\" certificate): macOS will ask again for Keychain" \
         "access after this update. Make one with app/tool/make_signing_cert.sh." >&2
  else
    echo "Signing with \"$id\" (stable: Keychain access survives updates)"
  fi
  for target in "$@"; do
    codesign --force --deep --timestamp=none --sign "$id" ${KODAMA_SIGN_KEYCHAIN:+--keychain "$KODAMA_SIGN_KEYCHAIN"} "$target"
  done
}
