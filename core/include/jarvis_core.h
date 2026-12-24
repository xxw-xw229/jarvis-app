// 贾维斯核心 C ABI：Swift 只通过这层调用 Rust。
// 规矩：所有函数阻塞调用，Swift 侧放后台队列；事件以 JSON 字符串回传：
// {"event":"error","stage":"pairing|loopback|ddi|launch|token","raw":"原始报错"}
// {"event":"progress","stage":...,"detail":"当前步"}，
// 设置页原样显示，不吞错、不编造。配对文件与令牌永不经此接口外传日志。
#ifndef JARVIS_CORE_H
#define JARVIS_CORE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef void (*jarvis_event_cb)(const char *event_json, void *ctx);

// 1. 配对 host：绑定监听、生成主机身份，经 cb 回传
//    {"event":"advertise","service_id":...,"port":...,"txt":{...}}
//    Swift 用 NetService 广播 _remotepairing-pairable-host._tcp；
//    设备连上后 cb {"event":"pin","pin":"123456"}，Swift 发本地通知；
//    成功 cb {"event":"paired"}，RPPairing 文件写到 pairing_path。
//    返回 0 成功，负数为错误码，详情经 cb {"event":"error",...}。
int32_t jarvis_pair_host(const char *pairing_path, jarvis_event_cb cb, void *ctx);

// 2. 回环应答端：监听 127.0.0.1:51820，WireGuard Noise_IKpsk2 应答 +
//    地址对调反射（SideStore 隧道同款固定密钥，只听本机）。
//    幂等：已在跑直接返回 0；端口被 siboot 等占用返回负数并报 raw。
int32_t jarvis_loopback_start(jarvis_event_cb cb, void *ctx);
void    jarvis_loopback_stop(void);

// 3. 建隧道：pair-verify 10.7.0.1:49152 → TLS-PSK/CDTunnel → RSD。
//    成功后会话常驻本库内，后续 ddi/launch 复用；一次只建一条。
int32_t jarvis_tunnel_connect(const char *pairing_path, jarvis_event_cb cb, void *ctx);

// 4. 确保 DDI：问 cryptexd，iOS 27 走 cryptex 安装
//    com.apple.MobileAsset.DDI；ddi_dir 为 Swift 已下载并 SHA-384
//    校验过的镜像目录。已装直接返回 0。
int32_t jarvis_ensure_ddi(const char *ddi_dir, jarvis_event_cb cb, void *ctx);

// 5. 拉起 Runner：installation_proxy 按 xctrunner 后缀查实际 Bundle ID
//    （不写死，防 siboot 加团队后缀），xctest 会话注入
//    JARVIS_RUNNER_TOKEN=token。会话常驻；返回 0 仅代表拉起请求已发出，
//    是否真起来由 Swift 轮询 127.0.0.1:8100/status 判定。
int32_t jarvis_launch_runner(const char *token, jarvis_event_cb cb, void *ctx);

// 停会话/隧道（急停、锁屏、用户说停时调用）。
void jarvis_session_stop(void);

#ifdef __cplusplus
}
#endif
#endif
