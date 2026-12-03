# 真果鉴 tvOS(guoapp-tvos-fix)推荐流接入 —— 交接文档

> 项目仓库:`Pupildan/guoapp-tvos-fix`(fork 自 guoapp-tvos 独立仓,含 fork 层本地改动)。
> 本文档覆盖 2026-12-03 的「推荐页改抖音式竖切流」专项:landpage 数据源接入、起播提速、
> HGTV 式翻页转场,以及整条「推送 → CI 构建 → 下载 → 交付」流水线。
> 竖切播放架构参考文档:`video-switch-playback.md`(HGTV/DYTV 可复用架构,另存)。

---

## 一、项目背景

| 项 | 说明 |
|---|---|
| App | 真果鉴 tvOS(SwiftUI + MPVKit/libmpv),全屏竖切推荐流 + 详情 + 播放 |
| Go 核心 | `upstream/`(git submodule,duanjuapp/native):红果签名、取流、目录、推荐 |
| fork 层 | `fork/core/*.go`(整文件覆盖)+ `fork/patches/*.patch`(叠加补丁),构建前由脚本合入 submodule |
| 版本 | 根目录 `VERSION` 唯一来源,push CI 不要求 bump,发布 CI(build.yml)要求 |
| CI | push main 自动触发 `build-push.yml`:macOS runner 构建真果鉴(`--all-sources`),产物 artifact `zhenguojian-tvos-unsigned`(未签名 IPA) |
| 本机环境 | Android 手机上的 Ubuntu 24.04 proot:有 Go 1.25(`/usr/local/go/bin`)、python3、git;**无 macOS/Xcode**,Swift 侧只能静态检查,真构建靠 CI |

### 专项目标(这几轮要做什么)

1. 推荐页从 hero 版式改成**抖音式全屏竖切流**(遥控器 ↓/↑ 换剧,一部剧整集连播完自动换下一部)。
2. 数据源换真正的红果推荐池(landpage 线路),不再走 bookmall 书城接口。
3. 首部起播提速(用户反馈「冷启动第一部加载很长时间,后面就快了」)。
4. 切换动画按 HGTV 文档做成**真翻页**(旧页滑出 + 新页滑入同时进行)。

---

## 二、这几轮的改动(按提交,均已推送并出包)

### `8924821` + `8f09ec4` + `3a5b2ab`(v2.74–2.76,背景)

- `VerticalFeedView.swift`:竖切流主体。`VerticalFeedModel`(剧单+index+无限翻页)、
  `FeedPlaybackSlot`(单槽播放,复用 `PlaybackSession`,整剧集内连播)。
- 起播预热:当前剧出第一帧后,预热**下一部剧**的详情+首个分集播放计划
  (`FeedPlaybackSlot.warm` → `PlaybackSession.warmupLookup` 消费)。
- 2.76 关键修复:2.75 的预热内容被 `stop()` 连带清空,缓存从未命中——改为跨换剧保留,
  播放路径直接复用在途/已就绪的预热任务。

### `6da086b`(v2.77):landpage 推荐线路接入

- 新增 `fork/core/hongguo_landpage_feed.go`:
  - `POST /reading/distribution/category/landpage/v/`,body 固定键序 JSON **整体 gzip**
    (明文恒 200+0 字节),`Content-Encoding: gzip`,签名绑定 gzip 后字节;
  - query 覆写 `channel=69310258a`;host 依序轮换 sinfonlineb/a/c/lf;
  - 翻页游标 `offset/session_id/has_more` 与 bookmall 同语义,上层 `nativeRecommendations` 无需改动。
- 补丁 `provider_hongguo_feed_landpage.go.patch`:`fetchHongguoRecommendations` 的
  `home_feed` 分支**优先走 landpage,失败回退** bookmall。
- 修复 1(解析空屏):landpage 每行把剧集字段包在 `video_detail` 里,解析前必须先解包
  (与 bookmall 一致),否则 `drama.ID` 全空、整页被丢。
- 修复 2(换批卡住):landpage 是扁平 offset 流,某页可能整页都是看过的剧,而引擎层把
  「本页无新剧 + 还有更多」当异常拒绝推进。解法:整页重复时自动推进 offset 再取(上限
  `hongguoLandpageMaxAdvances = 3` 页),直到取到新剧或服务端说没有更多。
- 测试:`provider_hongguo_recommendations_test.go.patch` 把 home_feed fixture 改成
  `landpagePages`(一次 more 直接取到新剧),并保留 gzip body/session 续传断言。

