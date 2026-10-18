import SwiftUI
import Photos
import AVKit
import UIKit
import Combine

@main
struct SlideShowApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct MediaItem: Identifiable, Hashable {
    let id = UUID()
    let type: MediaType
    let assetId: String
    enum MediaType { case photo, video }
}

struct Album: Identifiable, Hashable {
    let id: String
    let name: String
    let collection: PHAssetCollection?
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Album, rhs: Album) -> Bool { lhs.id == rhs.id }
}

// MARK: - Thumbnail Loading

/// 缩略图按需异步加载：NSCache 缓存 + 合并同一张图的并发请求。
/// 取代原先在后台线程 `isSynchronous = true` 逐张解码、并把所有 UIImage
/// 常驻在 `mediaItems` 里的做法（大相册会几十秒无响应甚至 OOM）。
final class ThumbnailLoader {
    static let shared = ThumbnailLoader()

    private let manager = PHImageManager.default()
    private let cache = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var pending: [String: [(UIImage?) -> Void]] = [:]

    private init() {
        cache.countLimit = 800
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func load(assetId: String, targetSize: CGSize, completion: @escaping (UIImage?) -> Void) {
        if let image = cache.object(forKey: assetId as NSString) { completion(image); return }

        // 同一张图被多个 cell 同时请求时只发起一次，其余排队等结果
        lock.lock()
        if pending[assetId] != nil {
            pending[assetId]?.append(completion)
            lock.unlock()
            return
        }
        pending[assetId] = [completion]
        lock.unlock()

        // 兜底超时：iCloud 图在弱网下可能既不回最终图也不报错。
        // 没有这道保险的话 pending 会永久残留，调用方的 continuation 也就永不 resume。
        let timeout = DispatchWorkItem { [weak self] in self?.finish(assetId: assetId, image: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)

        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else {
            timeout.cancel()
            finish(assetId: assetId, image: nil)
            return
        }

        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast

        manager.requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFill, options: options) { [weak self] image, info in
            // 取消 / 出错都必须收工，否则这一次请求永远不会结算
            if (info?[PHImageCancelledKey] as? Bool) == true || info?[PHImageErrorKey] != nil {
                timeout.cancel()
                self?.finish(assetId: assetId, image: nil)
                return
            }
            // opportunistic 模式会先回一张低清图，只在拿到最终结果时收工
            if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
            timeout.cancel()
            self?.finish(assetId: assetId, image: image)
        }
    }

    private func finish(assetId: String, image: UIImage?) {
        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            cache.setObject(image, forKey: assetId as NSString, cost: cost)
        }
        lock.lock()
        let waiters = pending.removeValue(forKey: assetId) ?? []
        lock.unlock()
        DispatchQueue.main.async { waiters.forEach { $0(image) } }
    }
}

/// 网格里单个缩略图：先渲染占位色，图片就绪后再替换。
///
/// 尺寸必须由外部显式传入，**不能**用 `.aspectRatio(1, contentMode: .fill)` 来约束：
/// `Image.resizable()` 会把原始图片的尺寸带进 ZStack 的理想尺寸，`aspectRatio` 在「宽度已定、
/// 高度未知」的提议下正是用理想尺寸补齐高度，于是 cell 会随图片比例变成高矮不一的矩形。
struct MediaThumbnailView: View {
    let item: MediaItem
    let side: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.gray.opacity(0.25)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .frame(width: side, height: side)
        .clipped()
        // side 也进 id：旋转后 cell 变大，必须按新尺寸重新取图，否则会糊
        .task(id: "\(item.assetId)-\(Int(side))") {
            // 缓存命中时 load 会同步回调，不用自己先查一遍
            let pixels = side * displayScale
            let loaded: UIImage? = await withCheckedContinuation { continuation in
                ThumbnailLoader.shared.load(assetId: item.assetId,
                                            targetSize: CGSize(width: pixels, height: pixels)) { img in
                    continuation.resume(returning: img)
                }
            }
            if !Task.isCancelled { image = loaded }
        }
    }
}

struct ContentView: View {
    @State private var albums: [Album] = []
    @State private var authStatus: PHAuthorizationStatus = .notDetermined
    @State private var loadingAlbums = false
    // 相簿详情整页交给 UIKit 导航控制器承载，所以用全屏呈现而不是 push
    @State private var openedAlbum: Album?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Group {
                if authDenied {
                    permissionView
                } else if albums.isEmpty {
                    loadingView
                } else {
                    albumGrid
                }
            }
            .navigationTitle("相簿")
            .navigationBarTitleDisplayMode(.inline)
        }
        .fullScreenCover(item: $openedAlbum) { album in
            AlbumDetailView(album: album) { openedAlbum = nil }
        }
        .task { loadAlbums() }
        .onChange(of: scenePhase) { _, phase in
            // 用户可能去「设置」改完权限再回来，回到前台时重新检查
            if phase == .active { refreshAuthorization() }
        }
    }

    var authDenied: Bool { authStatus == .denied || authStatus == .restricted }

    var permissionView: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.circle").font(.system(size: 48)).foregroundColor(.secondary)
            Text("没有相册访问权限").foregroundColor(.secondary)
            Text("请在「设置 → 隐私与安全性 → 照片」中允许本 App 访问")
                .font(.footnote).foregroundColor(.secondary).multilineTextAlignment(.center)
            Button("打开设置") { openSettings() }
                .buttonStyle(.borderedProminent).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
    }

    var loadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("正在载入相簿…").font(.footnote).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 相簿列表：每个相簿一张封面 + 名称 + 张数，点进去才是照片网格
    var albumGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                ForEach(albums) { album in
                    Button { openedAlbum = album } label: {
                        AlbumCell(album: album)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
    }

    func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    /// 回到前台时重新读一次权限；若刚从「设置」里授权成功就立刻加载相簿
    func refreshAuthorization() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        authStatus = status
        if (status == .authorized || status == .limited), albums.isEmpty { loadAlbums() }
    }

    func loadAlbums() {
        // `.task` 和回到前台时的权限检查都可能触发，防止并发执行两遍
        guard !loadingAlbums else { return }
        loadingAlbums = true

        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async { authStatus = status }
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { loadingAlbums = false }
                return
            }
            var result: [Album] = [Album(id: "all", name: "所有照片", collection: nil)]
            // 用户自建相簿
            let userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            userAlbums.enumerateObjects { c, _, _ in
                result.append(Album(id: c.localIdentifier, name: c.localizedTitle ?? "无名称", collection: c))
            }
            // 智能相簿
            let smartAlbums = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
            smartAlbums.enumerateObjects { c, _, _ in
                let includeTypes: [PHAssetCollectionSubtype] = [
                    .smartAlbumUserLibrary, .smartAlbumFavorites, .smartAlbumRecentlyAdded,
                    .smartAlbumSelfPortraits, .smartAlbumScreenshots, .smartAlbumVideos,
                    .smartAlbumLivePhotos, .smartAlbumPanoramas, .smartAlbumBursts
                ]
                if includeTypes.contains(c.assetCollectionSubtype) {
                    result.append(Album(id: c.localIdentifier, name: c.localizedTitle ?? "智能相簿", collection: c))
                }
            }
            DispatchQueue.main.async {
                loadingAlbums = false
                albums = result
            }
        }
    }
}

