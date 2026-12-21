#!/usr/bin/env bash
# Redraws the Sprint 9 Day 2 and Day 3 infographics into sprints/sprint-9/.
# Needs python3 and docker. Fonts and rsvg-convert come from a small image
# (ubuntu:24.04 + librsvg2-bin, fonts-lato, fonts-dejavu-core), built if missing.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(cd "$HERE/.." && pwd)"
IMG=s8-svgrender:local
if ! docker image inspect "$IMG" >/dev/null 2>&1; then
  printf 'FROM ubuntu:24.04\nRUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends librsvg2-bin fonts-lato fonts-dejavu-core >/dev/null && rm -rf /var/lib/apt/lists/*\n' \
    | docker build -q -t "$IMG" - >/dev/null
fi
FONTDIR="$(mktemp -d)"; trap 'rm -rf "$FONTDIR"' EXIT
docker run --rm -v "$FONTDIR":/o "$IMG" bash -c 'cp /usr/share/fonts/truetype/lato/Lato-Regular.ttf /usr/share/fonts/truetype/lato/Lato-Bold.ttf /usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf /usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf /o/ && chmod 644 /o/*'
FONTDIR="$FONTDIR" python3 "$HERE/gen_s9d2.py" "$OUT"
FONTDIR="$FONTDIR" python3 "$HERE/gen_s9d3.py" "$OUT"
docker run --rm -v "$OUT":/w "$IMG" bash -c 'cd /w && for f in walking-the-chain one-request-two-answers who-holds-the-pen; do rsvg-convert -z 1.5 -o $f.png $f.svg; done'
echo "rendered: $OUT/walking-the-chain.{svg,png} $OUT/one-request-two-answers.{svg,png} $OUT/who-holds-the-pen.{svg,png}"
