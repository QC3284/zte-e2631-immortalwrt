# t92f 冷救援网络失效与 0065/0066 修复（task-100）

状态：代码已提交（kit `99a0044`，gate 锚点修复 `22fedb7`）；t92g 统一构建 run `46174142892` 已绿（身份见 §8），真机零写复测待 verify-docs。

## 0. 结论

t92f 零写门禁的冷救援失败不是 task-99 里“0063 的时钟检测误命中、跳过数据通路初始化”那条假设：串口里既没有
`e2631net: network reference clock already set up, skipping`，也没有任何 `Ethernet start attempt N failed, retrying`
行，说明时钟检测未命中、完整 PLL/SerDes/pinmux 序列确实运行了，而且第一次 `eth_init()` 就成功把 lan1 拉起来
（`lan1 up, 1000 Mbit/s full duplex`）。失败形态是：设备宣告 link up 之后对 lan1 完全静默，主机侧 carrier=1、
直连路由正确、ping 100% 丢包、`ip neigh` FAILED、全部 HTTP 连接超时。

代码复核确认 `zx279128s_eth_start()` 在 refclk 之后**无条件**执行 `zx_hw_init()`（GLB_RESET 硬复位、PP/TM 表、
BMU、DMA rings、交换机 forward ctrl=17、MAC），所以 skip 分支不可能“跳过数据通路初始化”。据此把防御面收到两处：

- **0065**：pinmux/GPIO 回放从时钟决策里拆出来（板级状态每次 boot 重放）；
- **0066**：本次 boot 若编程过时钟树，以太网 start 在 `phy_config()`/`phy_startup()` 之前 `phy_reset()`，
  让 PHY 对新 lane 状态重新自协商，不再带着上一个 owner 的 stale link 进入数据通路。

两项都不改变 e2631boot/flash/env 语义，也不触碰 MTD 写路径。

## 1. t92f 现场证据（verify-docs 提供）

- 会话目录：`/home/qc233/zte/e2631-p3/e2/t92f-gate/run-1/`；serial.log 3,638 B，最后一行
  `e2631rescue: press Ctrl-C to leave the rescue mode`。
- 载入方式：SSH 暖重启进 U-Boot → `mtd read spi-nand0 0x47eff800 0x3f00000 0xa0000` →
  `crc32 0x47eff800 0xa0000` = `0x4bfb9a56`（等于 mtd0 镜像 crc32）→ `go 0x47f00000` → 冷 RAM 链，
  提示符第一条命令即 `e2631rescue`。
- 启动行（完整）：boot log snapshot 1360 B；starting lan1 at 192.168.1.1/24, DHCP pool 192.168.1.100+；
  PHY 自协商 `...... done`；`zx279128s: lan1 up, 1000 Mbit/s full duplex, MAC 00:41:71:00:00:50`；
  `e2631rescue: DHCP 192.168.1.1/255.255.255.0 pool 100..200 (default)`；
  `dnsd: started, resolving 'failsafe.lan' -> 192.168.1.1 (net_ip 192.168.1.1)`；
  `telnetd: listening on port 23 (one connection)`；open http 与 press Ctrl-C 两行。
- **缺席的证据同样重要**：没有 skip 行（检测未命中）、没有 eth 重试/失败行（首次 eth_init 成功）、
  没有 data abort / panic / Resetting。
- 主机侧：NIC `enp0s20u1u4u2c2` carrier=1，route 直连 src 192.168.1.191，ping 100% loss，`ip neigh` FAILED；
  probe 从 20:48:50 起每个 HTTP 检查都是 status None / 空 body（首页 3.1 s 超时），只有 host 侧常量检查通过。
- 退出：`--mode exit` 无 exit.json，wait-powercycle.json 为 0 字节；serialhub 发 Ctrl-C 无回显、serial offset
  停在 3,638。t92e 的 exit 也是因 stale tty holder 失败，故该现象暂按工具链问题处理，见 §6 的取证分工。
- artifact：run `46145688356`，banner `U-Boot 2027.01-rc2-gfc5588d5b067`，`u-boot.bin` 418,640 B
  sha256 `6ba5e06b…`、crc32 `1e8419a5`；mtd0 镜像 655,360 B sha256 `3daa0ffb…`、crc32 `4bfb9a56`；
  64 patches，tree `548f064a…`；`.config` 与 t92e 完全相同。

## 2. 代码复核（为什么不是 skip 分支）

`drivers/net/zx279128s_eth.c` 的 `zx279128s_eth_start()` 顺序：

1. `e2631_net_refclk_init()`（本次 boot 只跑一次，可能走 skip 分支）；
2. `zx_hw_init()` —— **无条件**：写 GLB_RESET 0 → 10 ms → 0xffffffff 复位，停 MAC/DMA，清 BMU 控制，
   重建 PP/TM 表、buffer pool、DMA rings、交换机 trap/forward ctrl（写 17）、MAC 控制；
