#!/bin/bash
# Builds the macOS app (~/Applications/VPN Hub.app). The Windows app builds in windows/ (see README).
exec "$(dirname "$0")/mac/build.sh" "$@"