### `f6381bc`(v2.78):首部起播提速 + HGTV 式翻页转场

**起播慢根因**(代码级结论,未抓真机日志,但链路完整可解释):

- 红果取流有三条车道,`resolveHongguoPlaybackV5` 按序试:**GD → Pure → V5(双平台+设备轮换)**。
- 每条车道各有一套设备身份;GD 车道身份(`hgGDState.identity`)是**包级内存变量**,
  冷启动必丢 → 首播必现场注册一台新设备。
- **全新身份更容易被风控空包拒绝** → 触发 GD 两轮换身份 × Pure 三身份 × V5 双平台+
  轮换的整条串行链,每次请求 20s 超时——这就是「第一部加载很长时间」的大头。
- 一旦某身份成功即缓存在内存(且 GD 有 failUntil、Pure 有 blockedUntil 门),后面就快了。

**修复**(Go 侧,fork 层):

- `hongguoCatalogState` 新增 `GDDeviceID/GDInstallID/GDCDID` 三个 json 字段
  (补丁 `provider_hongguo_app.go.patch`),随目录快照 `catalogs.json` 落盘、启动恢复。
- `fork/core/hongguo_gd.go`:`hongguoGDIdentity` 内存未命中时先捞落盘身份;注册成功即落盘;
  **该身份被空包拒绝时清盘**(下次冷启动不捞回坏身份)。
- Pure 身份有 7 分钟 TTL,落盘无意义,故意不做。

**修复**(Swift 侧):

- 跨剧媒体预热:`PlaybackSession.warmMedia`(原 private)开放,`FeedPlaybackSlot.warm`
  在计划解析成功后拉首分片(bytes=0-131071)——DNS/CDN 边缘/本地代理连接提前就绪,
  换剧后 mpv 打开文件不再等首分片回源。
- 详情去重:`FeedPlaybackSlot.play/warm` 的 detail 改走 `DetailPrefetch.shared.detail`
  (3 分钟 TimedCache + in-flight 单飞),与封面预取共用一份,同剧不再重复发请求。
- 翻页转场重做:
  - `feedPage` 拆两层——**内容层**(氛围底+封面兜底+信息条)以 `.id(model.index)` 为身份,
    `.transition(pageSlideTransition)`(asymmetric move:↓ 新页从 bottom 进/旧页向 top 出,↑ 反向),
    `.animation(.spring(response: 0.35, dampingFraction: 0.9), value: model.index)` 驱动;
  - **视频层在转场外**(身份稳定,不重建 metal 图层),出画面后淡入;
  - 删除旧的 64pt 弹入(`slideOffset/sliding/coverSwapID/performSlide/coverTransition` 全删);
  - 自动连播(`onReachedEnd`)与错误页「切换下一部」都置 `lastDirectionDown = true`。

### `0c6eacd`(v2.79):转场连贯化 + 标签栏自动隐藏 + 连看两集自动追剧

> 状态:**已出包未实测**(用户 v2.78 也还没测)。Swift 改动,CI 编译通过,行为待真机验证。

- **转场连贯化**:氛围底、封面兜底、剧名信息条都放进同一个内容层(`pageContent`,`.id(model.index)`),
  随整页一起滑动——v2.78 里它们各自有独立淡入淡出,切换时显得突兀。视频层仍在转场外(身份稳定)。
- **播放时隐藏顶部标签栏**(`KeepAliveTabBarController`):
  - `VerticalFeedView.syncFeedTabBar()` 按状态发 `.feedTabBarVisibility` 通知
    (hide 条件 = `showsVideo && !paused && error == nil && isVisible`),出画面隐藏、暂停/出错/离开恢复;
  - `setFeedTabBarHidden` 用 frame 平移(0.3s curveEaseInOut)而非 `isHidden`,布局稳定;
  - `noteKeyActivity()`(挂在 anchor 的 `onMoveCommand`/`onPlayPauseCommand`)按键即唤出
    (发 `.feedKeyActivity` 通知);切标签 `didSelect` 兜底恢复。
- **焦点安全(2.75 被回退的坑,这次重点规避)**:隐藏时把所有 `tabBar.items` 的 `isEnabled` 置否——
  不可用项不参与 tvOS 焦点引擎,焦点不会落到已平移出屏幕的隐形标签上;恢复时再启用。
  只动 frame 不置 `isHidden`,焦点项不凭空消失。
