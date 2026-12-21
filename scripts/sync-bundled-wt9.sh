#!/bin/bash
#
# Copy the WT9's checklists and F-HVXA's mass and balance file into the app's bundle from the checklists
# repository, their source of truth.
#
# The app bundles the free aircraft so it works offline and before the first API call; the API serves
# the checklists repository's copy, and the app takes it over the bundled one whenever its `version` is
# the same or newer. So the bundle is only a snapshot, and it should be the repository's as it ships.
# The mass and balance file works the same way (6.11.1): the app uses the bundled copy until it holds the
# API's copy at the same or a higher `revision`, and not at all once the API's list withdraws the file.
# Run before every release (and after any WT9 change there), then commit the three files if they changed.
#
# Reads origin/main of the checklists repository, never its working copy: a local edit or another
# branch there is not what the API serves. Usage, from this repository's root:
#   scripts/sync-bundled-wt9.sh [path to AeroCheck-checklists]   (default ../AeroCheck-checklists)

set -euo pipefail

CHECKLISTS=${1:-../AeroCheck-checklists}
SOURCE=checklists/wt9-dynamic/current
MASS_BALANCE=checklists/wt9-dynamic/massbalance/F-HVXA.json
TARGET=AeroCheck/Resources

if [ ! -d "${TARGET}" ]; then
  echo "Run from the app repository's root." >&2
  exit 1
fi

git -C "${CHECKLISTS}" fetch -q origin main
git -C "${CHECKLISTS}" show "origin/main:${SOURCE}/F-HVXA_en.json" > "${TARGET}/wt9-dynamic-bundled.json"
git -C "${CHECKLISTS}" show "origin/main:${SOURCE}/F-HVXA_fr.json" > "${TARGET}/wt9-dynamic-bundled-fr.json"
git -C "${CHECKLISTS}" show "origin/main:${MASS_BALANCE}" > "${TARGET}/wt9-dynamic-massbalance.json"

FILES=("${TARGET}/wt9-dynamic-bundled.json" "${TARGET}/wt9-dynamic-bundled-fr.json" "${TARGET}/wt9-dynamic-massbalance.json")

# git status, not git diff: a file git doesn't track yet is a change too.
if [ -z "$(git status --porcelain -- "${FILES[@]}")" ]; then
  echo "The bundled WT9 is already the checklists repository's ($(git -C "${CHECKLISTS}" rev-parse --short origin/main))."
else
  git status --short -- "${FILES[@]}"
  echo "Updated from the checklists repository's $(git -C "${CHECKLISTS}" rev-parse --short origin/main): run the tests, then commit the files that changed."
fi
