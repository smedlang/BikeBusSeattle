#!/usr/bin/env bash
# Download the inputs OpenTripPlanner needs to build a Seattle-area graph:
#   1) an OSM extract (bike/walk network)
#   2) GTFS feeds for all major transit agencies
#   3) a GBFS feed for Lime bikeshare
#   4) build-config.json + router-config.json
#
# All outputs land in ./data/, which docker-compose mounts into OTP.
#
# Re-run whenever you want fresh data. Delete ./graphs/graph.obj afterwards
# to force OTP to rebuild on next `docker compose up`.

set -euo pipefail

DATA_DIR="$(cd "$(dirname "$0")" && pwd)/data"
mkdir -p "$DATA_DIR"
cd "$DATA_DIR"

echo "==> 1/4  OSM extract (Washington state, ~450 MB)"
# Geofabrik is the standard source. Washington-latest is small enough that
# we don't bother clipping for an MVP; OTP will ignore far-away geometry.
curl -L --fail -o washington.osm.pbf \
  https://download.geofabrik.de/north-america/us/washington-latest.osm.pbf

echo "==> 2/4  GTFS feeds"
# These are the canonical publisher URLs. If any 404s, grab the current URL
# from https://mobilitydatabase.org (search for the agency) and update below.
#
# Sound Transit publishes a CONSOLIDATED Puget Sound feed that contains KCM,
# Community Transit, Pierce Transit, Seattle Streetcar, Swift BRT, Link
# light rail, Sounder commuter rail, and ST Express all in one file. That's
# the only feed we need. Get the current direct-download URL from
# https://mobilitydatabase.org/feeds (search "Sound Transit") and paste below.
#
GTFS=(
  # Puget Sound consolidated feed (Sound Transit + KCM + CT + PT + Streetcar)
  "https://mobilitydatabase.org/PASTE-CURRENT-DIRECT-URL-HERE|soundtransit.zip"
)

for entry in "${GTFS[@]}"; do
  url="${entry%%|*}"
  out="${entry##*|}"
  echo "    -> $out"
  if ! curl -L --fail --silent --show-error -o "$out" "$url"; then
    echo "       WARNING: failed to fetch $url"
    echo "       Find the current feed URL at https://mobilitydatabase.org and edit this script."
  fi
done

echo "==> 3/4  GBFS feed for Lime Seattle"
# OTP reads GBFS via a pointer in router-config.json (written below).
# Nothing to download here — OTP pulls it live at startup.

echo "==> 4/4  OTP config"
cat > build-config.json <<'JSON'
{
  "osmDefaults": { "timeZone": "America/Los_Angeles" },
  "transitFeeds": [
    { "type": "gtfs", "source": "kcm.zip" },
    { "type": "gtfs", "source": "soundtransit.zip" },
    { "type": "gtfs", "source": "ct.zip" }
  ],
  "osm": [{ "source": "washington.osm.pbf" }]
}
JSON

cat > router-config.json <<'JSON'
{
  "routingDefaults": {
    "numItineraries": 5,
    "walkSpeed": 1.3,
    "bikeSpeed": 4.3,
    "bikeSafetyFactor": 1.4,
    "transferSlack": 120
  },
  "updaters": [
    {
      "type": "vehicle-rental",
      "sourceType": "gbfs",
      "url": "https://data.lime.bike/api/partners/v2/gbfs/seattle/gbfs.json",
      "network": "lime-seattle",
      "frequencySec": 60
    }
  ]
}
JSON

echo
echo "Done. Data in: $DATA_DIR"
ls -lh "$DATA_DIR"
echo
echo "Next: cd .. && docker compose up -d"
