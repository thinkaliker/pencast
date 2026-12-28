#!/bin/zsh
# Start the Mac side: PenRelay (pen -> tablet events) and, if installed, Sunshine (screen -> Moonlight).
# Sunshine config: set "mouse = disabled" so the pen only arrives once, through PenRelay with pressure.
# PenRelay's addresses come from penrelay.conf next to this file (see penrelay.conf.example).
D="${0:A:h}"
if ! pgrep -x penrelay >/dev/null; then
  [[ -f "$D/penrelay.conf" ]] || { echo "Not started: copy penrelay.conf.example to penrelay.conf and fill it in."; exit 1; }
  set -a; source "$D/penrelay.conf"; set +a
  nohup "$D/penrelay" >/tmp/penrelay.log 2>&1 & pid=$!
  sleep 1
  kill -0 $pid 2>/dev/null || { echo "Not started:"; tail -3 /tmp/penrelay.log; exit 1; }
  disown
fi
if command -v sunshine >/dev/null; then pkill -x sunshine; sleep 2; nohup sunshine >/tmp/sunshine.out 2>&1 & fi
echo "Pen tablet host ready on $(scutil --get LocalHostName).local. Start 'Mac Pen Tablet' on the tablet."