/// 相簿详情页：整页交给原生 `UINavigationController` 承载。
///
/// SwiftUI 的 `NavigationStack` 无法让大标题在滚动收起时左对齐，
/// 只有原生 `UINavigationBar` 的 `prefersLargeTitles` 才有那个行为。
/// 内容仍是 SwiftUI（`AlbumContent`），只是外面套了一层 UIKit 导航。
/// 「选择」开关需要在 UIKit 导航栏按钮和 SwiftUI 内容之间共享，
/// 所以提一个 ObservableObject 出来，两边都读它。
final class AlbumSelectionModel: ObservableObject {
    @Published var selectingMode = false
    @Published var selectedItems: Set<UUID> = []
    @Published var totalCount = 0
    @Published var allIds: [UUID] = []
}

struct AlbumDetailView: UIViewControllerRepresentable {
    let album: Album
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let selection = AlbumSelectionModel()
        context.coordinator.selection = selection

        let host = UIHostingController(rootView: AlbumContent(album: album, selection: selection))
        let albumName = album.name
        host.navigationItem.largeTitleDisplayMode = .always
        host.navigationItem.title = albumName

        // 浏览模式：左上返回、右上「选择」
        let backItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.left"),
            style: .plain,
            target: context.coordinator,
            action: #selector(Coordinator.dismissTapped)
        )
        backItem.tintColor = .label
        let selectItem = UIBarButtonItem(
            title: "选择",
            style: .plain,
            target: context.coordinator,
            action: #selector(Coordinator.enterSelection)
        )

        // 选择模式：跟系统相册一致 —— 左上「全选 / 取消全选」、右上 X
        let selectAllItem = UIBarButtonItem(
            title: "全选",
            style: .plain,
            target: context.coordinator,
            action: #selector(Coordinator.toggleSelectAll)
        )
        let closeItem = UIBarButtonItem(
            image: UIImage(systemName: "xmark"),
            style: .plain,
            target: context.coordinator,
            action: #selector(Coordinator.exitSelection)
        )

        host.navigationItem.leftBarButtonItem = backItem
        host.navigationItem.rightBarButtonItem = selectItem

        let nav = UINavigationController(rootViewController: host)

        // 整页是 fullScreenCover 呈现的，没有可 pop 的上一页，
        // 系统的 interactivePopGestureRecognizer 不会生效 —— 自己接一个左边缘滑动
        let edgePan = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleEdgePan(_:))
        )
        edgePan.edges = .left
        nav.view.addGestureRecognizer(edgePan)
        // iOS 15+ 的导航栏样式走 UINavigationBarAppearance。
        // 不给一份显式的默认 appearance 时，大标题会被隐式降级成 inline 居中小字，
        // 所以这里必须先补齐三种状态，再打开 prefersLargeTitles。
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        nav.navigationBar.standardAppearance = appearance
        nav.navigationBar.scrollEdgeAppearance = appearance
        nav.navigationBar.compactAppearance = appearance
        nav.navigationBar.prefersLargeTitles = true

        // 选择模式切换时，整套导航栏文案跟着换（系统相册就是这么做的）
        context.coordinator.cancellable =
            Publishers.CombineLatest(selection.$selectingMode, selection.$selectedItems)
                .receive(on: RunLoop.main)
                .sink { on, items in
                    // 两种情况都保留大标题和相簿名 —— 系统相册在选择模式下也不收标题，
                    // 已选数量显示在底部按钮里（「播放 (N)」），不再占用导航栏。
                    host.navigationItem.title = albumName
                    if on {
                        host.navigationItem.leftBarButtonItem = selectAllItem
                        host.navigationItem.rightBarButtonItem = closeItem
                        selectAllItem.title =
                            (items.count > 0 && items.count == selection.totalCount) ? "取消全选" : "全选"
                    } else {
                        host.navigationItem.leftBarButtonItem = backItem
                        host.navigationItem.rightBarButtonItem = selectItem
                    }
                }
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject {
        private let onDismiss: () -> Void
        var selection: AlbumSelectionModel?
        var cancellable: AnyCancellable?

        init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }

        @objc func dismissTapped() { onDismiss() }

        /// 从屏幕左边缘往右划 → 返回相簿列表
        @objc func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let translation = gesture.translation(in: gesture.view).x
            let velocity = gesture.velocity(in: gesture.view).x
            if translation > 60 || velocity > 400 {
                onDismiss()
            }
        }

        @objc func enterSelection() {
            selection?.selectingMode = true
        }

        @objc func exitSelection() {
            selection?.selectingMode = false
            selection?.selectedItems = []
        }

        @objc func toggleSelectAll() {
            guard let selection else { return }
            if selection.selectedItems.count == selection.totalCount {
                selection.selectedItems = []
            } else {
                selection.selectedItems = Set(selection.allIds)
            }
        }
    }
}

