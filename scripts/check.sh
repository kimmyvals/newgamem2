#!/usr/bin/env bash
# Full local/CI verification: lint, headless sim tests, binary place build.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.rokit/bin:$PATH"

missing=0
for tool in selene lune rojo; do
	command -v "$tool" >/dev/null 2>&1 || missing=1
done
if [ "$missing" = 1 ] && command -v rokit >/dev/null 2>&1; then
	rokit install --no-trust-check
fi
for tool in selene lune rojo; do
	if ! command -v "$tool" >/dev/null 2>&1; then
		echo "check.sh: '$tool' not found (install Rokit, then run 'rokit install')" >&2
		exit 1
	fi
done

if [ ! -f roblox.yml ]; then
	selene generate-roblox-std
fi

echo "==> selene src"
selene src
echo "==> lune run tests/sim.luau"
lune run tests/sim.luau
echo "==> rojo build -o build.rbxl"
rojo build default.project.json -o build.rbxl
echo "check.sh: all checks passed"
