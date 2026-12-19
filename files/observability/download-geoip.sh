#!/bin/sh
set -u

YEAR=$(date +%Y)
MONTH=$(date +%m)
DIR=/var/lib/vector-geoip

case "$MONTH" in
  01) PREVIOUS_YEAR=$((YEAR - 1)); PREVIOUS_MONTH=12 ;;
  02) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=01 ;;
  03) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=02 ;;
  04) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=03 ;;
  05) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=04 ;;
  06) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=05 ;;
  07) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=06 ;;
  08) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=07 ;;
  09) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=08 ;;
  10) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=09 ;;
  11) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=10 ;;
  12) PREVIOUS_YEAR=$YEAR; PREVIOUS_MONTH=11 ;;
esac

try_month() {
  URL=$(printf "$2" "$3" "$4")
  echo "Downloading $5 for $3-$4 from $URL ..."
  GZ="$DIR/$1.gz.tmp"
  MMDB="$DIR/$1.tmp"
  if wget -T 30 -q -O "$GZ" "$URL" && gunzip -c "$GZ" > "$MMDB" && mv -f "$MMDB" "$DIR/$1"; then
    rm -f "$GZ"
    echo "$5 installed."
  else
    echo "$5 download failed for $3-$4." >&2
    rm -f "$GZ" "$MMDB"
    return 1
  fi
}

download_mmdb() {
  if try_month "$1" "$2" "$YEAR" "$MONTH" "$3"; then
    return 0
  fi
  echo "$3 current-month download failed; trying previous month." >&2
  if try_month "$1" "$2" "$PREVIOUS_YEAR" "$PREVIOUS_MONTH" "$3"; then
    return 0
  fi
  echo "$3 download failed for current and previous month." >&2
  return 1
}

mkdir -p "$DIR"
download_mmdb geoip.mmdb \
  "https://download.db-ip.com/free/dbip-city-lite-%s-%s.mmdb.gz" \
  "GeoIP city database" || exit 1

download_mmdb asn.mmdb \
  "https://download.db-ip.com/free/dbip-asn-lite-%s-%s.mmdb.gz" \
  "GeoIP ASN database" || exit 1
