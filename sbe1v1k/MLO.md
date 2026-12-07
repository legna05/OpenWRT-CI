# SBE1V1K MLO 聚合说明

SBE1V1K 的三颗 QCN9274 由 ath12k 注册为同一个 wiphy 下的三个 radio，
因此可以把 2.4 GHz、5 GHz、6 GHz 三个 link 聚合成一个 **AP MLD**，
让支持 Wi-Fi 7 MLO 的客户端同时使用多个频段。

## 依赖

- hostapd 需要 802.11be 支持；本仓库的 `Config/IPQ95XX.txt` 已加
  `CONFIG_DRIVER_11BE_SUPPORT=y`，qualcommbe 默认使用 `wpad-openssl`。
- 内核侧需要 ath12k、QCN9274 固件，以及 `0006` + ath12k `978`
  提供的共享 MLO 内存区域。

## 默认行为

### 全新安装

首次开机由 `files/usr/sbin/sbe-wifi-boot.sh` 建一个 MLO AP：

- SSID：`OWRT`（CI 构建时由 `WRT_SSID` 覆盖）
- 密码：`12345678`（CI 构建时由 `WRT_WORD` 覆盖）
- 加密：`psk2`
  - 2.4/5 GHz link 对单 link 客户端仍按 WPA2-PSK 工作；
  - 6 GHz link 自动使用 SAE；
  - Wi-Fi 7 客户端做多 link 关联时使用 RSNO2 里的 SAE。
- `device` 是所有当前启用的 radio，例如 `radio0 radio1 radio2`；
  6 GHz 因国家码不可用时，MLD 自动只带 2.4+5 GHz 两个 link。

`wifi config` 自动生成的每 radio 一个的开放 AP（SSID `ImmortalWrt`）
会被删除，避免与 MLO SSID 重复。少于两个 radio 时不会建 MLD，
退回“每 radio 一个 AP”的旧默认值。

### 已有配置升级

升级后第一次启动时，如果配置里还没有 MLO AP，会补一个：

- SSID：`<原有第一个 AP 的 SSID>-MLO`
- 加密/密码/network：沿用那个 AP
- 只在 `system.@imm_init[0].sbe1v1k_mlo` 未设置时做一次；
  以后用户删掉 MLO AP 也不会被反复加回来。

原有 AP 不会被修改或删除。

## 手动配置

如果不想用自动生成的 SSID，可以自己建一个 MLO AP：

```sh
uci set wireless.mlo=wifi-iface
uci set wireless.mlo.device='radio0 radio1 radio2'
uci set wireless.mlo.mlo='1'
uci set wireless.mlo.mode='ap'
uci set wireless.mlo.network='lan'
uci set wireless.mlo.ssid='OWRT'
uci set wireless.mlo.encryption='psk2'
uci set wireless.mlo.key='你的密码'
uci set wireless.mlo.disabled='0'
uci commit wireless
wifi reload
```

说明：

- `device` 必须是空格分隔的 radio 列表；只想聚合 5+6 GHz 就写
  `'radio1 radio2'`（以实际 band 映射为准）。
- 不要给每个 link 单独写 SSID/密码；一个 `wifi-iface` 就是一个 MLD，
  wifi-scripts 会为每个 radio 生成对应的 link BSS。
- `encryption` 推荐 `psk2`（兼容 2.4/5 的单 link 老客户端，6 GHz 自动 SAE）；
  如果所有客户端都是 Wi-Fi 7，也可以用 `sae`。
- `mlo_bands` 不需要手写，netifd 会根据 `device` 里启用的 radio 自动填。
- 6 GHz 需要正确的国家码和 regdomain；`country=00` 时 6 GHz 不可用，
  MLD 会少一个 link。

## 验证

```sh
# 看 MLD 和 link 接口
iw dev

# 看 wireless 状态（MLO 接口的 mlo 字段应为 true）
ubus call network.wireless status

# 看 hostapd 是否把 MLD 建起来
hostapd_cli -i ap0 status | grep -i mld

# 看某个客户端的 link
iw dev <mld-ifname> station dump
```

日志：

```sh
logread -e sbe-wifi
```

应能看到类似：

```
MLO AP 'OWRT' links: radio0 radio1 radio2
```

## 注意

- MLO 需要客户端也支持 Wi-Fi 7 MLO；不支持 MLO 的客户端仍可按普通
  AP 关联到其中一个 link。
- MLO 不是“把三条链路的带宽简单相加”。客户端按自己的策略使用 link，
  实际吞吐取决于客户端实现、信道条件和 AP 调度。
- 三个 radio 共用一个 wiphy，同一时间只能有一个 radio 扫描；本固件
  已经在 5/6 GHz 设置 `noscan=1`，不要再手动打开。
- MLO 依赖 DTS 里的共享 MLO 内存区域（`0006` + ath12k `978`）；
  如果 WiFi 起不来，先确认这两个补丁都在。
- `macaddr random` 在 MLO 接口上的问题由 `0017` 修复；MLD 地址每次
  reload 可能变化，这是预期行为。

## 回退

删除 MLO 接口并重启无线即可：

```sh
uci delete wireless.mlo
uci commit wireless
wifi reload
```

如果想恢复“每 radio 一个 AP”，再按频段分别建 `wifi-iface` 即可。
