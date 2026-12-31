set -u
sudo xcode-select -s /Applications/Xcode_26.3.app/Contents/Developer
mkdir -p out/log /tmp/shots; rm -f /tmp/shots/*
python3 harness.py 8799 > out/log/harness.txt 2>&1 &
which xcodegen || brew install xcodegen >/dev/null 2>&1
APP=$(find out/app -maxdepth 3 -name "*.app" | head -1)
UD=$(xcrun simctl list devices available -j | python3 -c "
import json,re,sys
d=json.load(sys.stdin)['devices']; r=sorted((k for k in d if re.search(r'\.iOS-(\d+-\d+)$',k) and any('iPhone' in x['name'] for x in d[k])),key=lambda k:[int(p) for p in k.split('iOS-')[1].split('-')])[-1]
print([x for x in d[r] if 'iPhone' in x['name']][0]['udid']); print(r,file=sys.stderr)") || exit 9
xcrun simctl boot $UD; xcrun simctl bootstatus $UD -b >/dev/null
xcrun simctl install $UD "$APP"
python3 - <<'E'
import struct,zlib
w,h=600,400
raw=b''.join(b'\0'+bytes([200,(y//2)%255,80])*w for y in range(h))
c=lambda t,d:struct.pack('>I',len(d))+t+d+struct.pack('>I',zlib.crc32(t+d))
open('/tmp/pic.png','wb').write(b'\x89PNG\r\n\x1a\n'+c(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+c(b'IDAT',zlib.compress(raw))+c(b'IEND',b''))
E
xcrun simctl addmedia $UD /tmp/pic.png
(cd uitest && xcodegen generate && xcodebuild test -project Probe.xcodeproj -scheme UITests -destination "id=$UD" > ../out/log/xcodebuild.txt 2>&1); echo "test exit $?" | tee out/log/result.txt
cp /tmp/shots/* out/log/; cp log.txt out/log/requests.txt
cp ~/Library/Logs/DiagnosticReports/tiebalite* out/log/ 2>/dev/null
grep -E "error:|Test Case|PROBE" out/log/xcodebuild.txt | tail -80
exit 0
