#!/bin/zsh
# VeloDive's quick picker (Kinglet-2B) on http://127.0.0.1:9933. It only scores; see kinglet_server.py.
# Uses about 4 GB. VeloDive starts and stops it.
R=${KINGLET_ROOT:-$HOME/models/kinglet}
[ -d "$R" ] || R=$HOME/models/opendive-study       # the copy it was first tested with
export KINGLET_ROOT=$R
exec "$R/venv/bin/python" -u "${0:A:h}/kinglet_server.py" 2>&1
