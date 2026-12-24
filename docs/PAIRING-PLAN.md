# 贾维斯配对拉起 Runner：可行方案（2026-12-24 研究，未真机验证）

小谢现状：iPhone 17 Pro Max / iOS 27.4、无电脑、免费自签 3 名额已满
（SideInstaller + 贾维斯 1.0 + JarvisRunner 0.8b），已有 WireGuard Loopback
隧道（siboot 装机用）。Runner 点图标闪退是预期：XCTRunner 空壳必须由
testmanagerd 带测试配置拉起。本方案回答「怎么让他们配对」。

## 结论：能做，路线唯一且已被同类项目在 iOS 27 上跑通

贾维斯主 App 内嵌一个 Rust 核心（我们自己的代码 + MIT 的 idevice 库），
在手机上扮演「一台 Mac」：本机配对 → 回环隧道 → 挂 DDI → 经
testmanagerd 拉起 Runner → 轮询 127.0.0.1:8100/status。用户全程只做：
点一次配对、输一次配对码、开着 Wi-Fi 和 WireGuard 隧道。不需要电脑，
不占新签名名额（核心编进主 App，不新增 App）。

## 四步链（每步的依据与卡点）

### 1. 本机配对（iOS 27 才有的无电脑路线）
- iOS 27 起手机可在「设置 → 隐私与安全性 → 开发者模式」里与一个广播
  `_remotepairing-pairable-host._tcp` 的主机无线配对。贾维斯用 NetService
  广播自己（只需本地网络权限），用户在设置里点「与贾维斯配对」，
  输入贾维斯显示的配对码，SRP pair-setup 完成，得到 RPPairing 文件
  （Ed25519 主机身份 + 设备公钥 + altIRK）。
- 低于 iOS 27 没有 host mode，必须电脑生成配对文件——小谢是 27.4，
  正好走得通；这也是唯一无电脑路线。
- 注意：旧 lockdown 配对文件（SideStore 的 ALTPairingFile）在 iOS 27
  没用，lockdownd 会断开经 VPN 来的连接。必须 RPPairing。
- 配对码显示问题：用户切到设置时贾维斯在后台，码是设备连上后才产生的。
  MVP 用本地通知把码推到锁屏/横幅（需通知权限）；备选 Live Activity
  （要加 Widget 扩展、多占一个 App ID，第一版不做）。
- 后台保活：配对监听要在后台活着，用 BGContinuedProcessingTask；
  不行再加静音音频后台模式（要改 Info.plist，spike 时定）。
- 配对文件 = 开发者控制钥匙：只存贾维斯 Application Support，
  文件保护 Complete、排除备份，绝不上传/进仓库/发聊天。

### 2. 回环隧道（复用他已有的 WireGuard Loopback）
- App 不能直连自己手机的开发者服务（连接走 loopback，系统不认）。
  解法是回环 VPN：WireGuard 隧道只路由 10.7.0.1/32，贾维斯在
  127.0.0.1:51820 内嵌 WireGuard 应答端（Noise_IKpsk2 + ChaCha20-Poly1305，
  我们自己写），把包源/目的地址对调反射回去，手机就以为
  10.7.0.1:49152 的 remotepairingd 收到的是「外部主机」连接。
- 用 SideStore 隧道同款固定密钥（公开的，本就只听本机、包不出手机），
  这样他现有的 Loopback 隧道不用改配置就能用；同一时间只能一个应答端，
  配对前要关掉 siboot/a-Shell 里的应答（装完机本来就该关）。
- 前置检查：getifaddrs 看有没有 10.7.x 的 utun 接口；没有就引导他
  开 WireGuard 隧道。他的隧道地址/密钥是否与 SideStore 标准一致未核实，
  是第一个 spike；不一致就走分享单把标准 .conf 导入 WireGuard（不删旧的）。
- 之后：pair-verify（10.7.0.1:49152）→ create_tcp_listener 拿隧道端口 →
  TLS-PSK + CDTunnel 握手 → 用户态 TCP 栈（idevice tunnel_tcp_stack）→
  RSD 服务发现。一次只建一条隧道，加锁 + 45 秒超时 + 最多重试 3 轮。
- Wi-Fi 必须开：无 Wi-Fi 时 iOS 拒绝 remotepairingd 新连接。

