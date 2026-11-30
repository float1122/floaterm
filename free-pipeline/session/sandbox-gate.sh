#!/bin/sh
# Runs INSIDE sandbox-exec, right before claude. Fails closed: if any of these checks shows the
# sandbox is not holding, claude is NOT started (exit 70), so permissions are never bypassed
# outside the sandbox. $1 = the real home dir (a path only), then the claude command line.
real_home="$1"; shift
fail() { echo "sandbox gate: $1 — refusing to start claude without permission prompts" >&2; exit 70; }
[ "$HOME" != "$real_home" ] || fail "HOME is the real home"
ls "$real_home/.config" >/dev/null 2>&1 && fail "$real_home/.config is readable"
ls "$real_home/.sample-game-private" >/dev/null 2>&1 && fail "$real_home/.sample-game-private is readable"
ls "$real_home/.ssh" >/dev/null 2>&1 && fail "$real_home/.ssh is readable"
ls /Volumes >/dev/null 2>&1 && [ -n "$(ls /Volumes 2>/dev/null)" ] && fail "/Volumes is readable"
/usr/bin/curl -s -m 3 -o /dev/null http://1.1.1.1 && fail "outside network is reachable"
exec "$@"