- **连看两集自动追剧**:
  - `Store.followIfNeeded(drama)`(新增,`Core/Store.swift`):只加入不取消,已在追剧列表则什么都不做;
  - `VerticalFeedView` 用 `followEpisodeKey`(剧 id + 当前集号)的 `onChange` 计数,同剧每播完一集 +1,
    换剧清零(`followTrackingDramaID`),同剧只在集号前进时计数(`lastCountedEpisode`,nil→1 起播不算),
    累计 2 集自动加入。手动取消过的剧不会被自动加回(followIfNeeded 语义保证)。

---

## 三、踩过的坑与解法(复用时务必避开)

| # | 坑 | 后果 | 正解 |
|---|---|---|---|
| 1 | landpage 行的 `video_detail` 包裹未解包 | drama.ID 全空,整页丢弃,首屏空 | 解析前先解包 `video_detail`(与 bookmall 同款) |
| 2 | 扁平 offset 流整页重复 + 引擎「无新剧即报错」 | 换一批永远卡在原地 | 整页重复自动推进 offset(≤3 页);fixture 要与注释语义一致 |
| 3 | `apply_fork_overlay.py` 只还原「本次补丁改过的文件」;**上次跑挂后**手动 checkout 过的同名文件不会还原 | 补丁打不上,误报「上游改了同处代码」 | 跑挂后先 `git -C upstream checkout -- <对应文件>` 再重跑;这不是补丁过期 |
| 4 | 手工编辑 .patch 文件(hunk 行号/上下文) | `patch fragment without header`,整包打不上 | **永远重新生成**:重置上游文件 → 手工做好全部改动 → `git diff > fork/patches/<同名>.patch` |
| 5 | GD 车道身份纯内存 + 全新身份易被风控空包拒绝 | 冷启动首播串起 GD×Pure×V5 串行轮换链,几十秒 | 身份随目录状态落盘,冷启动复用;被拒清盘强制换新 |
| 6 | 本机(Ubuntu proot)没有 xcodebuild | Swift 改动无法本地验证 | Swift 只能静态检查(括号配平/引用清点),真验证靠 CI;失败后抓 job 日志 `error:` 行 |
| 7 | 全量 Go 测试有 3 个失败(mpv 缺 `extension_picky` 选项、两个设备轮换用例) | 误以为是新改动引起 | 先基线对照:撤掉改动重跑,失败照旧即为预存环境问题,别背锅 |
| 8 | 后台监控脚本里 `cd /tmp` 之后才 `cat VERSION` | 文件名版本号变空,交付文件名错 | 脚本开头先把所有常量取好;交付前核对文件名 |
| 9 | `git apply` 对 submodule 内相对路径敏感(`fork/patches/...` 找不到) | 误判补丁损坏 | 在 repo 根目录用 overlay 脚本跑,或给绝对路径 |
| 10 | CI 监控按 `head_sha` 查询有时延迟注册 | 误以为推送没触发 | 改列最近 runs 按 sha 前 7 位对;queued→in_progress 有几分钟 runner 排队,不是卡死 |
| 11 | 标签栏用 frame 平移隐藏,但标签项仍 `isEnabled` | 焦点会落到已移出屏幕的**隐形**标签上,按 ↑ 像卡死(2.75 因此被回退) | 隐藏时把 `tabBar.items` 的 `isEnabled` 置否(退出焦点引擎),恢复再启用;只动 frame 不置 `isHidden` |
| 12 | 转场里氛围底/封面/信息条各自挂淡入淡出动画 | 切换时它们与页面滑动不同步,显得突兀 | 全部收进同一个 `.id()` 内容层,靠统一的 `pageSlideTransition` 滑动;视频层留在外面不参与 |

Swift 侧转场实现的一个隐性坑:`.id()` 参与 transition 的内容层,与**稳定的视频层**必须分离——
若把 `PlayerHostView` 也放进 id 变化的子树,metal 图层会被重建,mpv 句柄与图层解绑导致黑屏/重初始化。

---

## 四、构建方法

### 本机验证(无 macOS,每次提交前必做)

```sh
cd /root/workspace/guoapp-tvos
# fork 层合入 submodule(幂等;跑挂先 checkout 被补丁改过的文件再重跑,见坑 3)
python3 scripts/apply_fork_overlay.py

cd upstream/native
export PATH="/usr/local/go/bin:$PATH"
go build ./core/
go test ./core/ -run 'TestHongguo|Recommendation|Landpage' -count=1
```

- 预存失败(与本机改动无关):`TestHongguoPlaybackEmptyResponsesRotateDevice`、
  `TestHongguoPlaybackIncompatibleRetriesOnPCLane`(设备轮换用例)、
  `TestNativeDownloadedEncryptedHLSDecodesWithSourceOffline`(本机 mpv 缺选项)。

