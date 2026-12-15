#!/bin/bash
# Tests für die GPS-Zuordnung. Vorher ./build.sh ausführen.
# Aufruf: ./tests/gps-test.sh
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="$PWD/RAW Import.app/Contents/MacOS/RAWImport"
T=$(mktemp -d)
export TZ=UTC
fail() { echo "❌ $*"; exit 1; }
check() { [[ "$2" == "$3" ]] && echo "✅ $1" || fail "$1: erwartet »$3«, bekommen »$2«"; }

cat > "$T/track.gpx" <<'GPX'
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1"><trk><trkseg>
<trkpt lat="50.0" lon="7.0"><ele>100</ele><time>2012-03-04T17:20:00Z</time></trkpt>
<trkpt lat="50.1" lon="7.2"><ele>200</ele><time>2012-03-04T17:22:00.000Z</time></trkpt>
<trkpt lat="50.2" lon="7.4"><time>2012-03-04T18:00:00Z</time></trkpt>
</trkseg></trk></gpx>
GPX

# 1) Zuordnung im Track
check "Mitte zwischen zwei Punkten" "$("$BIN" --test-gpx "$T/track.gpx" "2012-03-04 17:21:00")" "50.050000 7.100000 150.0"
check "Kamerauhr-Korrektur +1:00" "$("$BIN" --test-gpx "$T/track.gpx" "2012-03-04 17:20:00" "+1:00")" "50.050000 7.100000 150.0"
check "große Lücke, nah am Punkt" "$("$BIN" --test-gpx "$T/track.gpx" "2012-03-04 17:23:00")" "50.100000 7.200000 200.0"
check "große Lücke, weit weg" "$("$BIN" --test-gpx "$T/track.gpx" "2012-03-04 17:40:00")" "kein Punkt"
check "nach dem Track" "$("$BIN" --test-gpx "$T/track.gpx" "2012-03-04 18:05:00")" "kein Punkt"

# 2) In eine echte RAW-Datei schreiben (NEF aus den rawpy-Testdaten)
NEF="$T/iss030e122639.NEF"
curl -fsSL -o "$NEF" https://github.com/letmaik/rawpy/raw/main/test/iss030e122639.NEF
cp "$NEF" "$T/kopie.NEF"
OUT=$("$BIN" --test-embed "$T/kopie.NEF" 50.935173 6.953101) || fail "Einbetten: $OUT"
check "GPS in NEF eingebettet" "$OUT" "eingebettet 50.93517 6.95310"
if command -v exiftool >/dev/null; then
  check "exiftool liest die Koordinaten" "$(exiftool -n -s3 -GPSLatitude -GPSLongitude "$T/kopie.NEF" | xargs printf '%.5f ')" "50.93517 6.95310 "
  check "Aufnahmedatum unverändert" "$(exiftool -s3 -DateTimeOriginal "$T/kopie.NEF")" "$(exiftool -s3 -DateTimeOriginal "$NEF")"
fi

# 3) Kompletter Import mit Track (Foto vom 04.03.2012 17:20:59 liegt im Track)
mkdir -p "$T/karte/DCIM/100NIKON" "$T/ziel"
cp "$NEF" "$T/karte/DCIM/100NIKON/DSC_0001.NEF"
L1=$("$BIN" --test-import "$T/karte" "$T/ziel" "Test" "$T/track.gpx")
echo "   $L1"
[[ "$L1" == *"✅"*"📍"*"XMP, in RAW"* ]] || fail "Import mit GPS"
DEST="$T/ziel/RAW/2012/04.03.2012 Test/DSC_0001.NEF"
[[ -f "${DEST%.NEF}.xmp" ]] || fail "XMP-Datei fehlt"
echo "✅ Import mit GPS und XMP"
# zweiter Lauf: verortete Kopie (andere Größe) muss als gesichert erkannt werden
L2=$("$BIN" --test-import "$T/karte" "$T/ziel" "Test" "$T/track.gpx")
echo "   $L2"
[[ "$L2" == *"⏭"*"hat schon GPS"* ]] || fail "Zweiter Lauf erkennt die Kopie nicht"
check "Karte zeigt Foto als gesichert" "$("$BIN" --test-scan "$T/karte" "$T/ziel")" "DSC_0001.NEF gesichert"
# ohne Track: unverändert wie bisher
L3=$("$BIN" --test-import "$T/karte" "$T/ziel2" "")
[[ "$L3" == *"✅"* && "$L3" != *"📍"* ]] || fail "Import ohne Track"
echo "✅ Import ohne Track unverändert"
echo "Alle GPS-Tests bestanden."
