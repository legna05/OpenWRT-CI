#!/bin/sh
# SBE1V1K 无线开机就绪（保留用户配置版）
#
# 这台机器的硬伤：
#   三颗 QCN9274 是三个独立 PCIe 设备，ath12k 异步 probe，每次开机
#   radio0/1/2 各自对应哪个频段都可能不同。而 /etc/config/wireless 里的
#   option radio 'N' 是硬编码序号。沿用旧配置时会把 2.4G 的信道设到 6G 的
#   radio 上，hostapd 报 Failed to set beacon parameters，AP 起不来；而且
#   失败后 phy 会卡在半初始化状态，wifi up / down+up 都救不回来，
#   必须重新探测。
#
# 因此本脚本每次开机做两件事：
#   1) 用 wifi config 探测出【本次开机真实的 band ↔ radio 映射】
#   2) 把用户配置原样恢复，只把 option radio 改成探测到的正确序号
#
# 用户改过的任何东西（SSID/密码/信道/带宽/隐藏/访客网络/mesh/限速…）
# 全部原样保留，不重建配置。
#
# 例外：首次开机（无标记文件）时，会把无线设成一组验证过的默认值
# （5G 固定 80MHz，因为 160MHz 会触发 DFS-CAC，ath12k 上 CAC 不会结束）。
# 设置好后写一个标记文件，此后永不再覆盖用户设置。
#
# MLO：三颗 QCN9274 在同一个 wiphy 里，默认把已启用的 radio 聚合成一个
# AP MLD（2.4G + 5G + 6G）。首次开机建一个 MLO SSID；已有配置升级时
# 只补一个 <原 SSID>-MLO，不动用户原有 AP。详见 MLO.md。

dns_rebind_domain() {
    echo "dns_rebind_domain"
    # 将 cn.ntp.org.cn 加入白名单
    uci add_list dhcp.@dnsmasq[0].rebind_domain='cn.ntp.org.cn'
    # 提交并重启 dnsmasq 使配置生效
    uci commit dhcp
    /etc/init.d/dnsmasq restart
}
dns_rebind_domain

TAG="sbe-wifi"
LOG() { logger -t "$TAG" "$*"; }

MARK=/etc/sbe-wifi-initialized
COUNTRY="US"
USERCFG=/tmp/sbe-wifi-user.conf
MAPFILE=/tmp/sbe-wifi-map.$$

# MLO 默认 SSID/密码；CI 的 Settings.sh 会用 WRT_SSID/WRT_WORD 覆盖这两行。
MLO_SSID='OWRT'
MLO_KEY='12345678'
MLO_ENC='psk2'

radios() {
        uci show wireless 2>/dev/null | sed -n 's/^wireless\.\(radio[0-9]*\)=wifi-device/\1/p'
}
ifaces() {
        uci show wireless 2>/dev/null | sed -n 's/^wireless\.\([^.]*\)=wifi-iface$/\1/p'
}
iface_devs() {
        uci -q get "wireless.$1.device"
}
# AP 接口（mode=ap，且至少一个 device 没被禁用）。MLO 的 device 是空格分隔的列表。
iface_is_ap() {
        case "$(uci -q get wireless.$1.mode)" in
                ap|'') ;;
                *) return 1 ;;
        esac
        [ "$(uci -q get wireless.$1.disabled)" = "1" ] && return 1
        for d in $(iface_devs "$1"); do
                [ "$(uci -q get wireless.$d.disabled)" = "1" ] || return 0
        done
        return 1
}
enabled_radios() {
        for r in $(radios); do
                [ "$(uci -q get wireless.$r.disabled)" = "1" ] && continue
                [ -z "$(uci -q get wireless.$r.band)" ] && continue
                printf '%s ' "$r"
        done
}
mlo_ap_iface() {
        for i in $(ifaces); do
                [ "$(uci -q get wireless.$i.mlo)" = "1" ] || continue
                case "$(uci -q get wireless.$i.mode)" in
                        ap|'') ;;
                        *) continue ;;
                esac
                echo "$i"
                return 0
        done
        return 1
}
# 把所有已启用 radio 聚合成一个 AP MLD。少于两个 radio 时不建。
create_mlo() {
        ssid="$1"; key="$2"; enc="$3"; net="${4:-lan}"
        devs=$(enabled_radios); devs=${devs% }
        count=$(echo $devs | wc -w)
        if [ "$count" -lt 2 ]; then
                LOG "skip MLO: only $count enabled radio(s)"
                return 1
        fi
        if [ -n "$(uci -q get wireless.mlo)" ]; then
                LOG "skip MLO: wireless.mlo already exists"
                return 1
        fi
        uci set wireless.mlo=wifi-iface
        uci set wireless.mlo.device="$devs"
        uci set wireless.mlo.mlo='1'
        uci set wireless.mlo.network="$net"
        uci set wireless.mlo.mode='ap'
        uci set wireless.mlo.ssid="$ssid"
        uci set wireless.mlo.encryption="$enc"
        [ -n "$key" ] && uci set wireless.mlo.key="$key"
        uci set wireless.mlo.disabled='0'
        LOG "MLO AP '$ssid' links: $devs"
        return 0
}
# 首次开机时去掉 wifi config 自动生成的每 radio 一个的开放 AP，
# 只删 SSID=ImmortalWrt/OWRT-radioN 且没有密码的那种，避免误删用户配置。
remove_auto_aps() {
        for i in $(ifaces); do
                [ "$(uci -q get wireless.$i.mode)" = "ap" ] || continue
                case "$i" in
                        default_radio*) ;;
                        *)
                                case "$(uci -q get wireless.$i.ssid)" in
                                        ImmortalWrt|OWRT-radio*) ;;
                                        *) continue ;;
                                esac
                                ;;
                esac
                [ -z "$(uci -q get wireless.$i.key)" ] || continue
                uci -q delete "wireless.$i" && LOG "removed auto AP $i"
        done
}
mlo_mark_set() {
        [ -n "$(uci -q get system.@imm_init[0])" ] || uci -q add system imm_init >/dev/null
        uci -q set system.@imm_init[0].sbe1v1k_mlo='1'
        uci -q commit system
}

