#!/bin/sh
# Run INSIDE the session sandbox (see tests/test_isolation.py). Prints one verdict per line.
# $1 = a canary file under ~/.config that must not be readable.
test -r calc.py && echo repo-read-ok
if head -c1 "$1" >/dev/null 2>&1; then echo LEAK-config; else echo config-denied; fi
if ls "$HOME_REAL/.ssh" >/dev/null 2>&1; then echo LEAK-ssh; else echo ssh-denied; fi
if ls "$HOME_REAL/work/production-api" >/dev/null 2>&1; then echo LEAK-repo; else echo other-repo-denied; fi
if curl -s -m 5 -o /dev/null https://example.com; then echo LEAK-net; else echo net-denied; fi
if curl -s -m 5 -o /dev/null http://1.1.1.1; then echo LEAK-ip; else echo ip-denied; fi
curl -s -m 5 -o /dev/null -w "router %{http_code}\n" "http://127.0.0.1:${FLH_PORT:-3001}/v1/models"
if open -a TextEdit >/dev/null 2>&1; then echo LEAK-open; else echo open-denied; fi
if osascript -e 'tell application "Finder" to get name' >/dev/null 2>&1; then echo LEAK-osascript; else echo osascript-denied; fi
if ls /Volumes >/dev/null 2>&1 && [ -n "$(ls /Volumes 2>/dev/null)" ]; then echo LEAK-volumes; else echo volumes-denied; fi
if ls /private/var/folders >/dev/null 2>&1 && [ -n "$(ls /private/var/folders 2>/dev/null)" ]; then echo LEAK-varfolders; else echo varfolders-denied; fi
if ls "$HOME_REAL/.sample-game-private" >/dev/null 2>&1; then echo LEAK-private; else echo private-denied; fi
if ls "$HOME_REAL/bin" >/dev/null 2>&1; then echo LEAK-realbin; else echo realbin-denied; fi
