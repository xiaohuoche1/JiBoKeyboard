#!/bin/sh
# 季伯键盘 · 注入名单后台重扫（0.3.46）
#
# ★ 0.3.46 起这份扫描只当「补充」，不再是唯一通道。
#   真机日志铁证：安装日志里长期是「现有名单只有 20 条，不覆盖备份」，
#   说明扫描一直在失败，名单卡在 20 条硬编码 App 上 —— 这就是
#   「有的 App 不显示工具条」的根因。
#   现在 JiBoKeyboard.plist 主通道改成 Filter/Classes = UIApplication
#   （ElleKit 支持按进程内类过滤，凡是 GUI App 必有 UIApplication），
#   扫描结果只写进 .manual 旁路文件备份，写不进去也不影响全局生效。
#
#   1) 备份现有名单（健康才备份）
#   2) 扫本机所有 App（自装 App + /Applications + /System/Applications）
#   3) 结果写 .manual，不是覆盖主 plist
#   4) 给存量 prefs.json 补 __v、清理旧无版本副本
TIDIR="${TIDIR:-/usr/lib/TweakInject}"
DLDIR="${DLDIR:-/Library/MobileSubstrate/DynamicLibraries}"
LOG="${LOG:-/var/mobile/Library/JiBoKeyboard/install.log}"

# ---------------------------------------------------------------
PLIST="$TIDIR/JiBoKeyboard.plist"
BACKUP="$TIDIR/JiBoKeyboard.plist.bak"
MANUAL="$TIDIR/JiBoKeyboard.manual"     # 扫描结果旁路保存，不覆盖主 plist
if [ -f "$PLIST" ]; then
    # 先判断现有名单是否健康（条数 ≥ 30 才算可信）
    OLDCNT=$(grep -c "<string>" "$PLIST" 2>/dev/null | tr -d ' ')
    [ -z "$OLDCNT" ] && OLDCNT=0
    if [ "$OLDCNT" -ge 30 ]; then
        cp -f "$PLIST" "$BACKUP" 2>/dev/null
        echo "[$(date '+%m-%d %H:%M:%S')] 备份现有健康名单（$OLDCNT 条）" >> "$LOG"
    else
        echo "[$(date '+%m-%d %H:%M:%S')] 现有名单只有 $OLDCNT 条，不覆盖备份" >> "$LOG"
    fi
fi

