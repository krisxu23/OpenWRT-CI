#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 VIKINGYFY

#移除luci-app-attendedsysupgrade
find ./feeds/luci/collections/ -type f -name "Makefile" -exec sed -i "/attendedsysupgrade/d" {} +
#修改默认主题
find ./feeds/luci/collections/ -type f -name "Makefile" -exec sed -i "s/luci-theme-bootstrap/luci-theme-$WRT_THEME/g" {} +
#修改immortalwrt.lan关联IP
find ./feeds/luci/modules/luci-mod-system/ -type f -name "flash.js" -exec sed -i "s/192\.168\.[0-9]*\.[0-9]*/$WRT_IP/g" {} +
#添加编译日期标识
find ./feeds/luci/modules/luci-mod-status/ -type f -name "10_system.js" -exec sed -i "s/(\(luciversion || ''\))/(\1) + (' \/ $WRT_MARK-$WRT_DATE')/g" {} +

#修改默认WIFI账号密码
WIFI_UC="./package/network/config/wifi-scripts/files/lib/wifi/mac80211.uc"
ROUTER_TOOL="./package/emortal/luci-app-router-tool/root/etc/config/router-tool"
for file in "$ROUTER_TOOL" "$WIFI_UC"; do
	[ -f "$file" ] && sed -i "s/ssid '.*'/ssid '$WRT_SSID'/g; s/key '.*'/key '$WRT_WORD'/g" "$file"
done

CFG_FILE="./package/base-files/files/bin/config_generate"
#修改默认IP地址
sed -i "s/192\.168\.[0-9]*\.[0-9]*/$WRT_IP/g" $CFG_FILE
#修改默认主机名
sed -i "s/hostname='.*'/hostname='$WRT_NAME'/g" $CFG_FILE

#配置文件修改
echo "CONFIG_PACKAGE_luci=y" >> ./.config
echo "CONFIG_LUCI_LANG_zh_Hans=y" >> ./.config
echo "CONFIG_PACKAGE_luci-theme-$WRT_THEME=y" >> ./.config
echo "CONFIG_PACKAGE_luci-app-$WRT_THEME=y" >> ./.config
echo "CONFIG_PACKAGE_luci-app-$WRT_THEME-config=y" >> ./.config

#引入私有扩展配置
if [ -f "$GITHUB_WORKSPACE/Config/PRIVATE.txt" ]; then
	echo "Applying private configurations from PRIVATE.txt..."
	cat $GITHUB_WORKSPACE/Config/PRIVATE.txt >> ./.config
fi

#手动调整的插件
if [ -n "$WRT_PACKAGE" ]; then
	echo -e "$WRT_PACKAGE" >> ./.config
fi

#高通平台调整
DTS_PATH="./target/linux/qualcommax/dts/"
if [[ "${WRT_TARGET^^}" == *"QUALCOMMAX"* ]]; then
	#无WIFI配置调整Q6大小
	if [[ "$WRT_WIFI" == "WIFI-NO" ]]; then
		find $DTS_PATH -type f ! -iname '*nowifi*' -exec sed -i 's/ipq\(6018\|8074\).dtsi/ipq\1-nowifi.dtsi/g' {} +
		echo "qualcommax set up nowifi successfully!"
	fi
fi

#USB随身WiFi稳定性与自动适配（禁用USB自动休眠、自动绑定USB上网口）
BASE_FILES_DIR="./package/base-files/files"
mkdir -p "$BASE_FILES_DIR/etc/modules.d" \
	"$BASE_FILES_DIR/etc/hotplug.d/usb" \
	"$BASE_FILES_DIR/etc/hotplug.d/net" \
	"$BASE_FILES_DIR/etc/uci-defaults"

cat <<'EOF' > "$BASE_FILES_DIR/etc/modules.d/99-usb-no-autosuspend"
usbcore autosuspend=-1
EOF

cat <<'EOF' > "$BASE_FILES_DIR/etc/hotplug.d/usb/10-usb-power-on"
#!/bin/sh
[ "$ACTION" = "add" ] || [ "$ACTION" = "bind" ] || exit 0
for p in /sys/bus/usb/devices/*/power/control; do
	[ -w "$p" ] && echo on > "$p" 2>/dev/null
done
EOF
chmod +x "$BASE_FILES_DIR/etc/hotplug.d/usb/10-usb-power-on"

cat <<'EOF' > "$BASE_FILES_DIR/etc/hotplug.d/net/99-usb-tether"
#!/bin/sh
[ "$ACTION" = "add" ] || exit 0
[ -n "$INTERFACE" ] || exit 0
[ -e "/sys/class/net/$INTERFACE/device" ] || exit 0

case "$INTERFACE" in
	wwan*) exit 0 ;;
esac

DEV_PATH=$(readlink -f "/sys/class/net/$INTERFACE/device" 2>/dev/null)
case "$DEV_PATH" in
	*usb*) ;;
	*) exit 0 ;;
esac

[ -e "/sys/class/net/$INTERFACE/bridge" ] && exit 0

# 若该网口已被手动配置或由 QModem 等拨号工具占用则跳过
if uci show network 2>/dev/null | grep -qE "\.(device|ifname)='$INTERFACE'$"; then
	[ "$(uci -q get network.usb_wan.device)" = "$INTERFACE" ] || exit 0
fi

CUR_DEV=$(uci -q get network.usb_wan.device)
if [ "$CUR_DEV" != "$INTERFACE" ]; then
	uci -q batch <<UCI
set network.usb_wan=interface
set network.usb_wan.proto='dhcp'
set network.usb_wan.device='$INTERFACE'
set network.usb_wan.metric='20'
set network.usb_wan6=interface
set network.usb_wan6.proto='dhcpv6'
set network.usb_wan6.device='@usb_wan'
set network.usb_wan6.reqaddress='try'
set network.usb_wan6.reqprefix='auto'
UCI
	WAN_ZONE=$(uci show firewall 2>/dev/null | sed -n "s/^\(firewall\.[^.=]*\)\.name='wan'/\1/p" | head -n1)
	if [ -n "$WAN_ZONE" ]; then
		uci -q del_list "$WAN_ZONE.network=usb_wan"
		uci -q del_list "$WAN_ZONE.network=usb_wan6"
		uci -q add_list "$WAN_ZONE.network=usb_wan"
		uci -q add_list "$WAN_ZONE.network=usb_wan6"
		uci commit firewall
	fi
	uci commit network
fi
ifup usb_wan 2>/dev/null
ifup usb_wan6 2>/dev/null
EOF
chmod +x "$BASE_FILES_DIR/etc/hotplug.d/net/99-usb-tether"

#大内存设备（>=700MB，如1G硬改亚瑟）自动应用连接表与ZRAM交换策略
cat <<'EOF' > "$BASE_FILES_DIR/etc/uci-defaults/99-large-mem-tuning"
#!/bin/sh
MEM_KB=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
if [ -n "$MEM_KB" ] && [ "$MEM_KB" -gt 700000 ]; then
	mkdir -p /etc/sysctl.d
	cat <<'SYSCTL' > /etc/sysctl.d/99-large-mem.conf
net.netfilter.nf_conntrack_max = 65535
vm.swappiness = 80
vm.page-cluster = 0
vm.min_free_kbytes = 16384
SYSCTL
	sysctl -p /etc/sysctl.d/99-large-mem.conf >/dev/null 2>&1 || true
	uci -q set system.@system[0].zram_comp_algo='zstd'
	uci -q commit system
fi
exit 0
EOF
chmod +x "$BASE_FILES_DIR/etc/uci-defaults/99-large-mem-tuning"