// MARK: - 相簿封面

struct AlbumCell: View {
    let album: Album
    @Environment(\.displayScale) private var displayScale
    @State private var cover: UIImage?
    @State private var count = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 用 Color 撑出方形、图片放在 overlay 里 —— overlay 的内容不参与尺寸计算，
            // 所以封面图无论什么比例都不会把格子撑变形（这正是之前网格错乱的根因）
            Color.gray.opacity(0.2)
                .aspectRatio(1, contentMode: .fill)
                .overlay {
                    if let cover {
                        Image(uiImage: cover).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.title).foregroundColor(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottomTrailing) {
                    if count > 0 {
                        Text("\(count)")
                            .font(.caption2).foregroundColor(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }

                .overlay(alignment: .bottom) {
                    // 相簿名叠在封面底部，加一层渐变保证文字可读
                    LinearGradient(colors: [.clear, .black.opacity(0.55)],
                                   startPoint: .center, endPoint: .bottom)
                        .frame(height: 44)
                        .overlay(alignment: .bottomLeading) {
                            Text(album.name)
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 8)
                        }
                }
        }
        .task(id: album.id) { await loadCover() }
    }

    func loadCover() async {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                        PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        let assets: PHFetchResult<PHAsset>
        if let collection = album.collection {
            assets = PHAsset.fetchAssets(in: collection, options: options)
        } else {
            assets = PHAsset.fetchAssets(with: options)
        }
        count = assets.count
        guard let first = assets.firstObject else { return }

        let pixels = 300 * displayScale
        let loaded: UIImage? = await withCheckedContinuation { continuation in
            ThumbnailLoader.shared.load(assetId: first.localIdentifier,
                                        targetSize: CGSize(width: pixels, height: pixels)) { img in
                continuation.resume(returning: img)
            }
        }
        if !Task.isCancelled { cover = loaded }
    }
}

// MARK: - 相簿详情：照片网格

/// 给播放器的全屏呈现提供一个带数据的触发值。
/// 直接把要播的列表打包进来，避免依赖 `fullScreenCover` 闭包捕获 `@State` 的时序
/// —— 之前用 `isPresented:` + 闭包里读 `playItems`，拿到的是创建时的空数组，播放就黑屏了。
struct PlaybackTarget: Identifiable {
    let id = UUID()
    let items: [MediaItem]
}

struct AlbumContent: View {
    let album: Album
    @State private var mediaItems: [MediaItem] = []
    @State private var duration: Double = 3
    @State private var playMode = 0
    @State private var loopMode = 0
    @State private var sortReversed = false
    @State private var loading = false
    // 进入播放时快照一次的播放列表，避免每次 body 重算都重新 filter 整本相册
    @State private var playback: PlaybackTarget?
    // 点缩略图 → 全屏查看（可左右滑动），勾选在查看器底部做
    @State private var viewerTarget: ViewerTarget?
    // 网格里的勾选：长按任意缩略图可直接切换勾选；也可以点右上角「选择」进入选择模式
    @ObservedObject var selection: AlbumSelectionModel

    var body: some View {
        VStack(spacing: 0) {
            if !mediaItems.isEmpty { subtitleRow }
            if mediaItems.isEmpty { emptyView } else { gridView }
            bottomBar
        }
        // 「选择」按钮在导航栏右上角。只在退出选择模式时清空勾选 ——
        // 进入时清空会和长按勾选的第一个项目抢时序（onChange 是下一帧才跑）。
        .onChange(of: selection.selectingMode) { _, on in
            if !on { selection.selectedItems = [] }
        }
        .task { loadAssets() }
        .onChange(of: mediaItems.count) { _, _ in
            // 供导航栏的「全选」使用
            selection.totalCount = mediaItems.count
            selection.allIds = mediaItems.map(\.id)
        }
        .fullScreenCover(item: $viewerTarget) { target in
            MediaViewer(
                items: mediaItems,
                startIndex: target.index,
                selectedItems: $selection.selectedItems,
                onPlay: {
                    viewerTarget = nil
                    // 等全屏查看器收起动画结束再切到播放器，避免两个转场打架
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { startPlaying() }
                },
                onDismiss: { viewerTarget = nil }
            )
        }
        // 幻灯片用全屏覆盖显示：它不在导航栈里，导航栏自然不会出现。
        // 用 `item:` 而不是 `isPresented:` —— 播放列表跟着 item 一起传进去，
        // 不依赖闭包捕获 @State 的时序（那样会拿到创建时的空数组，导致黑屏）。
        .fullScreenCover(item: $playback) { target in
            SlideShowPlayer(
                items: target.items,
                duration: duration, playMode: playMode, loopMode: loopMode,
                onExit: { playback = nil }
            )
        }
    }