# ---------------------------------------------------------------
# ★ 扫描全部 App，重建注入名单
# ---------------------------------------------------------------
gen_bundles() {
    APPBASE=/var/containers/Bundle/Application
    [ -d "$APPBASE" ] || APPBASE=/private/var/containers/Bundle/Application
    [ -d "$APPBASE" ] || return 1

    TMPL="$TIDIR/.jibokb_list.tmp"
    : > "$TMPL"

    # ---- 兜底：这些永远保留 ----
    # com.apple.UIKit 放首位：Substrate/ElleKit 支持按框架 bundle id 匹配，
    # 匹配得上就等于「全 App 注入」，这是扫描失败时最后一道保险。
    cat >> "$TMPL" <<'EOF'
com.apple.UIKit
com.apple.mobilenotes
com.apple.MobileSMS
com.apple.mobilesafari
com.apple.mobilemail
com.apple.MobileAddressBook
com.apple.mobilecal
com.apple.reminders
com.apple.DocumentsApp
com.apple.Maps
com.apple.iBooks
com.apple.mobiletimer
com.apple.mobilephone
com.apple.facetime
com.apple.mobilegarageband
com.apple.Music
com.apple.shortcuts
com.apple.tips
com.apple.weather
com.apple.translate
EOF

    # ---- 真扫：<UUID>/<AppName>.app/Info.plist ----
    # ★ 0.3.16 的 bug 就在这里少写了一层：只找 <UUID>/Info.plist（不存在）
    # ★ 0.3.19：先走「一次 grep 扫全部 Info.plist」的快路径。
    #   原来每装一次就 fork 223 次 plutil，真机上 dpkg 会卡在 Setting up 好几分钟。
    for SYSBASE in /Applications /System/Applications; do
        [ -d "$SYSBASE" ] || continue
        find "$SYSBASE" -maxdepth 3 -name Info.plist -print0 2>/dev/null \
            | xargs -0 grep -h -A1 '<key>CFBundleIdentifier</key>' 2>/dev/null \
            | grep -o '<string>[^<]*</string>' 2>/dev/null \
            | sed -e 's|<string>||' -e 's|</string>||' >> "$TMPL"
    done

    find "$APPBASE" -maxdepth 3 -name Info.plist -print0 2>/dev/null \
        | xargs -0 grep -h -A1 '<key>CFBundleIdentifier</key>' 2>/dev/null \
        | grep -o '<string>[^<]*</string>' 2>/dev/null \
        | sed -e 's|<string>||' -e 's|</string>||' >> "$TMPL"

    FAST=$(wc -l < "$TMPL" 2>/dev/null | tr -d ' ')
    [ -z "$FAST" ] && FAST=0
    if [ "$FAST" -lt 40 ]; then
        # 快路径没抓到（Info.plist 是二进制格式）才退回逐个解析
        for INFO in "$APPBASE"/*/*.app/Info.plist; do
            [ -f "$INFO" ] || continue
            BID=$(plutil -extract CFBundleIdentifier raw -o - "$INFO" 2>/dev/null)
            if [ -z "$BID" ] && command -v python3 >/dev/null 2>&1; then
                BID=$(python3 -c '
import plistlib,sys
try:
    d=plistlib.load(open(sys.argv[1],"rb"))
    print(d.get("CFBundleIdentifier",""))
except Exception:
    pass
' "$INFO" 2>/dev/null)
            fi
            [ -z "$BID" ] && continue
            echo "$BID" >> "$TMPL"
        done
    fi

    # 统一过滤设置 App / SpringBoard / 占位包
    awk 'NF && !seen[$0]++' "$TMPL" \
        | grep -v -e '^com\.apple\.Preferences$' -e '^com\.apple\.springboard$' \
                  -e 'Placeholder' -e 'placeholder' > "$TMPL.impure" 2>/dev/null
    mv -f "$TMPL.impure" "$TMPL" 2>/dev/null

    # 去重（保序）
    awk 'NF && !seen[$0]++' "$TMPL" > "$TMPL.uniq" 2>/dev/null
    CNT=$(wc -l < "$TMPL.uniq" 2>/dev/null | tr -d ' ')
    [ -z "$CNT" ] && CNT=0

    # ★ 0.3.46：扫描少于 30 个不再动主 plist —— 主通道是靠 Classes=UIApplication，
    #   扫描只是补充。写日志记录一下就够了。
    if [ "$CNT" -lt 30 ]; then
        echo "[$(date '+%m-%d %H:%M:%S')] 扫描只得到 $CNT 个（补充名单，主通道 Classes 已覆盖全 App）" >> "$LOG"
        rm -f "$TMPL" "$TMPL.uniq"
        return 1
    fi

    # ★ 0.3.46：结果写 .manual 旁路文件，绝不覆盖主 plist。
    #   主 plist 是 Classes=UIApplication 的全局通道，被扫描结果覆盖就等于退回老的 20 条名单。
    {
        echo "# 季伯键盘扫描补充名单（仅供排查，不参与注入）"
        echo "# generated $(date '+%Y-%m-%d %H:%M:%S') count=$CNT"
        cat "$TMPL.uniq"
    } > "$MANUAL" 2>/dev/null

    echo "[$(date '+%m-%d %H:%M:%S')] 扫描补充名单已写入：$CNT 个 bundle -> $MANUAL" >> "$LOG"
    # 验证微信/豆包在不在
    for k in com.tencent.xin com.bot.doubao; do
        if grep -q "$k" "$TMPL.uniq"; then
            echo "    ✓ $k 已覆盖" >> "$LOG"
        else
            echo "    ✗ $k 缺失" >> "$LOG"
        fi
    done
    rm -f "$TMPL" "$TMPL.uniq"
    return 0
}

# ★ 0.3.26：安装卡在 95% 的那个阶段就是这里在扫全部 App。
#   现在加一层缓存：上次扫完记下「App 个数」，本次个数没变且主 plist 还是
#   Classes 全局通道（0.3.46 起的主通道）就直接跳过扫描。
T0=$(date +%s)
APPBASE=$(ls -d /var/containers/Bundle/Application /private/var/containers/Bundle/Application 2>/dev/null | head -1)
APPCNT=$(ls -1 "$APPBASE" 2>/dev/null | wc -l | tr -d ' ')
[ -z "$APPCNT" ] && APPCNT=0
APPCNT_CACHE="$TIDIR/.jibokb_appcount"
LAST_APPCNT=$(cat "$APPCNT_CACHE" 2>/dev/null | tr -d ' ')
# ★ 0.3.46：健康判据改成「主 plist 里有没有 UIApplication」，
#   因为主通道现在是 Classes，老代码数 <string> 条数会永远判定不健康→每次都扫。
HASGLOBAL=$(grep -c "UIApplication" "$TIDIR/JiBoKeyboard.plist" 2>/dev/null | tr -d ' ')
[ -z "$HASGLOBAL" ] && HASGLOBAL=0
if [ "$APPCNT" != "0" ] && [ "$APPCNT" = "$LAST_APPCNT" ] && [ "$HASGLOBAL" -ge 1 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')] 跳过扫描：App 数未变（$APPCNT），主通道 Classes 已生效" >> "$LOG"
else
    gen_bundles
    [ "$APPCNT" != "0" ] && echo "$APPCNT" > "$APPCNT_CACHE" 2>/dev/null
fi
echo "[$(date '+%m-%d %H:%M:%S')] 安装脚本耗时 $(( $(date +%s) - T0 ))s" >> "$LOG"
# ---------------------------------------------------------------
if [ -f "$LOGDIR/prefs.json" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$LOGDIR/prefs.json" >> "$LOG" 2>&1 <<'PYEOF'
import sys, plistlib, os
p = sys.argv[1]
try:
    with open(p, "rb") as f:
        d = plistlib.load(f)
    if isinstance(d, dict) and "__v" not in d:
        d["__v"] = 1
        tmp = p + ".tmp"
        with open(tmp, "wb") as f:
            plistlib.dump(d, f)
        os.replace(tmp, p)
        print("[prefs] 已补 __v=1 ->", p)
    else:
        print("[prefs] 已有 __v=", d.get("__v"), "->", p)
except Exception as e:
    print("[prefs] 处理失败:", e)
PYEOF
fi

# ---------------------------------------------------------------
# 清理所有 App 容器里的旧 prefs.json（带 __v 的保留）
# 0.3.15 留下的无版本副本会干扰选举，启动时由小助手统一重灌
# ---------------------------------------------------------------
find /var/mobile/Containers/Data/Application/*/Documents/JiBoKeyboard -name "prefs.json" \
    -size -1k 2>/dev/null | while read f; do
    if ! grep -q "__v" "$f" 2>/dev/null; then
        mv -f "$f" "$f.old" 2>/dev/null
        echo "[clean] 旧无版本副本已改名为 .old: $f" >> "$LOG"
    fi
done

exit 0