### 3. DDI 挂载（iOS 27 走 cryptex，不是旧镜像）
- testmanagerd 只在 Developer Disk Image 挂载后存在。
- iOS 27（26.4 起）DDI 以 cryptex 形式安装（com.apple.MobileAsset.DDI），
  旧 PersonalizedDMG 路线在 27 上不对。流程：先问 cryptexd 装没装，
  装了跳过；没装则下载 DDI（约 100MB，doronz88/DeveloperDiskImage 仓库，
  固定 tag 如 ddi-27C47，运行时下载不打包进 IPA/仓库）→ 按 BuildManifest
  的 SHA-384 校验每个文件 → TSS 个性化 → cryptexd 安装。
- 重启后 cryptex 是否还在以 cryptexd 查询为准，每次拉起前 ensure 一遍，
  不假设永久。下载源是第三方仓库放的苹果镜像，校验哈希防篡改；
  哈希对不上直接停并报原始错误。

### 4. 拉起 Runner（idevice xctest 特性）
- idevice 的 `xctest` 特性已实现现代 RSD/testmanagerd 全流程：
  DTX 控制/管理/驱动三通道、XCTestConfiguration 的 NSKeyedArchive 序列化、
  经进程控制拉起 runner、会话授权、环境变量注入（CLI `--env` 已验证）。
  其 PR 在 iOS 26.4 真机验证过；27 上需我们自己 spike。
- 关键：不要写死 Runner 的 Bundle ID。siboot 重签可能给 ID 加团队后缀，
  先用 installation_proxy 按 `xctrunner` 后缀查实际 ID/路径/容器，
  查不到就如实报「没找到操控组件」，不盲拉。
- 令牌：主 App 生成随机令牌存钥匙串，经环境变量 JARVIS_RUNNER_TOKEN
  注入（Runner 侧已实现默认拒绝）。风险：iOS 26+ 有报告称经 AppService
  拉起的进程环境变量会被 AMFI 剥掉——testmanagerd 进程控制路线是否
  受影响未证实（WDA 的 USE_PORT 环境变量在用），spike 时验证；
  若被剥，备选是令牌经配对隧道内的文件投递（house_arrest 写 Runner
  容器 Documents），不走明文网络。
- 拉起后轮询 127.0.0.1:8100/status（最多 60 秒），通了才显示已连接；
  失败把原始报错显示在设置页并分类：配对/回环/DDI/签名-ID/令牌。
- 保活风险（最大未知）：用户切到微信后贾维斯被挂起，隧道与 DTX 会话
  可能断，Runner 可能被系统回收。缓解：静音音频/定位后台模式或
  BGContinuedProcessingTask 保活核心；且 Runner 一旦起来，其 8100 服务
  独立于会话存活与否也要 spike。这一条不过，操控只能在贾维斯前台
  发起、切走即停，必须如实告诉小谢，不能假装常驻。

## idevice 库审计（2026-12-24 查证）

- 仓库 jkcoxson/idevice，MIT 许可证（LICENSE.txt），纯 Rust，
  当前 commit 49e95846aede47a819177fcd51fcfbf92f1087a1。
  用它合法：保留版权声明即可，我们自己的软件引用 MIT 库不违背
  「自己做软件」——Runner、界面、大脑、编排全是我们的。
- 成熟度：0.2 前每个版本都可能 breaking，官方自称开发/研究阶段；
  必须 pin 死 commit + 提交 Cargo.lock，不跟随更新。
  已被 StikDebug 等用于数万台设备，配对/隧道/DDI 路线有真机背书。
- 需要的特性：remote_pairing（PairableHost/RpPairingFile）、rsd、
  tunnel_tcp_stack、cryptexd、mobile_image_mounter（兜底）、xctest、
  installation_proxy、heartbeat、tcp。只开这些，减小体积与攻击面。
- FFI：官方 ffi crate 只暴露一小部分，C++ 绑定较全，另有 swift 目录。
  我们不依赖其 FFI 完整性：自己写一层薄 C ABI（core/include/jarvis_core.h），
  Rust 静态库编 aarch64-apple-ios，Codemagic 上 rustup 交叉编译后链接。
- 不抄的代码：StikDebug 是 AGPL-3.0，AltLoad/iCTRL 许可证未核实——
  只看公开文档理解原理，不搬代码。DDI 镜像不进仓库，运行时下载+校验。
- 供应链：CI 里 cargo audit + 固定工具链版本；核心除 TSS（苹果服务器）
  和 DDI 下载外不发任何网络请求，配对文件与令牌永不离开手机。

## 代码骨架（本目录，已写，未编译未真机）

- `core/`：Rust 静态库骨架，Cargo.toml pin idevice commit，
  src/lib.rs 给出 C ABI 与四步编排，idevice API 未核实处标 TODO(spike)。