    var emptyView: some View {
        VStack(spacing: 12) {
            if loading {
                ProgressView()
                Text("正在载入照片…").font(.footnote).foregroundColor(.secondary)
            } else {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 44)).foregroundColor(.secondary)
                Text("这个相簿里没有照片或视频").foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 大标题下面那行小字（系统相册里是「♡ 27 个项目」）
    var subtitleRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.footnote)
            Text("\(mediaItems.count) 个项目")
                .font(.subheadline)
            Spacer(minLength: 0)
        }
        .foregroundColor(.secondary)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    var gridView: some View {
        // 列宽自己算出来、再显式固定给每个 cell：`GridItem(.adaptive)` 只保证列宽一致，
        // 无法让 cell 知道自己有多宽，而 cell 的方形尺寸必须由外部决定（见 MediaThumbnailView）。
        GeometryReader { geo in
            let spacing: CGFloat = 2   // 系统相册缩略图之间就是 2pt
            let inset: CGFloat = 2
            let minimum: CGFloat = 72      // 更密，贴近系统相册的列数
            let usable = max(minimum, geo.size.width - inset * 2)
            let count = max(1, Int((usable + spacing) / (minimum + spacing)))
            let side = (usable - spacing * CGFloat(count - 1)) / CGFloat(count)
            let columns = Array(repeating: GridItem(.fixed(side), spacing: spacing), count: count)

            ScrollView {
                VStack(spacing: 0) {
                    LazyVGrid(columns: columns, spacing: spacing) {
                    ForEach(Array(mediaItems.enumerated()), id: \.element.id) { idx, item in
                        MediaThumbnailView(item: item, side: side)
                            // 选中时轻微压暗就行 —— 原来那圈紫色粗边框太扎眼，
                            // 也跟查看器里的毛玻璃风格不搭
                            .overlay {
                                if selection.selectedItems.contains(item.id) {
                                    Color.black.opacity(0.22)
                                }
                            }
                            .overlay(alignment: .topLeading) {
                                if item.type == .video {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 22, height: 22)
                                        .background(.black.opacity(0.4), in: Circle())
                                        .padding(5)
                                }
                            }
                            // 勾选标记：右下角一个蓝色小圆（跟系统相册一致）
                            .overlay(alignment: .bottomTrailing) {
                                if selection.selectedItems.contains(item.id) {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.white)
                                        .frame(width: 20, height: 20)
                                        .background(Color.blue, in: Circle())
                                        .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                                        .padding(5)
                                }
                            }
                            // 普通模式：点一下 = 全屏查看；选择模式：点一下 = 勾选/取消。
                            // 两种模式下长按缩略图都能直接切换勾选，不用先进模式。
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selection.selectingMode { toggleSelection(item) }
                                else { viewerTarget = ViewerTarget(index: idx) }
                            }
                            .onLongPressGesture(minimumDuration: 0.35) {
                                if !selection.selectingMode { selection.selectingMode = true }
                                toggleSelection(item)
                            }
                    }
                }
                    .padding(inset)
                }
            }
        }
    }

    /// 工具栏是这次布局问题的根源：控件太多，在 iPhone 竖屏下放不下，
    /// 会把外层 VStack 撑得比屏幕还宽 —— 于是 gridView 的 GeometryReader 拿到
    /// 一个偏大的宽度，网格就溢出到屏幕外、右侧按钮也被裁掉。
    ///
    /// 用 `ViewThatFits` 让它在"单行放得下"时用单行、放不下时自动换成两行，
    /// 这样任何屏幕宽度下都不会撑宽容器。
    /// 底部：浏览模式显示参数，选择模式只留操作按钮
    var bottomBar: some View {
        VStack(spacing: 0) {
            // 系统相册的底栏和内容之间有一条 hairline
            Divider()
            Group {
                if selection.selectingMode {
                    selectionBar
                } else {
                    parametersBar
                }
            }
        }
        .background(.bar)
    }

    /// 选择模式的操作栏：播放参数 + 播放按钮
    var selectionBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                durationControl
                Spacer(minLength: 4)
                Picker("", selection: $playMode) { Text("顺序").tag(0); Text("随机").tag(1) }
                    .pickerStyle(.segmented).frame(width: 72)
                Picker("", selection: $loopMode) { Text("循环").tag(0); Text("一次").tag(1) }
                    .pickerStyle(.segmented).frame(width: 72)
            }
            playButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// 浏览模式的参数栏：排序 + 每张时长 + 播放顺序 + 循环
    var parametersBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                sortButton
                durationControl
                Picker("", selection: $playMode) { Text("顺序").tag(0); Text("随机").tag(1) }
                    .pickerStyle(.segmented).frame(width: 80)
                Picker("", selection: $loopMode) { Text("循环").tag(0); Text("一次").tag(1) }
                    .pickerStyle(.segmented).frame(width: 80)
            }
            .padding(.horizontal, 12)
            .frame(height: 50)

            VStack(spacing: 10) {
                sortButton
                HStack(spacing: 10) {
                    durationControl
                    Spacer(minLength: 4)
                    Picker("", selection: $playMode) { Text("顺序").tag(0); Text("随机").tag(1) }
                        .pickerStyle(.segmented).frame(width: 70)
                    Picker("", selection: $loopMode) { Text("循环").tag(0); Text("一次").tag(1) }
                        .pickerStyle(.segmented).frame(width: 70)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    var sortButton: some View {
        Button {
            sortReversed.toggle()
            mediaItems.reverse()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                Text(sortReversed ? "旧→新" : "新→旧")
            }
            .font(.footnote.weight(.medium))
            .foregroundColor(.primary)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(Color.white, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    var durationControl: some View {
        HStack(spacing: 4) {
            Text("每张").font(.caption).foregroundColor(.secondary)
            Button(action: { if duration > 1 { duration -= 1 } }) {
                Image(systemName: "minus.circle.fill").font(.title3).foregroundColor(.secondary)
            }.buttonStyle(.plain)
            Slider(value: $duration, in: 1...30, step: 1).frame(width: 60)
            Button(action: { if duration < 30 { duration += 1 } }) {
                Image(systemName: "plus.circle.fill").font(.title3).foregroundColor(.secondary)
            }.buttonStyle(.plain)
            Text("\(Int(duration))s").font(.caption).foregroundColor(.primary).frame(width: 24)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.white, in: Capsule())
    }

    var playButton: some View {
        Button(action: startPlaying) {
            Label("播放 (\(selection.selectedItems.count))", systemImage: "play.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.black)
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Color.white, in: Capsule())
        }
        .disabled(selection.selectedItems.isEmpty)
        .opacity(selection.selectedItems.isEmpty ? 0.45 : 1)
        .buttonStyle(.plain)
    }

    func toggleSelection(_ item: MediaItem) {
        if selection.selectedItems.contains(item.id) { selection.selectedItems.remove(item.id) }
        else { selection.selectedItems.insert(item.id) }
    }

    func startPlaying() {
        let selected = mediaItems.filter { selection.selectedItems.contains($0.id) }
        guard !selected.isEmpty else { return }
        playback = PlaybackTarget(items: selected)
    }

    func loadAssets() {
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: !sortReversed)]
            opts.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                         PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            let result: PHFetchResult<PHAsset>
            if let collection = album.collection {
                result = PHAsset.fetchAssets(in: collection, options: opts)
            } else {
                result = PHAsset.fetchAssets(with: opts)
            }

            var items: [MediaItem] = []
            items.reserveCapacity(result.count)

            result.enumerateObjects { asset, _, _ in
                let type: MediaItem.MediaType = asset.mediaType == .video ? .video : .photo
                items.append(MediaItem(type: type, assetId: asset.localIdentifier))
            }

            DispatchQueue.main.async {
                mediaItems = items
                // 进入时保持干净的宫格浏览状态，不默认全选；需要一次全选时点底部「全选」
                selection.selectedItems = []
                loading = false
            }
        }
    }
}