3. `memset` rx/tx 索引，`dm_eth_phy_connect()`、`phy_config()`、`phy_startup()`；
4. link 检查、MAC speed/enable、DMA enable、TM 中断 mask，打印 `lan1 up`。

因此“skip 只跳过 refclk、数据通路保持陈旧”在代码层不成立；t92f 的 skip 也未发生。真正在 t92f 场景里变化的是
**PHY 侧状态**：暖重启前 Linux/厂商 U-Boot 已经让 PHY 在旧参考时钟下协商过链路，而我们重编程 PLL/SerDes 后
PHY 仍可能报告那条旧 link（t92f 的 `lan1 up` 来自 `phy_startup()` 的 link 检查），RGMII/lane 时序已与新时钟
不匹配，帧双向丢失且不产生 MAC/DMA 错误——正好是“有 link、无数据、无报错”的形态。

## 3. 0065/0066 设计

- **0065（board: zte: always replay the pin mux before the refclock skip）**
  - 新增 `board/zte/zxhn-e2631/e2631netstart.h`：`struct e2631_netstart_plan { run_pinmux, program_refclk, reset_phy }`
    与纯 inline `e2631_netstart_plan_make(bool refclk_ready)`——`run_pinmux = true` 恒真，
    `program_refclk = reset_phy = !refclk_ready`。
  - `e2631_net_refclk_init()` 先快照、再构造 plan、先 `if (plan.run_pinmux) e2631_pinmux_gpio_init();`，
    然后才判断是否跳过 PLL/SerDes；编程路径置 `refclk_programmed = true` 并提供
    `bool e2631_net_refclk_reprogrammed(void)`。
  - 声明加到 `e2631net.h` 与 `drivers/net/zx279128s_eth.h`；`e2631refclk.h` 注释明确“检测只回答时钟问题，
    pinmux/GPIO 是板级状态，每次 boot 重放”。
- **0066（net: zx279128s: reset the PHY after the reference clock programming）**
  - `zx279128s_eth_start()` 在 `dm_eth_phy_connect()` 成功后、`phy_config()/phy_startup()` 之前：
    若 `e2631_net_refclk_reprogrammed()` 为真，打印
    `zx279128s: PHY reset after the reference clock programming` 并 `phy_reset(phydev)`。
  - 未编程过时钟树（检测命中、skip 分支）时不 reset，保持暖态快速启动。

## 4. 主机 fixture 与 CI 门禁

- `uboot-port/tests/netstart_test.c`（13 项）：冷/暖两种输入的 plan 矩阵、pinmux 恒真、reset 与 program 同步、
  两 plan 仅时钟字段不同、ready∈{0,1} 循环不变量。
- `uboot-port/tests/task100_contract_test.sh`（25 项）：plan 头字段与初值、`e2631net.c` 的 include/plan/pinmux 在
  skip 之前/编程标记/accessor、两个头文件声明、驱动的 accessor+phy_reset 顺序与 marker 串、refclk 头注释、
  workflow 两个 fixture step 与 gate 文本。
- `uboot-build.yml`：新增 “Compile and run the network start fixture” 与 “Run the task-100 source contract fixture”
  两个 step（在 `git am` 之后、embed/build 之前），验收门禁新增 task-100 块（源码 marker + 二进制 marker +
  awk 截取 `e2631_net_refclk_init()`/`zx279128s_eth_start()` 函数体验证 pinmux 与 phy_reset 位置）。
- `tools/check-workflows.mjs`：新增 task-100 断言（两个 step、两条 PASS 串、gate 文本、三个源码 marker、
  两个 fixture 文件存在）。

## 5. 本地静态验证

- `commits.env`：`E2631_UBOOT_TREE_SHA=c910cd5c3fca4e6e9408b15de1fb76b9688ab4a0`（66 patches），
  `PATCH_SHA256_0065=86eab74c…`、`PATCH_SHA256_0066=8ef027d3…`。
- 干净 clone `u-boot c1958b5f6cce03956d309ce422b5d9f819955d4a` + 按 kit glob 顺序 `git am` 66 patches：
  66 commits、tree `c910cd5c…` 与 pin 一致、每个 patch sha256 与 pin 一致。
- host gcc 编译两个 fixture 并通过；`netstart_test` 13 项、`task100_contract_test` 25 项全 PASS。
- 0065/0066 单 commit checkpatch（`--ignore FILE_PATH_CHANGES,CMD_TEST,LIVETREE,PREFER_IF`）各 0 errors / 0 warnings。
- `make check` 与 `node tools/check-workflows.mjs` 在 kit 侧通过。

## 6. t92g 零写验收与取证分工

正常路径（必须通过，冷×1 + 暖重启×2）：

1. 冷 RAM 链载入 66-patch 镜像，首命令 `e2631rescue`；
2. 串口出现 `zx279128s: PHY reset after the reference clock programming`（检测命中时则出现 skip 行且**不**出现
   reset 行），随后 `lan1 up`；
