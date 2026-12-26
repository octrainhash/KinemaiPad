#!/bin/bash
# Builds Kinema for the simulator and runs its self-test with generated videos only.
set -uo pipefail
OUT=$1; ROOT=$(cd "$(dirname "$0")/.." && pwd); W=$(mktemp -d)
cd "$ROOT"
bash scripts/build.sh iphonesimulator || exit 1
APP="$ROOT/build/dd/Build/Products/Release-iphonesimulator/Kinema.app"
brew install ffmpeg aria2 >/dev/null 2>&1
curl -fsSL -o "$W/ts" https://github.com/YouROK/TorrServer/releases/download/MatriX.153/TorrServer-darwin-arm64
echo "3ed6fa2e8044f136f1f65e86180ba0d8da7edeab3d4fcdff3b6509759f097d27  $W/ts" | shasum -a 256 -c - || exit 1
chmod +x "$W/ts"; cd "$W"
python3 - <<'P' > s.srt
for i in range(29):
    print(f"{i+1}\n00:{(i*3+1)//60:02d}:{(i*3+1)%60:02d},000 --> 00:{(i*3+3)//60:02d}:{(i*3+3)%60:02d},900\nSubtitles stay sharp and still\n")
P
V="testsrc2=s=1920x1080:r=24000/1001,scroll=h=0.004"
ffmpeg -v error -y -f lavfi -i "$V" -f lavfi -i "sine=440" -i s.srt -t 90 -map 0 -map 1 -map 2 -c:v libx264 -preset ultrafast -crf 26 -c:a aac -c:s srt Sample.2008.mkv
ffmpeg -v error -y -f lavfi -i "testsrc2=s=1280x720:r=24" -f lavfi -i "sine=330" -t 30 -pix_fmt yuv420p10le -c:v libx265 -preset ultrafast -x265-params "log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc" -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -c:a aac HDR.mkv
mkdir t; ffmpeg -v error -y -f lavfi -i "testsrc2=s=1280x720:r=24" -f lavfi -i "sine=550" -t 90 -c:v libx264 -preset ultrafast -b:v 4M -c:a aac t/Kinema.Test.2024.mkv
ls -l "$W" t
python3 "$ROOT/test/seed.py" t/Kinema.Test.2024.mkv test.torrent > seed.log 2>&1 &
mkdir db; ./ts -p 8095 --ip 127.0.0.1 -d db > ts.log 2>&1 &
sleep 4; cat seed.log
ID=$(xcrun simctl list devices available | grep -E 'iPad (Pro|Air)' | head -1 | grep -oE '[0-9A-F-]{36}')
xcrun simctl list devices available | grep iPad | head -3
xcrun simctl boot "$ID"; xcrun simctl bootstatus "$ID" -b >/dev/null
xcrun simctl install "$ID" "$APP" || exit 1
DATA=$(xcrun simctl get_app_container "$ID" com.kinema.ipad data)/Documents; mkdir -p "$DATA"
cp Sample.2008.mkv HDR.mkv test.torrent "$DATA/"
# First, just the engine's restart, with its own log
SIMCTL_CHILD_KINEMA_TEST=engine xcrun simctl launch "$ID" com.kinema.ipad; sleep 25
echo "---- ENGINE"; cat "$DATA/report.txt"
xcrun simctl spawn "$ID" log show --last 1m --style compact --predicate 'process == "Kinema"' 2>/dev/null | grep -iE "panic|fatal|goroutine|GoLog|GoStd|\.go:|abort|assert" | cut -c1-330 | head -70
find "$DATA/.." -name 'torrserver.log' -exec tail -40 {} \;
ls -t ~/Library/Logs/DiagnosticReports/ | head -5
xcrun simctl terminate "$ID" com.kinema.ipad 2>/dev/null; rm -f "$DATA/report.txt"
PID=$(SIMCTL_CHILD_KINEMA_TEST=1 xcrun simctl launch --stdout="$OUT/app.log" --stderr="$OUT/app-err.log" "$ID" com.kinema.ipad | awk '{print $2}'); echo "pid $PID"
N=0; for i in $(seq 1 3000); do
  if [ -f "$DATA/report.txt" ]; then
    C=$(grep -c '^SHOT' "$DATA/report.txt")
    if [ "$C" -gt "$N" ]; then N=$((N+1)); L=$(grep '^SHOT' "$DATA/report.txt" | sed -n "${N}p" | cut -c6- | tr ' /' '__')
      xcrun simctl io "$ID" screenshot --type=png "$W/s.png" >/dev/null 2>&1; sips -Z 1300 -s format jpeg "$W/s.png" --out "$OUT/$(printf %02d $N)_$L.jpg" >/dev/null; touch "$DATA/shot$N"; fi
    grep -q '^DONE' "$DATA/report.txt" && break
  fi
  kill -0 "$PID" 2>/dev/null || { echo "App stopped running"; xcrun simctl spawn "$ID" log show --last 1m --style compact 2>/dev/null | grep -iE "com.kinema.ipad.*(exit|signal|terminat|crash)|(exited|signal|SIG).*Kinema" | tail -15 | cut -c1-400; sleep 20; break; }
  sleep 0.3
done
echo ---- REPORT; cat "$DATA/report.txt" | tee "$OUT/report.txt"
cp "$ROOT"/build/log.txt /dev/null; tail -30 ts.log > "$OUT/pc-server.log"
for c in ~/Library/Logs/DiagnosticReports/Kinema*; do [ -f "$c" ] && head -c 60000 "$c" > "$OUT/crash.ips"; done
tail -c 9000 "$OUT/app-err.log"
