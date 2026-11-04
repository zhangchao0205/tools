# iOS 版功能与 UI 规格（Android 重做依据）

> 从 `SlideShow/SlideShowApp.swift`（4852 行）逐行提取。Android 重做时**逻辑和交互按这份来**，
> 视觉尽量还原，不要求像素级一致（SwiftUI 和 Compose 的毛玻璃、大标题导航等能力不同）。

---

## 0. 全局设计原则

| 项 | 规格 |
|---|---|
| 配色 | 跟随系统浅色/深色（`.primary`/`.secondary`/`Color.blue`/`Color.red`）。**不用紫色** |
| 圆形按钮 | 白底圆 + 黑图标，**视觉 38pt、热区 44pt**，阴影 `black 0.18 / radius 8 / y 2` |
| 胶囊按钮 | 白底胶囊，高 34，图标 + 文字（14 semibold），未选/进行中时 `opacity 0.45` 或 `0.35` 且 disabled |
| 底部操作栏 | **居中一颗毛玻璃胶囊**（`ultraThinMaterial` + `Capsule` + 白描边 0.28），内容决定宽度 |
| 网格选中 | 无边框；选中图片压暗 `0.22`；右下角蓝底白勾圆（未选=白描边空心圆） |
| 视频角标 | 左下角白字时长（`0:12`），带黑阴影；实况左下角 `LIVE` |
| 标题风格 | 相簿详情用原生大标题（左对齐，滚动收起），副标题「N 个项目」小字 |

---

## 1. 相簿列表（`ContentView`）

- 导航：`NavigationStack`，inline 标题「**相簿**」
- 三种状态：
  1. 权限拒绝 → 锁图标 + 「没有相册访问权限」+ 说明 + 「打开设置」
  2. 加载中 → `ProgressView` + 「正在载入相簿…」
  3. 正常 → 网格
- 网格：`LazyVGrid(.adaptive(minimum: 150), spacing: 16)`，`padding 16`
- 相簿卡片 `AlbumCell`：
  - 方形封面（圆角 12），右下角**数量胶囊**（黑底 0.55 + 白字）
  - 底部渐变 + 相簿名（白字 footnote semibold，1 行）
  - 按压反馈：缩到 0.96 + 变暗 0.85（`AlbumPressStyle`）
- 相簿来源：`所有照片` + 用户自建相簿 + 智能相簿（白名单：最近项目/个人收藏/最近添加/自拍/截屏/视频/实况/全景/连拍）

---

## 2. 相簿详情（`AlbumDetailView` + `AlbumContent`）

### 导航栏（UIKit `UINavigationController`，prefersLargeTitles）

| 模式 | 左上 | 标题 | 右上 |
|---|---|---|---|
| 浏览 | `‹` 返回 | 相簿名（大标题） | 「选择」 |
| 选择 | 「全选 / 取消全选」 | 相簿名（大标题**保持**） | `X` |

- 已选数量不占导航栏（显示在底栏「播放 (N)」）
- 侧滑返回：`UIScreenEdgePanGestureRecognizer`（位移 >60 或速度 >400 才 dismiss）

### 内容区

- 副标题：photo 图标 + 「N 个项目」（secondary 小字）
- **两档视图**（存 `UserDefaults`，key `albumGridViewMode`）：
  - `全部照片`（immersive）：无缝铺满，间距 0、内边距 0
  - `按日期`（date）：间距 2、内边距 2，按天分组、**吸顶标题**
- 列数：iPhone 3 列 / iPad 5 列左右（`minimum` = pad 140 / 手机 118，折算 120~150pt/格）
- 日期标题：`今天` / `昨天` / `M月d日` / `yyyy年M月d日` / `未知日期` + 数量（caption secondary）
  - **选择模式下**：整行可点 = 按天整组选中/取消，支持中间态（显示减号）
- 缩略图（三种 overlay）：
  - 选中压暗 `0.22`
  - 左下角：视频时长（`0:12`，11 semibold 白字+阴影）/ 实况 `LIVE`
  - 右下角（选择模式）：蓝底白勾（20pt，白描边 1.5）或白描边空心圆（黑底 0.12）
- 交互：
  - 点击：浏览=进全屏查看器；选择=勾选/取消
  - 长按 0.35s：进选择模式 + 勾选该张
  - 画选：**默认关闭**（`enableDragSelection = false`，手感不及系统相册，实现完整可开）