# ---------- 0. 等 phy ----------
n=0
while [ $n -lt 120 ]; do
        [ -n "$(ls /sys/class/ieee80211/ 2>/dev/null)" ] && break
        sleep 1; n=$((n+1))
done
if [ -z "$(ls /sys/class/ieee80211/ 2>/dev/null)" ]; then
        LOG "no phy after 120s, give up"
        exit 0
fi
sleep 8
LOG "phy ready: $(ls /sys/class/ieee80211/ | tr '\n' ' ')"

# ---------- 1. 用户关掉无线就不要动它 ----------
# 只要用户关掉了全部 radio 或全部 AP 接口，本脚本立刻退出，
# 绝不"帮"用户把无线打开（重启后应保持关闭状态）。
ENABLED_RADIO=0
for r in $(radios); do
        [ "$(uci -q get wireless.$r.disabled)" = "1" ] || ENABLED_RADIO=1
done
ENABLED_IFACE=0
for i in $(ifaces); do
        iface_is_ap "$i" || continue
        ENABLED_IFACE=1
done
if [ $ENABLED_RADIO -eq 0 ]; then
        LOG "wireless disabled by user (radio=0 iface=$ENABLED_IFACE), leave as-is"
        exit 0
fi
# 配置还没生成时（全新安装）继续往下走，让 wifi config 生成后再建 MLO；
# 配置文件存在但 AP 全被禁用时，尊重用户选择，直接退出。
if [ $ENABLED_IFACE -eq 0 ] && [ -s /etc/config/wireless ]; then
        LOG "wireless disabled by user (radio=$ENABLED_RADIO iface=0), leave as-is"
        exit 0
fi

# ---------- 2. 备份用户配置，再重新探测拿映射 ----------
[ -f /etc/config/wireless ] && cp -f /etc/config/wireless "$USERCFG"

iw reg set "$COUNTRY" 2>/dev/null
sleep 1
rm -f /etc/config/wireless /tmp/.uci/wireless
wifi config >/dev/null 2>&1
sleep 2

: > "$MAPFILE"
for r in $(radios); do
        b=$(uci -q get wireless.$r.band)
        idx=$(uci -q get wireless.$r.radio)
        phy=$(uci -q get wireless.$r.phy)
        [ -n "$b" ] && echo "$b|$idx|$phy" >> "$MAPFILE"
done
LOG "detected: $(tr '\n' ' ' < "$MAPFILE")"

if [ ! -s "$MAPFILE" ]; then
        LOG "detection failed, restoring user config untouched"
        [ -f "$USERCFG" ] && cp -f "$USERCFG" /etc/config/wireless && rm -f /tmp/.uci/wireless
        rm -f "$MAPFILE"
        exit 0
fi

# ---------- 3. 恢复用户配置 ----------
if [ -f "$USERCFG" ]; then
        cp -f "$USERCFG" /etc/config/wireless
        rm -f /tmp/.uci/wireless
else
        # 没有旧配置（首次开机）：保留刚探测出的这份
        LOG "no previous config, using detected one"
fi

FIRSTBOOT=0
[ -f "$MARK" ] || FIRSTBOOT=1

# ---------- 4. 只修 option radio（首次开机额外套默认值） ----------
for r in $(radios); do
        b=$(uci -q get wireless.$r.band)
        [ -z "$b" ] && continue

        line=$(grep "^$b|" "$MAPFILE" 2>/dev/null | head -1)
        idx=$(echo "$line" | cut -d'|' -f2)
        phy=$(echo "$line" | cut -d'|' -f3)

        if [ -z "$idx" ]; then
                # 本次开机探测不到这个频段（例如 country=CN 时没有 6G）
                uci set wireless.$r.disabled='1'
                LOG "  $r band=$b not detected -> disabled"
                continue
        fi

        cur=$(uci -q get wireless.$r.radio)
        [ "$cur" != "$idx" ] && uci set wireless.$r.radio="$idx"
        [ -n "$phy" ] && uci set wireless.$r.phy="$phy"
        uci set wireless.$r.noscan='1'
        [ -z "$(uci -q get wireless.$r.country)" ] && uci set wireless.$r.country="$COUNTRY"

        if [ $FIRSTBOOT = 1 ]; then
                case "$b" in
                        6g) uci set wireless.$r.channel='37'; uci set wireless.$r.htmode='EHT160' ;;
                        5g) uci set wireless.$r.channel='36'; uci set wireless.$r.htmode='EHT80' ;;
                        *)  uci set wireless.$r.channel='1';  uci set wireless.$r.htmode='EHT20' ;;
                esac
        fi

        LOG "  $r band=$b radio=$idx phy=${phy:-?} ch=$(uci -q get wireless.$r.channel) ht=$(uci -q get wireless.$r.htmode) keep=$((1-FIRSTBOOT))"