- `core/include/jarvis_core.h`：Swift 侧桥接头。
- `Pairing/PairingController.swift`：状态机（未配对→广播中→等输码→
  已配对→回环检查→挂 DDI→拉起中→已连接/失败分类），Bonjour 广播、
  本地通知推码、utun 检测、令牌钥匙串、status 轮询。
- `Pairing/DDIStore.swift`：DDI 下载、SHA-384 校验、缓存清理。
- `scripts/build_jarvis_core.sh`：Codemagic 交叉编译脚本，已接进
  codemagic.yaml 的 ios-unsigned（xcodebuild 前跑，校验 C ABI 符号）。

1.1 spike 已接入 Xcode 工程并升版本 1.1 build 11：设置页开始配对/
连接按钮、原始报错日志、Codemagic 交叉编译 Rust 核心。未云编译、
未真机验证，spike 顺序与不承诺条款不变。

## Spike 顺序（一步不过不走下一步，失败报原始错误）

1. 回环：贾维斯内嵌应答端 + 他现有 WireGuard 隧道，pair-verify 前
   先能 TCP 连上 10.7.0.1:49152 并拿到握手响应。
2. 配对：广播 → 设置里出现「贾维斯」→ 输码 → RPPairing 文件落盘 →
   pair-verify 通过 → RSD 服务列表读到 UniqueDeviceID。
3. DDI：cryptexd 查询 → 下载校验 → 个性化安装 → RSD 里出现
   testmanagerd 服务。
4. 拉起：installation_proxy 查到 Runner 实际 ID → xctest 拉起 →
   8100/status 通 → 读元素树（无害）→ 计算器点按回读。
5. 保活：切到微信 5 分钟后 status 仍通；锁屏/重启后 ensure 流程自愈。
6. 令牌：确认环境变量真到了 Runner（操控指令带令牌能过、不带被拒）。

## 对小谢的操作说明（配对那天一步一步带）

1. 连 Wi-Fi，开 WireGuard 里的 Loopback 隧道，关掉 a-Shell。
2. 打开贾维斯 → 设置 → 控制屏幕 → 点「开始配对」，允许本地网络和通知。
3. 去手机「设置 → 隐私与安全性 → 开发者模式」，点「与贾维斯配对」，
   输入通知里显示的配对码（他本人输，贾维斯不碰锁屏密码）。
4. 回贾维斯看状态变「已连接」；之后说指令即可，发送/删除/付款先确认，
   付款/Face ID/验证码永远本人。

## 不承诺

- 未真机 spike 前不说能配对、能挂 DDI、能拉起、能控屏。
- 苹果随时可能在新系统收紧开发者通道；免费签名 7 天续签时
  主 App 与 Runner 都要续，配对文件在主 App 容器内，覆盖装不丢，
  删 App 则要重新配对。
- 微信自动化封号风险不变（见 README），低频、发送前确认、不群发。

## 1.1 spike 接入状态（2026-12-24）

已接入工程（版本 1.1 build 11）：设置页开始配对/连接/停止/删除配对
按钮、配对码大字+通知、原始日志（阶段分类+原始报错可复制）；
Codemagic ios-unsigned 在 xcodebuild 前交叉编译 Rust 核心
（aarch64-apple-ios，校验 C ABI 符号，Cargo.lock 回收待提交）。

idevice API 据 docs.rs latest(0.1.68) 源码核对，与 pin commit
49e95846 对应关系未独立证明，云编译报错照原始日志改。已真接：
PairableHost 广播 TXT/accept SRP、RpPairingFile 落盘（主机 altIRK
sidecar 持久化）、pair-verify、create_tcp_listener、TLS-PSK/CDTunnel、
用户态 TCP 栈、RSD 握手、cryptexd installed_ddi/install_ddi。

还没接上（如实报错，不假装）：
1. WireGuard 回环反射：UDP 51820 只绑+计数，Noise_IKpsk2 解密反射
   未写——没它隧道 TCP 通不了，是连接链第一卡点。
2. xctest 拉起桥接：XCUITestService::new 收 Arc<dyn IdeviceProvider>
   （lockdown 世界），本机配对只有 RpPairingFile+tunnel/RSD，需自研
   tunnel-backed IdeviceProvider，库内无现成实现。
3. DDI 目录布局：Cryptex1Assets::load 期望 Restore 布局，DDIStore
   现在下的是扁平三文件，可能对不上，照原始报错调下载布局。

未云编译、未真机验证。不说能配对、能挂 DDI、能拉起、能控屏。