// MARK: - 全屏查看器

/// 给 fullScreenCover 提供一个 Identifiable 的触发值
struct ViewerTarget: Identifiable {
    let id = UUID()
    let index: Int
}

/// 全屏查看：左右滑动浏览照片和视频，底部可直接勾选。
/// 只有被勾选的条目才会进幻灯片，所以「查看」和「选择」在这里合二为一。
struct MediaViewer: View {
    let items: [MediaItem]
    @Binding var selectedItems: Set<UUID>
    let startIndex: Int
    let onPlay: () -> Void
    let onDismiss: () -> Void

    @State private var index: Int
    @State private var showUI = true
    @State private var hideTask: Task<Void, Never>?

    init(items: [MediaItem], startIndex: Int, selectedItems: Binding<Set<UUID>>,
         onPlay: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.items = items
        self._selectedItems = selectedItems
        self.startIndex = startIndex
        self.onPlay = onPlay
        self.onDismiss = onDismiss
        self._index = State(initialValue: startIndex)
    }

    var currentID: UUID? {
        items.indices.contains(index) ? items[index].id : nil
    }

    var currentSelected: Bool {
        guard let id = currentID else { return false }
        return selectedItems.contains(id)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 用 page 样式的 TabView 实现左右滑动，比手写 DragGesture 更顺滑
            TabView(selection: $index) {
                ForEach(items.indices, id: \.self) { i in
                    page(for: items[i], isCurrent: i == index, showUI: showUI)
                        // 「点画面切换控件」只挂在这一页上，不挂在外层容器 ——
                        // 挂在外层会抢走顶部/底部按钮的点击，按钮就完全点不动了
                        .contentShape(Rectangle())
                        .onTapGesture { toggleUI() }
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if showUI {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomStack
                }
            }
        }
        .onAppear { scheduleHideUI() }
        .onChange(of: index) { _, _ in
            // 翻到新的一页时重新亮一下控件，然后继续倒数
            showUI = true
            scheduleHideUI()
        }
        .onDisappear { hideTask?.cancel() }
    }

    /// 点画面：切换控件显隐
    func toggleUI() {
        withAnimation(.easeInOut(duration: 0.2)) { showUI.toggle() }
        if showUI { scheduleHideUI() }
    }