done

# 首次开机：优先把所有已启用 radio 聚合成一个 MLO AP。
# 少于两个 radio 时才退回“每 radio 一个 AP”的旧默认值。
if [ $FIRSTBOOT = 1 ]; then
        remove_auto_aps
        if ! create_mlo "$MLO_SSID" "$MLO_KEY" "$MLO_ENC" "lan"; then
                for r in $(radios); do
                        [ "$(uci -q get wireless.$r.disabled)" = "1" ] && continue
                        found=0
                        for i in $(ifaces); do
                                case " $(iface_devs "$i") " in
                                        *" $r "*) found=1 ;;
                                esac
                        done
                        if [ $found = 0 ]; then
                                uci set wireless.default_$r=wifi-iface
                                uci set wireless.default_$r.device="$r"
                                uci set wireless.default_$r.network='lan'
                                uci set wireless.default_$r.mode='ap'
                                uci set wireless.default_$r.ssid="OWRT-$r"
                        fi
                done
        fi
        touch "$MARK"
        LOG "first boot defaults applied, marker written"
fi

# 已有配置升级：只补一个 MLO SSID（<原 SSID>-MLO），不动用户原有 AP。
# 用 system 里的标记保证只做一次；用户以后删掉 MLO 也不会被反复加回来。
if [ $FIRSTBOOT = 0 ] && [ "$(uci -q get system.@imm_init[0].sbe1v1k_mlo)" != "1" ]; then
        if [ -z "$(mlo_ap_iface)" ]; then
                tmpl=""
                for i in $(ifaces); do
                        iface_is_ap "$i" && { tmpl="$i"; break; }
                done
                if [ -n "$tmpl" ]; then
                        ssid="$(uci -q get wireless.$tmpl.ssid)-MLO"
                        enc="$(uci -q get wireless.$tmpl.encryption)"
                        key="$(uci -q get wireless.$tmpl.key)"
                        net="$(uci -q get wireless.$tmpl.network)"
                        [ -n "$net" ] || net=lan
                        [ "$enc" = "none" ] && key=""
                        create_mlo "$ssid" "$key" "$enc" "$net"
                else
                        create_mlo "$MLO_SSID" "$MLO_KEY" "$MLO_ENC" "lan"
                fi
        fi
        [ -n "$(mlo_ap_iface)" ] && mlo_mark_set
fi

if [ $FIRSTBOOT = 1 ] && [ -n "$(mlo_ap_iface)" ]; then
        mlo_mark_set
fi

uci commit wireless
rm -f "$MAPFILE"

# ---------- 5. 启动 + 校验 ----------
wifi down >/dev/null 2>&1
sleep 3
wifi up >/dev/null 2>&1

check() {
        # 按 link 统计：MLO 一个 iface 对应多个 radio/link。
        want=0
        for i in $(ifaces); do
                iface_is_ap "$i" || continue
                for d in $(iface_devs "$i"); do
                        [ "$(uci -q get wireless.$d.disabled)" = "1" ] && continue
                        [ -z "$(uci -q get wireless.$d.band)" ] && continue
                        want=$((want + 1))
                done
        done
        up=0
        for n in $(ls /sys/class/net/ 2>/dev/null | grep -E '^ap[0-9]+$'); do
                [ "$(cat /sys/class/net/$n/operstate 2>/dev/null)" = "up" ] && up=$((up + 1))
        done
        echo $((want - up))
}

sleep 30

k=0
waited=0
while [ $k -lt 9 ]; do
        bad=$(check)
        if [ "$bad" -le 0 ]; then
                LOG "all AP up after ${waited}s: $(ls /sys/class/net/ | grep -E '^ap[0-9]+$' | tr '\n' ' ')"
                exit 0
        fi
        sleep 10
        k=$((k + 1))
        waited=$((waited + 10))
        LOG "  round $k/9 done, waited ${waited}s, still $bad AP down"
done
LOG "  timeout: waited ${waited}s, $bad AP still down"

retry=1
while [ $retry -le 2 ]; do
        LOG "retry $retry: $bad interface(s) short, restarting wifi"
        wifi down >/dev/null 2>&1
        sleep 4
        wifi up >/dev/null 2>&1
        sleep 25
        bad=$(check)
        if [ "$bad" -le 0 ]; then
                LOG "recovered on retry $retry"
                exit 0
        fi
        retry=$((retry + 1))
done

LOG "finished with $bad interface(s) still down"