### 完整构建 + 交付流水线(已验证可复用)

```sh
# 1. 提交后推送(自动触发 CI)
git push origin main

# 2. 取 run id(按新 commit sha)
TOKEN='<github PAT>'
SHA=$(git rev-parse HEAD)
curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.github.com/repos/Pupildan/guoapp-tvos-fix/actions/runs?head_sha=$SHA"

# 3. 轮询 run 状态(queued→in_progress→completed;总时长约 10 分钟,排队另算)
#    completed + success 后取 artifacts 里第一个 id 下载 zip、解包取 Payload 里的 ipa:
curl -sL -H "Authorization: Bearer $TOKEN" -o /tmp/a.zip \
  "https://api.github.com/repos/Pupildan/guoapp-tvos-fix/actions/artifacts/<id>/zip"
# 4. 交付命名:zhenguojian-tvos-unsigned-v<VERSION>.ipa,放 /sdcard/Download/DSH-Go/
```

- 完整脚本模板:`/tmp/watch_build2.sh`(取 VERSION 常量→轮询→下载→解包→改名,见坑 8)。
- CI 工作流:`build-push.yml`(push 自动,真果鉴全站源,artifact 名 `zhenguojian-tvos-unsigned`,
  14 天保留);`build.yml`(手动,双版本+Release,tag `tvos-v<版本>`)。
- 安装到 Apple TV:atvloadly(推荐)或 Mac Xcode 签名。

### 改 Go 核心的规范流程(避坑 4)

1. `python3 scripts/apply_fork_overlay.py` 让 submodule 处于「fork 层已合入」态;
2. 直接改 `fork/core/<文件>.go`(整文件覆盖型)或改 upstream 工作区文件(补丁型);
3. 补丁型改动:**改 upstream 工作区文件后 `git -C upstream diff native/core/<文件> > fork/patches/<文件>.patch` 重新生成**,绝不手编 patch 内容;
4. 重跑 overlay(先 checkout 被补丁改过的文件)→ 本机测试 → 提交 fork 内的改动
   (upstream 的脏状态是构建态,**不要提交**;submodule 指针只在同步上游时动)。

---

## 五、遗留事项 / 下一步

> **当前待办**:v2.78(起播提速 + 翻页转场)与 v2.79(转场连贯化 + 标签栏隐藏 + 自动追剧)均已出包,
> **用户尚未实测**。真机验收点见下条。

1. **实机验证**(用户侧):
   - v2.78:冷启动首播速度(**第二次**冷启动起 GD 身份落盘才生效);↓/↑ 翻页观感;翻到底换批是否顺畅。
   - v2.79:切剧时封面/标题是否随页面一起滑(不再突兀);播放后标签栏隐藏、按键唤出、过渡顺畅,
     **且焦点不丢**(切剧→唤出标签栏→再切回,焦点都要落在预期位置,这是 2.75 翻车点);
     同剧连看两集后「追剧」页自动出现该剧,手动取消后连看不会被自动加回。
   - landpage 线路真机连通性(目前只有 fixture 测试,没连过真服务器)。
2. **可选优化**:
   - 起播计时日志:在 `resolveHongguoPlaybackV5` 各车道出口记录耗时进诊断,抓真机数据定位残余慢点;
   - V5 车道记忆:上次成功的 (helper, platform) 优先试(GD/Pure 已有 failUntil/blockedUntil 门,V5 没有);
   - Pure 身份若想落盘需连 `RegisteredAtMS` 一起存并在恢复时校验 7 分钟 TTL(目前认为不值);
   - 标签栏隐藏后若用户停在推荐页不按键,可考虑 N 秒无操作再自动隐藏(目前只在出画面时隐藏一次,
     唤出后保持可见直到暂停/出错/离开——用户明确要「有按键才显示」,暂不自动重藏)。
3. **发布流程**:走 `build.yml`(手动触发)要求先升 `VERSION` 并写 CHANGELOG;
   2.77/2.78/2.79 都只走了 push 构建(`build-push.yml`),未发 Release。
4. HGTV 文档(`video-switch-playback.md`)里的 AVPlayer 池(±2 窗口)、看门狗、首帧信号等机制,
   与本项目 mpv 单句柄实现是两套取舍;若后续要做「下一部预建播放器」(真·双解码器),先评估
   tvOS 上两个 videotoolbox 解码器的稳定性,坑表里「池窗口太小→黑屏」同样适用。
