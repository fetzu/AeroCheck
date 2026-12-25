#!/bin/bash
#
# Copy the border registry the app ships with from the production API, the one the App Store build reads, without what the
# app doesn't show (each rule's sources, the weekly job's flags).
#
# The app reads /data/border/v1/border.json and keeps the last download; until its first download (a first launch
# offline) it reads AeroCheck/Resources/border-rules.json. Run before every release, beside
# scripts/sync-briefing-registry.sh, then commit the file if it changed.
#
# The API answers only an app client: the script sends APP_CLIENT_SECRET from the untracked Secrets.xcconfig and
# never prints it. Usage, from this repository's root:
#   scripts/sync-border-rules.sh [API host]   (default api.aerocheck.app)

set -euo pipefail

HOST=${1:-api.aerocheck.app}
TARGET=AeroCheck/Resources/border-rules.json
SECRETS=Secrets.xcconfig

if [ ! -f "${TARGET}" ] || [ ! -f "${SECRETS}" ]; then
  echo "Run from the app repository's root, with Secrets.xcconfig in place." >&2
  exit 1
fi

SECRET=$(sed -n 's/^APP_CLIENT_SECRET[[:space:]]*=[[:space:]]*//p' "${SECRETS}" | tr -d '\r' | sed 's/[[:space:]]*$//')
if [ -z "${SECRET}" ]; then
  echo "No APP_CLIENT_SECRET in ${SECRETS}." >&2
  exit 1
fi

TMP=$(mktemp)
trap 'rm -f "${TMP}"' EXIT
STATUS=$(curl -s -o "${TMP}" -w '%{http_code}' -H "X-AeroCheck-Client: ${SECRET}" "https://${HOST}/data/border/v1/border.json")
if [ "${STATUS}" != "200" ]; then
  echo "The API answered ${STATUS}; ${TARGET} left as it was." >&2
  exit 1
fi

python3 - "${TMP}" "${TARGET}" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data.get("v") == 1, "schema"
assert len(data.get("countries", {})) >= 55, "countries"
def shown(rule):
    return {key: value for key, value in rule.items() if key != "sources"}
for country in data["countries"].values():
    country.pop("second", None)
    for way in ("arrive", "leave"):
        if way in country:
            country[way] = [shown(rule) for rule in country[way]]
    if "within" in country:
        country["within"] = {way: shown(rule) for way, rule in country["within"].items()}
data.pop("flags", None)
with open(sys.argv[2], "w", encoding="utf-8") as out:
    json.dump(data, out, ensure_ascii=False, indent=1, sort_keys=True)
    out.write("\n")
EOF

if git diff --quiet -- "${TARGET}"; then
  echo "The shipped border registry is already ${HOST}'s."
else
  git --no-pager diff --stat -- "${TARGET}"
  echo "Updated from ${HOST}: run BorderCrossingTests (every rule has words, every country a page), then commit the file."
fi