- 空状态：「这个相簿里没有照片或视频」

### 底部操作栏（**只选择模式出现**）

居中毛玻璃胶囊，从左到右：

| 按钮 | 图标 | 文案/行为 | 未选状态 |
|---|---|---|---|
| 分享 | `square.and.arrow.up` | 「分享」，导出原文件后弹系统分享 | 淡显 0.45 |
| 删除 | `trash` | 「删除」（红），PhotoKit 二次确认，进最近删除 | 淡显 0.45 |
| 修日期 | `calendar.badge.clock` | 批量修正拍摄日期（常驻，白圆 34） | 淡显 0.35 |
| 设置 | `slider.horizontal.3` | 齿轮，弹「播放设置」（白圆 34） | 常亮 |
| 播放 | `play.fill` | 「播放 (N)」（白胶囊） | 淡显 0.45 |

---

## 3. 全屏查看器（`MediaViewer`）

- 黑底，`TabView(.page)` 左右滑
- 顶部（**3 秒自动淡出**，视频/实况页**不**自动隐藏）：
  - 返回白圆（‹）+ 页码胶囊（`N / M`）+ 选择/取消胶囊 + 播放圆（有选中时）
- 底部：胶片带（46pt 缩略图、圆角 5、当前项白框 2 + 不透明、其余 0.55，`ScrollViewReader` 跟随滚动）
- 点画面切换控件显隐
- 视频页：进度条 + 静音按钮，循环播放（回到开头）
- 实况页：自动循环，单击切换控件，长按重播
- 删除：查看器内删当前张，删后从本地副本摘除、切相邻张；删光则收起
- 修日期：查看器内「时钟图标」修当前张，完成通知父级刷新

---

## 4. 幻灯片播放器（`SlideShowPlayer`）

- 黑底，控件**默认隐藏**，点画面唤出，3 秒后自动收起
- 顶部：返回白圆 + 页码胶囊
- **画面正中一个大的圆形播放/暂停按钮**
- 换页：交叉淡化（双缓冲，`Transaction(disablesAnimations: true)` 锁初态 + 下一帧淡入）
- 照片按秒数计时；视频播完切下一张；实况 `onPlaybackEnd` 切下一张（8 秒兜底）
- 顺序/随机、循环/一次、每张时长 1–30 秒

---

## 5. 播放设置（`PlaySettingsView`）

- 底部 sheet（`presentationDetents([.medium])`）
- 三行：每张时长（Slider 1–30）+ 播放顺序（顺序/随机 segmented）+ 循环（循环/一次 segmented）
- 标题「播放设置」inline，右上「完成」

---

## 6. 分享 / 修正日期（iOS 特有，Android 需对应简化）

### 分享
导出原文件（**无损补 EXIF**：JPEG 字节级 / HEIC 走 `CGImageDestinationCopyImageSource` / 视频改容器时间），
交给系统分享面板，顶部带缩略图预览。

### 修正日期（核心）
iOS 因为改不了原图，走「导出无损副本 → `PHAssetCreationRequest` 存回相册（实况=photo+pairedVideo）
→ 归回原相簿 → 删原图（进最近删除）」。

**Android 直接原地改 EXIF**，不需要这套绕路 —— 但 UI 入口（选择模式底栏的修日期按钮）要对齐。

---

## 7. Android 平台差异（必须保留，不要硬搬）

| iOS | Android |
|---|---|
| 实况照片 Live Photo | Motion Photo / 厂商私有格式，**不可用** |
| 分享 = 导出 + 系统分享面板 | 直接分享 `content://` URI（`ACTION_SEND_MULTIPLE` + 读权限 flag） |
| 修日期 = 存回相册 | `MediaStore.createWriteRequest` 授权后**原地改 EXIF** |
| 大标题导航（UIKit） | Compose 自绘大标题（或用 TopAppBar） |
| 毛玻璃 `ultraThinMaterial` | 用「白 95% + 阴影」近似（`Modifier.blur` 会把内容一起糊掉） |
| 吸顶分组标题 | Compose `LazyVerticalGrid` 不支持 sticky header，需 `LazyColumn` 手写或放弃吸顶 |