3. 主机 ping / DHCP / GET / 与一次 `POST /firmware?mode=validate` 负例通过；
4. 退出后核对 mtd0/region/env/secondboot 四个 sha 未变（零 flash 写）。

失败时的取证顺序（先证伪工具/主循环假设，再看数据通路）：

1. **蓝灯心跳**：`rescue_led_tick()` 在主循环里 1 Hz 翻转 GPIO0 bit8。闪烁 = 主循环存活，问题在数据通路；
   不闪 = 主循环卡死，转去查 loop 内调用（eth_rx/periodic/telnetd_poll/task_poll/led_tick）。
2. **主机侧计数**：`ip -s link` 与 tcpdump 看双向计数；若 host 只发不收，结合串口 reset 行判断 PHY 是否真的
   复位（`lan1 up` 会晚于 reset 出现）。
3. **串口退出路径**：用 verify-docs `attach_console()` 的同一 tty 发 Ctrl-C（不是 serialhub），确认
   `e2631rescue: left the rescue mode`；若仍无反应且蓝灯不闪，把 serial offset 与最后一行一起记录。
4. 需要额外寄存器现场时再安排 `e2631net bmu`/refclk 转储（控制台命令，零写入）。

## 7. 风险与未决

- 0066 是“编程时钟树 ⇒ PHY reset”，会把暖态首次救援的启动时间增加一次 PHY 复位/自协商（约 1–2 s）；
  检测命中（厂商已初始化）时不 reset，不影响正常冷启动路径。
- 若 t92g 仍失败，仍需按 §6 取证：stale PHY link 只是当前最符合证据的解释，尚未被设备侧寄存器直接证实。
- Ctrl-C/serialhub 无回显与主循环卡死两种解释未分；蓝灯心跳是区分它们的最低成本证据。
- 本任务不包含设备动作；t92g 由 verify-docs 在用户批准后执行。

## 8. t92g 统一构建（run 46174142892）

- 触发：`uboot-build.yml` workflow_dispatch（kit head `22fedb7`，66 patches，`checkpatch=true`），
  2026-11-28T18:07:40Z 起，构建 2m8s，32/32 步 + 2 个收尾步 SUCCESS。
- 构建链修正：首次 t92g run `46173316366`（head `99a0044`）在验收门禁失败——新加的 PHY-reset 门禁用
  `awk '/^int zx279128s_eth_start\(/` 限定函数范围，而该函数定义为 `static int`（pinned 源第 729 行），
  awk 区间永远为空。修复 `22fedb7`（工作流锚点改 `^static int`，checker 增 1 项断言）后重跑；两次 run 的
  编译与 22 个 fixture 全绿，问题只在该门禁锚点。
- 身份：banner `U-Boot 2027.01-rc2-gea97ccc6f949`；`u-boot.bin` **418,976 B**（比 t92f 418,640 B 多 336 B）
  sha256 `a333b3c88a1b52ab160b432bfb1a9bf7c2c600ca20f0d2134c1f75e453feb4d8` crc32 `39c172b7`；
  `mtd0.bin` 655,360 B sha256 `d39da12d89a1a3675bd77b03e2ff9eda0a2d160cc9d991aacaac6c848efb924a`
  crc32 `e32497ef`；装配后首 0x800 sha256 `a2e4680bb5635e95f49233d4cae657c9bac193de277fe0e22654036774a743e5`；
  env 块 `6eee153b…` 与 `.config` `0670a0aa…` 未变；entry `0x47f00000`；post-am tree `c910cd5c…`；
  页面未改动（raw 113,057 / gzip 31,518 / sha256 `e452fb02…`）。
- 尺寸：418,976 ≤ 460,000（余量 41,024 B；比 v3 基线 405,368 B 高 13,608 B；硬上限余量 234,336 B / 35.87%）。
- 门禁实测：fixture 全 PASS——slot core 52、DHCP pool 18、DNS 35、env align 13、env candidate 65、env tweak 27、
  telnetd line 8、refclk state 11、task-99 契约 15、**netstart 13**、**task-100 契约 25**、web console 13、
  console query 14、page stream 17（8 chunks）；task-100 gate（pinmux 每次重放 + 编程过时钟后 PHY reset）、
  E4 v3 rescue gate、self-check、size gate、D-U1 全绿；`mtd writer sites: 9`；`command set: mii reclaimed`；
  `checkpatch: errors=0 warnings=0`（66 patches）。
- 产物：artifact `e2631-uboot-46174142892`（id `15274973150`，zip 594,516 B，13 文件 `sha256sum -c` 全过）；
  归档 `/home/qc233/zte/e2631-t5-artifacts/t92g-46174142892/`（files/、logs/run.log、artifact-id.txt）。
- 边界：无 Release/tag、无 firmware.yml dispatch、kit main 未动、真机未碰；真机 t92g 零写复测（§6）交 verify-docs。
