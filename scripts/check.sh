#!/bin/zsh
# 一条命令验一遍：编译和测试（含断线、锁屏的长跑）→ 测试版走完自检 → 截图拼成一张 → 关掉测试版。
#   scripts/check.sh           全部
#   scripts/check.sh --tests   只编译和测试，不开窗口
# 通过的只写一行，不通过的写原因；结果在 build/check/（sheet.png 是拼图，*.log 是完整输出）。
# 编译和界面都在 mini 上跑，正式版不动。退出码：0 全过，1 有没过的，75 / 76 他在用电脑，界面这一步没做。
setopt no_nomatch pipe_fail
cd "${0:A:h}/.." || exit 1
KIT=$HOME/.claude/snippets APP=photobackup MINI=minim4
FAR="Library/Application Support/AIAppTest/$APP/home/selfcheck"
OUT=$PWD/build/check
# 自检会拍的图，少一张就算没过（加了新图要在这里加一个）
SHOTS=(1-initial 2-scanned 3-finished 3b-progress 3c-backup-and-import 3d-import-only 3e-unstable-cable
       3f-file-breaks-connection 4-videos 4b-library-videos 4c-phones 4d-phone-done 4e-duplicates
       4f-missing-file 4f-narrow 4g-usage 5-review)
failed=0
ok() { print "✓ $*" }
bad() { print "✗ $*"; failed=1 }
far() { ssh -T -o BatchMode=yes -o ConnectTimeout=6 $MINI "$@" </dev/null }

mkdir -p $OUT && rm -f $OUT/*(N.)

# 1. 编译和测试
if PATH=$KIT/rb:$PATH swift test >$OUT/test.log 2>&1; then
  ok "编译和测试：$(grep -oE 'Test run with [0-9]+ tests' $OUT/test.log | tail -1 | grep -oE '[0-9]+') 个全过"
else
  bad "编译或测试没过（全文 build/check/test.log）"
  grep -E 'error:|✘|recorded an issue' $OUT/test.log | sort -u | head -20
  [[ -s $OUT/test.log ]] && ! grep -qE 'error:|✘' $OUT/test.log && tail -5 $OUT/test.log
  exit 1
fi
[[ $1 == --tests ]] && exit 0

# 2. 测试版走一遍自检
if ! { $KIT/app-test.sh make $APP && $KIT/app-test.sh stop $APP && $KIT/app-test.sh data $APP } >$OUT/make.log 2>&1; then
  bad "测试版没打好（全文 build/check/make.log）"; tail -5 $OUT/make.log; exit 1
fi
trap '$KIT/app-test.sh stop $APP >/dev/null 2>&1' EXIT
home=$(far 'echo $HOME') || { bad "连不上 mini"; exit 1 }
far "mkdir -p '$FAR' && find '$FAR' -type f \\( -name '*.png' -o -name '*.txt' \\) -delete"
$KIT/app-test.sh run $APP -- -PPB_SNAPSHOT_DIR "$home/$FAR" >$OUT/run.log 2>&1; rc=$?
if (( rc == 75 || rc == 76 )); then print "– 他在用电脑，界面这一步没做"; exit $rc; fi
if (( rc )) && ! grep -q '窗口' $OUT/run.log; then bad "测试版没开起来"; tail -5 $OUT/run.log; exit 1; fi
# 自检做完会自己退出；在 mini 上等，只连一次，最多 3 分钟
far "for i in \$(seq 180); do [ -s '$FAR/5-review.png' ] && exit 0; sleep 1; done; exit 1" || bad "自检 3 分钟没走完"
rsync -a "$MINI:${FAR// /\\ }/" $OUT/ || bad "截图没拿回来"

# 3. 核对：事件检查、截图齐不齐
if [[ -s $OUT/0-phone-events.txt ]]; then
  if grep -q '^FAIL' $OUT/0-phone-events.txt; then bad "事件检查没过："; grep '^FAIL' $OUT/0-phone-events.txt
  else ok "事件检查（拔线、锁屏、换手机）：$(grep -c '^ok' $OUT/0-phone-events.txt) 条全过"; fi
else bad "没有事件检查结果"; fi
missing=(); for s in $SHOTS; do [[ -s $OUT/$s.png ]] || missing+=$s; done
(( $#missing )) && bad "少了截图：$missing" || ok "截图 $#SHOTS 张都有"

# 4. 拼成一张
if /usr/bin/env python3 -I - $OUT $SHOTS <<'PY'
import sys, os
from PIL import Image, ImageDraw
out, names = sys.argv[1], [n for n in sys.argv[2:] if os.path.exists(f"{sys.argv[1]}/{n}.png")]
W, H, COLS, BAR = 800, 640, 4, 30
rows = -(-len(names) // COLS)
sheet = Image.new("RGB", (W * COLS, (H + BAR) * rows), "white")
draw, blank = ImageDraw.Draw(sheet), []
for i, n in enumerate(names):
    im = Image.open(f"{out}/{n}.png").convert("RGB")
    if max(b - a for a, b in im.getextrema()) < 30: blank.append(n)
    im.thumbnail((W - 10, H - 10))
    x, y = i % COLS * W, i // COLS * (H + BAR)
    draw.text((x + 8, y + 6), n, fill="black", font_size=18)
    sheet.paste(im, (x + 5, y + BAR))
sheet.save(f"{out}/sheet.png")
if blank: print("空白的截图：" + " ".join(blank)); sys.exit(1)
PY
then ok "拼图：build/check/sheet.png"; else bad "拼图没做好或有空白截图"; fi
exit $failed