    /// 控件显示 3 秒后自动淡出，免得一直挡着画面（和系统相册一致）
    func scheduleHideUI() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) { showUI = false }
        }
    }

    @ViewBuilder
    func page(for item: MediaItem, isCurrent: Bool, showUI: Bool) -> some View {
        if item.type == .video {
            ViewerVideoView(assetId: item.assetId, isCurrent: isCurrent, showUI: showUI)
        } else {
            PhotoView(assetId: item.assetId)
        }
    }

    var topBar: some View {
        HStack {
            Button(action: onDismiss) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.black)
                    .frame(width: 38, height: 38)
                    .background(Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)      // 热区补到 44pt（视觉仍是 38pt 的圆）
            .contentShape(Rectangle())

            Spacer()

            Text("\(index + 1) / \(items.count)")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.black)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.white, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    /// 底部整体：缩略图胶片带 + 操作按钮栏（模仿系统相册的三层结构，
    /// 视频控制条在视频页内部，靠 padding 让位到这里上方）
    var bottomStack: some View {
        VStack(spacing: 12) {
            filmStrip
            actionBar
        }
        .padding(.bottom, 10)
    }

    /// 缩略图胶片带：一排小图，当前那张高亮，点一下直接跳到那张
    var filmStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(items.indices, id: \.self) { i in
                        Button(action: { index = i }) {
                            MediaThumbnailView(item: items[i], side: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(i == index ? Color.white : Color.clear, lineWidth: 2)
                                )
                                .opacity(i == index ? 1 : 0.55)
                        }
                        .buttonStyle(.plain)
                        .id(i)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .frame(height: 54)
            .onChange(of: index) { _, newValue in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
        .onTapGesture { }     // 吸收点击，避免误触发「隐藏控件」
    }

    /// 操作栏：左边已选数量，右边圆形的「选择 / 播放」
    ///
    /// 两个按钮刻意用了不同视觉：勾选按钮选中时是**白底 + 紫色勾**，只有播放按钮是紫色实心。
    /// 之前两个都是紫色实心圆并排，又重又分不清主次。
    var actionBar: some View {
        HStack {
            Text("已选 \(selectedItems.count) 张")
                .font(.footnote)
                .foregroundColor(.primary)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            HStack(spacing: 12) {
                selectButton
                if !selectedItems.isEmpty {
                    playButton
                }
            }
        }
        .padding(.horizontal, 10)
    }

    /// 勾选当前这张。视觉上跟视频控制条统一：半透明白底，不用紫色。
    /// 用 `checkmark.circle.fill / circle` 这组图标表达开关语义，
    /// 已选中时背景略微提亮，靠图标形状 + 浓度区分状态。
    var selectButton: some View {
        Button(action: toggleSelection) {
            Image(systemName: currentSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
    }

    var playButton: some View {
        Button(action: onPlay) {
            Image(systemName: "play.fill")
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
    }

    func toggleSelection() {
        guard let id = currentID else { return }
        if selectedItems.contains(id) { selectedItems.remove(id) }
        else { selectedItems.insert(id) }
    }
}

// MARK: - 视频画面（无控件）

/// 只负责显示视频画面：把 `AVPlayerLayer` 作为 UIView 的底层 layer。
///
/// 之所以不用 SwiftUI 的 `VideoPlayer`，是因为它包装的是 `AVPlayerViewController`，
/// 会强制带上那套「后退 10 秒 / 暂停 / 前进 10 秒」的标准控件，而且无法隐藏。
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
        // 不接收触摸：否则这一层会吃掉手势，导致上方按钮时灵时不灵
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 查看器里的视频页：纯画面 + 一条细进度条，模仿系统相册的观感。
///
/// ⚠️ 关键点：`TabView` 的 page 样式会**预加载相邻页**，如果一 `onAppear` 就开始播放，
/// 你还在看第 2 张照片时就会听到第 3 张视频的声音。
/// 所以只有 `isCurrent == true`（这一页真的是当前页）时才加载和播放。
struct ViewerVideoView: View {
    let assetId: String
    let isCurrent: Bool
    let showUI: Bool

    @State private var player: AVPlayer?
    @State private var started = false
    @State private var failed = false
    /// 用 @State 而不是直接用 isCurrent：异步加载回来时要读到"此刻"的状态，
    /// 闭包捕获的 isCurrent 只反映创建时的值。
    @State private var active = false

    @State private var progress: Double = 0
    @State private var duration: Double = 0
    @State private var isPlaying = false
    /// 「播放到结尾」必须和「用户主动暂停」区分开
    @State private var ended = false
    @State private var isMuted = false
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    /// 手指按在进度条上时不要接受定时器的更新
    @State private var scrubbing = false

    var body: some View {
        ZStack {
            Color.black
            if let player {
                PlayerLayerView(player: player)
            } else if failed {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle).foregroundColor(.secondary)
                    Text("无法播放这个视频").font(.footnote).foregroundColor(.secondary)
                }
            } else {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .bottom) {
            if showUI, player != nil, duration > 0 {
                controls
                    .padding(.bottom, 128)     // 让位给下方的胶片带 + 操作栏
                    .transition(.opacity)
            }
        }
        .onAppear {
            active = isCurrent
            if isCurrent { load() }
        }
        .onDisappear { teardown() }
        .onChange(of: isCurrent) { _, current in
            active = current
            if current {
                if player == nil { load() } else { resume() }
            } else {
                player?.pause()
                isPlaying = false
            }
        }
    }

    /// 播放/暂停 + 粗进度条（可拖）+ 静音，胶囊底（模仿系统相册的查看器控制条）
    var controls: some View {
        HStack(spacing: 12) {
            Button(action: togglePlay) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 26)
            }
            .buttonStyle(.plain)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.28)).frame(height: 5)
                    Capsule().fill(.white.opacity(0.95))
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, progress))), height: 5)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            // 拖动中只更新 UI，松手才 seek。
                            // 每帧都调 seek 会把 AVPlayer 卡死，之后视频就播不动了。
                            scrubbing = true
                            progress = min(1, max(0, value.location.x / max(1, geo.size.width)))
                        }
                        .onEnded { value in
                            let ratio = min(1, max(0, value.location.x / max(1, geo.size.width)))
                            progress = ratio
                            scrubbing = false
                            seek(to: ratio)
                        }
                )
            }
            .frame(height: 20)

            Button(action: toggleMute) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.primary)
                    .frame(width: 26)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 10)
    }

    func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
    }

    func togglePlay() {
        guard let player else { return }
        // 以播放器的真实速率判断，而不是本地 isPlaying ——
        // 首次自动播放时本地状态可能还没同步上，第一次点击会被"吞掉"
        if player.rate > 0 {
            player.pause()
            isPlaying = false
            ended = false            // 这是主动暂停，不是播放结束
            return
        }
        // 是不是停在末尾：直接看播放位置，比依赖状态位可靠
        let position = player.currentTime().seconds
        let atEnd = duration > 0 && position.isFinite && position >= max(0, duration - 0.3)
        if atEnd {
            ended = false
            progress = 0
            player.seek(to: .zero) { _ in
                DispatchQueue.main.async { if active { player.play() } }
            }
        } else {
            player.play()
        }
        isPlaying = true
    }

    func resume() {
        guard let player else { return }
        let position = player.currentTime().seconds
        let atEnd = duration > 0 && position.isFinite && position >= max(0, duration - 0.3)
        if atEnd {
            // 滑走前已经播完，滑回来时从头开始，否则 play() 是无效的
            ended = false
            player.seek(to: .zero) { _ in
                DispatchQueue.main.async { if active { player.play() } }
            }
        } else {
            player.play()
        }
        isPlaying = true
    }

    func seek(to ratio: Double) {
        guard let player, duration > 0 else { return }
        let target = CMTime(seconds: ratio * duration, preferredTimescale: 600)
        // 不要用 .zero 容差：精确 seek 对大文件 / iCloud 视频会明显卡顿
        let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
        // 正在播、或者刚播完（用户拖动就是想接着看）—— 都应该恢复播放；
        // 只有「用户主动暂停」的情况才保持暂停
        let shouldResume = isPlaying || ended
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            DispatchQueue.main.async {
                guard active else { return }
                if shouldResume {
                    player.play()
                    isPlaying = true
                    ended = false
                }
            }
        }
    }

    func load() {
        guard !started else { return }
        started = true

        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = result.firstObject else { failed = true; return }

        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .automatic

        PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) { item, _ in
            DispatchQueue.main.async {
                guard let item else { failed = true; return }
                let p = AVPlayer(playerItem: item)
                player = p
                observe(p)
                if active { p.play(); isPlaying = true }   // 加载期间如果已经滑走，就不要出声
            }
        }
    }

    /// 每 0.1 秒刷新一次进度条
    func observe(_ p: AVPlayer) {
        if let timeObserver { p.removeTimeObserver(timeObserver) }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            guard active, !scrubbing else { return }   // 拖动中不要覆盖用户拖出来的位置
            let current = time.seconds
            let total = p.currentItem?.duration.seconds ?? 0
            if total.isFinite, total > 0 {
                duration = total
                if current.isFinite { progress = min(1, max(0, current / total)) }
            }
            // 用播放器的真实速率校正按钮图标，避免本地状态和实际不同步
            let playing = p.rate > 0
            if isPlaying != playing { isPlaying = playing }
        }

        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main
        ) { _ in
            guard active else { return }
            isPlaying = false
            ended = true          // 记住这是「播完」，而不是「用户主动暂停」
        }
    }

    func teardown() {
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        started = false
        active = false
        isPlaying = false
        ended = false
        scrubbing = false
        progress = 0
        duration = 0
    }
}

