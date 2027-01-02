# shellcheck shell=sh
# Runs inside caddy-waf. Prints "unchanged" when the running config is the same after the reload
# (`caddy reload` succeeds either way and says nothing).
config() { wget -qO- http://caddy-control:2019/config/ 2>/dev/null; }
before="$(config)"
caddy reload --config /etc/caddy/Caddyfile || exit 1
if [ -n "$before" ] && [ "$before" = "$(config)" ]; then echo unchanged; fi
