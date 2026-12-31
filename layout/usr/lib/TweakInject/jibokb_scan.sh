#!/bin/sh
# 季伯键盘 · 注入名单后台重扫（0.3.41）
# 以前这段直接在 postinst 里跑，dpkg 会卡在「Setting up …」好几分钟。
# 现在 postinst 只 fork 一下立刻返回，扫描在本脚本里慢慢做完：
#   1) 备份现有名单（健康才备份）
#   2) 扫本机所有 App（自装 App + /Applications + /System/Applications）
#   3) 重写 Filter/Bundles，失败立刻还原备份
#   4) 给存量 prefs.json 补 __v、清理旧无版本副本
TIDIR="${TIDIR:-/usr/lib/TweakInject}"
DLDIR="${DLDIR:-/Library/MobileSubstrate/DynamicLibraries}"
LOG="${LOG:-/var/mobile/Library/JiBoKeyboard/install.log}"

# 备份一份当前生效的名单，扫描失败时立刻还原，绝不留下坏名单
# ---------------------------------------------------------------
PLIST="$TIDIR/JiBoKeyboard.plist"
BACKUP="$TIDIR/JiBoKeyboard.plist.bak"
# ★ 每次安装都刷新备份：只存「本次安装前的名单」。
#   之前写成 `[ ! -f "$BACKUP" ]`，导致第二次升级时还原到很久以前那份，
#   把中间修好的名单又覆盖回去。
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

    # ★ 关键保险：扫出来的少于 30 个说明扫描失效，
    #   立刻还原备份，绝不让「只有系统 App」的坏名单生效。
    if [ "$CNT" -lt 30 ]; then
        echo "[$(date '+%m-%d %H:%M:%S')] 扫描只得到 $CNT 个，判定失效 → 还原原名单" >> "$LOG"
        [ -f "$BACKUP" ] && cp -f "$BACKUP" "$PLIST" 2>/dev/null
        rm -f "$TMPL" "$TMPL.uniq"
        return 1
    fi

    {
        echo '<?xml version="1.0" encoding="UTF-8"?>'
        echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
        echo '<plist version="1.0">'
        echo '<dict>'
        echo '    <key>Filter</key>'
        echo '    <dict>'
        echo '        <key>Bundles</key>'
        echo '        <array>'
        sed 's/.*/            <string>&<\/string>/' "$TMPL.uniq"
        echo '        </array>'
        echo '    </dict>'
        echo '</dict>'
        echo '</plist>'
    } > "$PLIST.new" 2>/dev/null

    if [ -s "$PLIST.new" ]; then
        mv -f "$PLIST.new" "$PLIST"
        chmod 0644 "$PLIST" 2>/dev/null
        echo "[$(date '+%m-%d %H:%M:%S')] 注入名单重建成功：$CNT 个 bundle -> $PLIST" >> "$LOG"
        # ★ 0.3.22：两个加载器目录都放同一份名单，谁先扫到都是用 214 条这版
        [ -f "$DLDIR/JiBoKeyboard.plist" ] && cp -f "$PLIST" "$DLDIR/JiBoKeyboard.plist" 2>/dev/null
        # 验证微信/豆包在不在
        for k in com.tencent.xin com.bot.doubao; do
            if grep -q "$k" "$TMPL.uniq"; then
                echo "    ✓ $k 已覆盖" >> "$LOG"
            else
                echo "    ✗ $k 缺失" >> "$LOG"
            fi
        done
    else
        rm -f "$PLIST.new"
        echo "[$(date '+%m-%d %H:%M:%S')] 写名单失败 → 还原备份" >> "$LOG"
        [ -f "$BACKUP" ] && cp -f "$BACKUP" "$PLIST" 2>/dev/null
    fi
    rm -f "$TMPL" "$TMPL.uniq"
    return 0
}

# ★ 0.3.26：安装卡在 95% 的那个阶段就是这里在扫全部 App。
#   现在加一层缓存：上次扫完记下「App 个数」，本次个数没变且现有名单健康
#   （≥30 条）就直接跳过扫描；装了新 App 再来一定会重扫。
T0=$(date +%s)
APPBASE=$(ls -d /var/containers/Bundle/Application /private/var/containers/Bundle/Application 2>/dev/null | head -1)
APPCNT=$(ls -1 "$APPBASE" 2>/dev/null | wc -l | tr -d ' ')
[ -z "$APPCNT" ] && APPCNT=0
APPCNT_CACHE="$TIDIR/.jibokb_appcount"
LAST_APPCNT=$(cat "$APPCNT_CACHE" 2>/dev/null | tr -d ' ')
NOWCNT=$(grep -c "<string>" "$TIDIR/JiBoKeyboard.plist" 2>/dev/null | tr -d ' ')
[ -z "$NOWCNT" ] && NOWCNT=0
if [ "$APPCNT" != "0" ] && [ "$APPCNT" = "$LAST_APPCNT" ] && [ "$NOWCNT" -ge 30 ]; then
    echo "[$(date '+%m-%d %H:%M:%S')] 跳过扫描：App 数未变（$APPCNT），沿用现有 $NOWCNT 条名单" >> "$LOG"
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