// MARK: - Player
struct SlideShowPlayer: View {
    let items: [MediaItem]; let duration: Double; let playMode: Int; let loopMode: Int
    let onExit: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var idx = 0; @State private var order: [Int] = []
    @State private var paused = false
    @State private var showUI = true
    @State private var player: AVPlayer?
    // 换页时的交叉淡化：新图解码是异步的，直接换会先露出一帧黑底。
    // 所以把上一张留在底层淡出，新图在上面淡入，整个过程都有画面。
    @State private var outgoingItem: MediaItem?
    @State private var outgoingOpacity: Double = 0
    @State private var incomingOpacity: Double = 1
    /// 淡出层的清理任务。用 Task 而不是 asyncAfter，播放器退出时能取消，
    /// 不会往已经销毁的视图里写状态。
    @State private var fadeTask: Task<Void, Never>?
    // 进度用「本段开始的时刻 + 之前累计的秒数」计算，而不是把 0.05 当 tick 累加。
    // 主线程忙碌（解码大图、创建 AVPlayer）时 Timer 会丢帧，按 tick 计数会让实际停留时间明显长于设定值。
    @State private var startTime = Date()
    @State private var accumulated: Double = 0
    @State private var timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // 淡出层用全屏等比渲染，不能用缩略图（那是正方形裁剪，拉伸会变形）
            if let outgoing = outgoingItem {
                Group {
                    if outgoing.type == .video {
                        // 不能同时跑两个 AVPlayer，视频页用纯黑兜底
                        Color.black
                    } else {
                        PhotoView(assetId: outgoing.assetId)
                    }
                }
                .opacity(outgoingOpacity)
                .allowsHitTesting(false)
            }

            contentView
                .id(idx)
                .opacity(incomingOpacity)
                // 点画面切换控件 —— 挂在内容上而不是外层容器，
                // 否则会抢走顶部返回按钮和居中按钮的点击
                .contentShape(Rectangle())
                .onTapGesture { showUI.toggle() }

