# Signing Swiftty.app, for bundle.sh and release.sh, which read this file (it is not run
# by itself).
#
#   sign_app <Swiftty.app> <identity> [options for codesign...]
#
# signs every piece of code in the app with the identity ("-" for none) and the options,
# from the inside out: each piece before what holds it, so that every signature covers
# what it should. codesign's --deep is not used for signing: it gives every piece the
# same options and entitlements, which is wrong as soon as one piece needs its own.
#
# The order: the backends (programs the app runs), then what Sparkle carries inside
# itself, in the order and with the options of Sparkle's own instructions for signing
# it again (sparkle-project.org/documentation/sandboxing, "Code Signing"): the two XPC
# services, the program that installs an update, the app that shows its progress, then
# Sparkle, then the app.
#
# About entitlements, as found in the Sparkle this project builds with (2.10): the
# downloader service has none; Sparkle's instructions keep whatever it has all the
# same, because a sandboxed setup gives it one, and so does this. Autoupdate comes with
# an application identifier of the Sparkle project's, which those instructions do not
# keep, and neither does this. Nothing else has any.
#
# A piece that can't be signed stops the script (the callers run under set -e), and so
# does one this list doesn't know of: the check at the end looks into everything.
sign_app() {
  local app="$1" identity="$2"
  shift 2
  local sparkle="$app/Contents/Frameworks/Sparkle.framework"
  local inside="$sparkle/Versions/Current"
  local helper
  # ${@+"$@"}: the options if there are any; bash 3.2 takes a bare "$@" without any for
  # an unset variable under set -u.
  for helper in "$app"/Contents/Helpers/*; do
    codesign --force --sign "$identity" ${@+"$@"} "$helper"
  done
  codesign --force --sign "$identity" ${@+"$@"} "$inside/XPCServices/Installer.xpc"
  codesign --force --sign "$identity" ${@+"$@"} --preserve-metadata=entitlements "$inside/XPCServices/Downloader.xpc"
  codesign --force --sign "$identity" ${@+"$@"} "$inside/Autoupdate"
  codesign --force --sign "$identity" ${@+"$@"} "$inside/Updater.app"
  codesign --force --sign "$identity" ${@+"$@"} "$sparkle"
  codesign --force --sign "$identity" ${@+"$@"} "$app"
  codesign --verify --deep --strict "$app"
}