            // 系统相册那种：画面正中一个圆形播放/暂停按钮，不叠进度条
            if showUI, !order.isEmpty, idx < order.count {
                Button(action: togglePause) {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(width: 68, height: 68)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
            }

            if showUI {
                topBar
            }
        }
        // 换页只做动画，控件显隐不受影响
        .gesture(
            DragGesture().onEnded { v in
                if abs(v.translation.width) > 80 {
                    if v.translation.width < 0 { next() } else { prev() }
                }
            }
        )
        .onAppear { start() }
        .onReceive(timer) { _ in tick() }
        .onDisappear {
            player?.pause()
            fadeTask?.cancel()
        }
        .onChange(of: scenePhase) { _, phase in
            // 从后台/锁屏回来时按真实时间算会瞬间超时跳到下一张，这里重新起算当前这张
            if phase == .active { startTime = Date() }
        }
        .onChange(of: idx) { _, newValue in
            showUI = true
            // 视频页保持控件可见 —— 用户需要随时能点到返回键和暂停按钮；
            // 照片页仍然 3 秒后淡出，点画面可唤回
            let isVideo = newValue < order.count && order[newValue] < items.count
                && items[order[newValue]].type == .video
            if !isVideo {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !paused { showUI = false } }
            }
        }
    }

    @ViewBuilder var contentView: some View {
        if !order.isEmpty, idx < order.count, order[idx] < items.count {
            let item = items[order[idx]]
            if item.type == .video {
                VideoPlayerView(assetId: item.assetId, player: $player, onEnd: next)
            } else {
                PhotoView(assetId: item.assetId)
            }
        }
    }

    var topBar: some View {
        VStack {
            HStack {
                // 返回放左上角，跟系统相册和查看器保持一致
                Button(action: onExit) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.black)
                        .frame(width: 38, height: 38)
                        .background(Color.white, in: Circle())
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())

                Spacer()

                Text("\(idx+1) / \(order.count)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.black)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.white, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            Spacer()
        }
    }

    var elapsedSeconds: Double { accumulated + Date().timeIntervalSince(startTime) }

    func tick() {
        guard !paused, !order.isEmpty, idx < order.count, order[idx] < items.count else { return }
        if items[order[idx]].type == .video { return }
        if elapsedSeconds >= duration { next() }
    }

    func togglePause() {
        if paused {
            startTime = Date()                              // 恢复：从现在重新计时
            paused = false
            player?.play()                                  // 视频也跟着继续
        } else {
            accumulated += Date().timeIntervalSince(startTime)
            paused = true
            player?.pause()                                 // 视频也跟着暂停
        }
    }

    func resetCountdown() { accumulated = 0; startTime = Date() }

    func start() { order = Array(0..<items.count); if playMode == 1 { order.shuffle() }; idx = 0; resetCountdown() }
    func next() { go(idx+1) }
    func prev() { go(idx > 0 ? idx-1 : (loopMode == 0 ? order.count-1 : idx)) }
    func go(_ i: Int) {
        player?.pause(); player = nil
        var target = i
        if target >= order.count {
            if loopMode == 0 { if playMode == 1 { order.shuffle() }; target = 0 }
            else { onExit(); return }
        }
        // 把即将被替换掉的那张留在底层，作为淡出的底图。
        // 这一组状态必须无动画地瞬间就位，否则 SwiftUI 会把「新图从 0 开始」这个
        // 初态和后面的动画合并，淡入就看不见了。
        let hasOutgoing = idx < order.count && order[idx] < items.count && idx != target
        guard hasOutgoing else {
            idx = target
            resetCountdown()
            return
        }

        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            outgoingItem = items[order[idx]]
            outgoingOpacity = 1
            incomingOpacity = 0
            idx = target
        }
        resetCountdown()

        // 必须等下一帧再启动动画：incomingOpacity 若在同一个 run loop 里
        // 从 1 改成 0 又立刻改回 1，SwiftUI 会合并成「一直是 1」，淡入就看不到。
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.45)) {
                outgoingOpacity = 0
                incomingOpacity = 1
            }
            fadeTask?.cancel()
            fadeTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                outgoingItem = nil
            }
        }
    }
}

// MARK: - Lazy Photo Loader
struct PhotoView: View {
    let assetId: String
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geo in
            Group {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    Color.black
                }
            }
            .task(id: geo.size) { await load(viewSize: geo.size) }
        }
    }

    /// 按视图的真实像素尺寸请求图片：不再依赖已废弃的 UIScreen.main，
    /// 也不再固定请求「屏幕 × 2」那么大的图。
    func load(viewSize: CGSize) async {
        guard viewSize.width > 0, viewSize.height > 0 else { return }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = result.firstObject else { return }

        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.isSynchronous = false

        let target = CGSize(width: viewSize.width * displayScale, height: viewSize.height * displayScale)
        let loaded: UIImage? = await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: asset, targetSize: target,
                                                  contentMode: .aspectFit, options: opts) { img, info in
                // highQualityFormat 只回调一次最终结果，这里再挡一层 degraded 以防万一
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                continuation.resume(returning: img)
            }
        }
        if !Task.isCancelled { image = loaded }
    }
}

// MARK: - Video Player (iCloud streaming)
struct VideoPlayerView: View {
    let assetId: String
    @Binding var player: AVPlayer?
    let onEnd: () -> Void
    /// onEnd 只允许触发一次：通知、加载失败、兜底超时三条路径都可能调它，
    /// 重复调用会让播放器一次跳过多个媒体。
    @State private var ended = false
    @State private var isActive = true
    @State private var hasStartedLoading = false
    @State private var observerTokens: [NSObjectProtocol] = []
    @State private var timeoutWork: DispatchWorkItem?

    var body: some View {
        ZStack {
            Color.black
            if let player {
                PlayerLayerView(player: player)
            }
        }
        .onAppear { isActive = true; load() }
        .onDisappear { isActive = false; teardown() }
    }

    func finish() {
        guard !ended else { return }
        ended = true
        onEnd()
    }

    /// 取消兜底定时器并移除全部通知观察者，否则每次切视频都会泄漏一份，
    /// 且同一个 AVPlayerItem 被重复注册会导致结束事件回调多次。
    func teardown() {
        timeoutWork?.cancel()
        timeoutWork = nil
        observerTokens.forEach { NotificationCenter.default.removeObserver($0) }
        observerTokens.removeAll()
        player?.pause()
    }

    func load() {
        guard !hasStartedLoading else { return }
        hasStartedLoading = true

        let result = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = result.firstObject else { finish(); return }

        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .automatic

        let work = DispatchWorkItem { if player == nil { finish() } }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)

        PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) { playerItem, _ in
            DispatchQueue.main.async {
                guard isActive, !ended else { return }
                work.cancel()
                guard let pi = playerItem else { finish(); return }

                let names: [Notification.Name] = [.AVPlayerItemDidPlayToEndTime, .AVPlayerItemFailedToPlayToEndTime]
                observerTokens = names.map { name in
                    NotificationCenter.default.addObserver(forName: name, object: pi, queue: .main) { _ in finish() }
                }
                let p = AVPlayer(playerItem: pi)
                self.player = p
                p.play()
            }
        }
    }
}
