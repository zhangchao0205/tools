import SwiftUI
import Photos
import AVKit
import PhotosUI
import UIKit
import Combine
import UniformTypeIdentifiers
import ImageIO
import LinkPresentation

@main
struct SlideShowApp: App {
    init() {
        // 上次运行若在导出/分享中途被杀掉，tmp 里会留一份完整副本（可能是几百 MB 的视频）。
        // 这里清掉 60 秒前的残留：不能传 0 —— 冷启动的清理是异步的，
        // 万一用户一起来就点分享，会把刚建好的导出目录一起删掉。
        // 上一个进程留下的目录，修改时间必然早于 60 秒前；极端情况下没清掉的，下次再来。
        DispatchQueue.global(qos: .utility).async {
            AlbumContent.purgeStaleExports(olderThan: 60)
        }
    }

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
    /// 拍摄时间。日期视图靠它分组，缺了就落到「未知日期」那一组。
    var date: Date? = nil
    /// 视频时长（秒）。照片和实况恒为 0 —— 网格里视频要在左下角显示「0:12」这种时长，
    /// 跟系统相册一致；照片和实况那里不显示任何东西。
    var duration: Double = 0
    enum MediaType { case photo, video, livePhoto }
}

/// 照片网格的两种展示方式。
/// 早先还做过一档「普通视图」（2pt 细缝平铺），但缝太细、跟无缝铺满看不出区别，
/// 和「日期视图」也容易混，索性去掉，只留差异明显的两种。
enum GridViewMode: String, CaseIterable, Identifiable {
    /// 不分组的完整列表，缩略图贴边无缝铺满
    case immersive
    /// 按拍摄日期分组，每组一个吸顶标题
    case date

    var id: String { rawValue }

    var title: String {
        switch self {
        case .immersive: return "全部照片"
        case .date:      return "按日期"
        }
    }

    var icon: String {
        switch self {
        case .immersive: return "rectangle.fill"
        case .date:      return "calendar"
        }
    }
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
        // 缓存键必须带上请求尺寸。同一张图会在三个尺度上被取：
        // 网格（约 384px）、查看器胶片带（约 138px）、相簿封面（900px）。
        // 只用 assetId 做键的话，先进缓存的那一档会覆盖其他档 ——
        // 典型现象是先进相簿网格（384px）再返回相簿列表，封面命中 384px，糊得很明显。
        // 尺寸取整到像素：targetSize 本身就是像素值，取整只是避免浮点差异把同一档拆成两份。
        let key = "\(assetId)@\(Int(targetSize.width.rounded()))x\(Int(targetSize.height.rounded()))"
        if let image = cache.object(forKey: key as NSString) { completion(image); return }

        // 同一张图、同一尺寸被多个 cell 同时请求时只发起一次，其余排队等结果
        lock.lock()
        if pending[key] != nil {
            pending[key]?.append(completion)
            lock.unlock()
            return
        }
        pending[key] = [completion]
        lock.unlock()

        // 兜底超时：iCloud 图在弱网下可能既不回最终图也不报错。
        // 没有这道保险的话 pending 会永久残留，调用方的 continuation 也就永不 resume。
        let timeout = DispatchWorkItem { [weak self] in self?.finish(key: key, image: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)

        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else {
            timeout.cancel()
            finish(key: key, image: nil)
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
                self?.finish(key: key, image: nil)
                return
            }
            // opportunistic 模式会先回一张低清图，只在拿到最终结果时收工
            if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
            timeout.cancel()
            self?.finish(key: key, image: image)
        }
    }

    private func finish(key: String, image: UIImage?) {
        if let image {
            let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            cache.setObject(image, forKey: key as NSString, cost: cost)
        }
        lock.lock()
        let waiters = pending.removeValue(forKey: key) ?? []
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
            // 取不到图（iCloud 没下完 / 20 秒兜底超时）时自动重试几次。
            // 之前 nil 就是永久的灰块：.task 的 id 只在 assetId 或 side 变化时才重跑，
            // 用户不旋转、不退出重进，那张格子就一直是灰的。
            for attempt in 0..<3 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if Task.isCancelled { return }
                }
                let loaded: UIImage? = await withCheckedContinuation { continuation in
                    ThumbnailLoader.shared.load(assetId: item.assetId,
                                                targetSize: CGSize(width: pixels, height: pixels)) { img in
                        continuation.resume(returning: img)
                    }
                }
                if Task.isCancelled { return }
                if let loaded {
                    image = loaded
                    return
                }
            }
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
                            // 撑满整个格子，并把整块矩形显式声明成热区。
                            // 只靠卡片自身的绘制范围响应点击时：卡片宽度若比列宽窄，
                            // 格子右边就会留出一条点不到的空隙 —— 它和列间距看起来一模一样，
                            // 点偏一点就落到隔壁相簿上了。
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AlbumPressStyle())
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

    /// 网格显示方式。UIKit 导航栏和 SwiftUI 网格都要读，所以放在这里共享。
    /// 存进 UserDefaults，下次进相册还保持上次选的那一档。
    @Published var viewMode: GridViewMode {
        didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: Self.viewModeKey) }
    }

    /// 时间排序方向。放在这里是因为它现在挂在**导航栏的「视图」菜单**里，
    /// UIKit 那一层也要能改；SwiftUI 网格通过 onChange 重新加载。
    ///
    /// `true` = 新→旧（默认，和系统相册一致：最新的在最上面），
    /// `false` = 旧→新（最旧的在最上面）。整条时间轴统一跟着它走，
    /// 包括日期分组的先后和组内顺序，不再有第二个维度。
    @Published var sortReversed = true

    private static let viewModeKey = "albumGridViewMode"

    init() {
        // 首次进入默认「日期视图」—— 按天分组比一大片平铺更好找照片
        let saved = UserDefaults.standard.string(forKey: Self.viewModeKey) ?? ""
        viewMode = GridViewMode(rawValue: saved) ?? .date
    }
}

struct AlbumDetailView: UIViewControllerRepresentable {
    let album: Album
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    /// 右上角「视图」按钮的下拉菜单：两档视图 + 两个排序方向，当前项打勾。
    ///
    /// **必须用 `UIDeferredMenuElement.uncached`**：菜单如果一次性构建好交给
    /// `barButtonItem.menu`，之后状态变了它不会重建 —— 表现就是排序已经切换、
    /// 列表顺序也变了，但菜单里的勾还留在旧项上，非常容易误解。
    /// deferred 元素每次弹出时都会重新调闭包，勾选状态永远是实时的。
    private static func makeViewMenu(selection: AlbumSelectionModel) -> UIMenu {
        UIMenu(title: "视图", children: [
            UIDeferredMenuElement.uncached { completion in
                completion(Self.viewMenuChildren(selection: selection))
            }
        ])
    }

    /// 每次弹出时现算的菜单项：当前视图档、当前排序方向各自打勾。
    private static func viewMenuChildren(selection: AlbumSelectionModel) -> [UIMenuElement] {
        let viewActions = GridViewMode.allCases.map { mode in
            UIAction(
                title: mode.title,
                image: UIImage(systemName: mode.icon),
                state: selection.viewMode == mode ? .on : .off
            ) { _ in
                selection.viewMode = mode
            }
        }
        let sortActions = [
            UIAction(title: "旧→新", image: UIImage(systemName: "arrow.up"),
                     state: selection.sortReversed ? .off : .on) { _ in
                selection.sortReversed = false
            },
            UIAction(title: "新→旧", image: UIImage(systemName: "arrow.down"),
                     state: selection.sortReversed ? .on : .off) { _ in
                selection.sortReversed = true
            }
        ]
        return viewActions + [UIMenu(title: "排序", children: sortActions)]
    }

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

        // 右上角「视图」：点开两档（全部照片 / 按日期），当前档打勾。
        // 用文字而不是纯图标 —— 图标一旦解析不出来按钮就是一片空白，看着像没加；
        // 文字按钮在任何系统版本下都稳定可见。
        let viewItem = UIBarButtonItem(
            title: "视图",
            style: .plain,
            target: nil,
            action: nil
        )
        viewItem.menu = Self.makeViewMenu(selection: selection)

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
        // viewItem 在左、选择在右，跟系统相册的按钮顺序一致
        host.navigationItem.rightBarButtonItems = [selectItem, viewItem]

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
                        host.navigationItem.rightBarButtonItems = [selectItem, viewItem]
                    }
                }

        // 档位变化后换掉图标、重建菜单 —— UIMenu 的勾选状态在创建时就固定了，只能重建
        context.coordinator.viewModeCancellable = selection.$viewMode
            .receive(on: RunLoop.main)
            .dropFirst()
            .sink { _ in
                // 文字按钮不用换图标，只需重建菜单让打勾跟着走
                viewItem.menu = Self.makeViewMenu(selection: selection)
            }
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject {
        private let onDismiss: () -> Void
        var selection: AlbumSelectionModel?
        var cancellable: AnyCancellable?
        var viewModeCancellable: AnyCancellable?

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

/// 相簿卡片的按压反馈：轻微缩小 + 变暗，跟系统相册点卡片的观感一致。
/// 之前用 `.plain`，点下去完全没有任何反馈。
struct AlbumPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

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
        // 卡片必须和格子同宽。VStack 默认会收缩到子视图的理想宽度，
        // 一旦比格子窄，右侧就空出一条点不到的区域 —— 它和列间距在视觉上无法区分，
        // 点偏一点就会落到隔壁相簿上。
        .frame(maxWidth: .infinity, alignment: .leading)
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
/// 直接把要播的列表和播放参数都打包进来，避免依赖 `fullScreenCover` 闭包捕获 `@State` 的时序
/// —— 之前用 `isPresented:` + 闭包里读 `playItems`，拿到的是创建时的空数组，播放就黑屏了。
/// 播放参数（时长 / 顺序 / 循环）同理：只在闭包里读 `@State` 会拿到旧值，
/// 表现成「已经选了随机，首次播放却还是按顺序」，所以一起在这里快照。
struct PlaybackTarget: Identifiable {
    let id = UUID()
    let items: [MediaItem]
    let duration: Double
    let playMode: Int
    let loopMode: Int
}

/// 收集可见缩略图的位置。LazyVGrid 只渲染屏幕内的格子，
/// 所以这个字典天然只有几十个条目，画选时线性遍历足够快。
private struct CellFramePreference: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// 选择模式下的画选手势：短长按打头，然后跟着手指拖。
///
/// 为什么不直接用 `DragGesture(minimumDistance: 0)`：那会让每个格子都变成
/// 一个立即响应的拖拽手势，ScrollView 再也收不到滚动事件，整个网格就滚不动了。
/// 用长按做前置条件后，直接滑动（长按还没成立手指就移开了）仍然归 ScrollView，
/// 只有「按住再拖」才是画选 —— 这也是系统相册的手感。
///
/// 用 `simultaneousGesture` 而不是 `gesture`：后者会把点击完全吃掉，
/// 表现成选择模式下点格子没反应（只能靠长按）。前者让点击和长按各走各的。
private struct SelectionDragModifier: ViewModifier {
    let enabled: Bool
    let space: String
    let itemID: UUID
    let onBegin: (UUID) -> Void
    let onChange: (CGPoint) -> Void
    let onEnd: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.simultaneousGesture(
                // 0.10s / 32pt：按下几乎立刻就进入画选，手感接近系统相册；
                // 真正在滚动时抬升速度远超 32pt/0.10s，长按会失败，事件仍归 ScrollView
                LongPressGesture(minimumDuration: 0.10, maximumDistance: 32)
                    .sequenced(before: DragGesture(minimumDistance: 0,
                                                   coordinateSpace: .named(space)))
                    .onChanged { value in
                        switch value {
                        case .first(true):
                            // 长按刚成立、手指还没动：先把起点选上，
                            // 这样"按住不动再抬手"也等于点选了一张
                            onBegin(itemID)
                        case .second(true, let drag?):
                            onBegin(itemID)      // 内部会忽略重复调用
                            onChange(drag.location)
                        default:
                            break
                        }
                    }
                    .onEnded { _ in onEnd() }
            )
        } else {
            content
        }
    }
}

struct AlbumContent: View {
    let album: Album
    @State private var mediaItems: [MediaItem] = []
    @State private var duration: Double = 3
    @State private var playMode = 0
    @State private var loopMode = 0
    // 选择模式下点齿轮弹出的「播放设置」面板
    @State private var showPlaySettings = false
    @State private var loading = false
    // 删除进行中：避免连点触发第二次删除请求
    @State private var deleting = false
    // 删除失败时的提示文案（nil 表示不显示）
    @State private var deleteError: String?
    // 批量修正日期：进行中状态 + 结果提示
    @State private var fixingDates = false
    @State private var fixDatesMessage: String?
    // 分享：导出中的状态、失败提示
    @State private var exporting = false
    @State private var shareError: String?
    // 分享流程。**只用一个 sheet** 承载两段：先（可选）系统选择器，再分享面板。
    //
    // 之前是 `showShareSheet` + `showSystemPicker` 两个 `.sheet` 挂在同一个视图上，
    // 结果第二个关掉之后第一个再也弹不出来 —— 在系统相册里勾好照片点「添加」，
    // 分享面板凭空消失（不报错，就是不出来）。合成一个就绕开了这个坑。
    @State private var shareFlowShown = false
    @State private var shareStage: ShareStage = .share
    @State private var pendingPickerIds: [String] = []
    @State private var pendingShareItems: [Any] = []
    // 进入播放时快照一次的播放列表，避免每次 body 重算都重新 filter 整本相册
    @State private var playback: PlaybackTarget?
    // 点缩略图 → 全屏查看（可左右滑动），勾选在查看器底部做
    @State private var viewerTarget: ViewerTarget?
    // 查看器里删过图：等它收起后再重载网格。
    // 不能删完立刻重载 —— 重载会给所有条目重新生成 UUID，
    // 而查看器里的勾选、胶片带还按旧 UUID 走，当场重载会让它们全部失配。
    @State private var viewerDeletedSomething = false
    // 网格里的勾选：长按任意缩略图可直接切换勾选；也可以点右上角「选择」进入选择模式
    @ObservedObject var selection: AlbumSelectionModel

    // MARK: 滑动多选（选择模式下按住拖过一串缩略图，像系统相册那样）

    /// 可见格子的位置。LazyVGrid 只渲染屏幕上看得见的格子，所以这里也只会有那一批，
    /// 判断「手指落在哪一格」时遍历几十个条目就够，不需要额外算行列号。
    @State private var cellFrames: [UUID: CGRect] = [:]
    /// 是否正在画选。和 `dragAnchorID` 分开：起点格子可能被 LazyVGrid 回收，
    /// 那时 anchor 没了但手指还在拖，画选必须继续。
    @State private var dragActive = false
    /// 这次拖动的起点格子。仅用于「起点格卸载」和重复回调的判断。
    @State private var dragAnchorID: UUID?
    /// 本次拖拽里已经被翻转过的格子 → 翻转前的状态。
    ///
    /// 画选的语义是「路径扫过的格子翻转一次」：起点未选就选中、起点已选就取消。
    /// 手指沿原路划回去时，这些格子会被再翻转一次、恢复原状 ——
    /// 这就是系统相册那种「划回去就撤销」的手感。
    /// 划回起点之前的位置会再次翻转，所以来来回回也能反复切换。
    @State private var dragVisited: [UUID: Bool] = [:]
    /// 长按已经接管了本次触摸：随后的 .onTapGesture 要忽略，否则刚选上的又被点掉
    @State private var suppressNextTap = false
    /// 上一次画选结束的时刻。`suppressNextTap` 只在手指刚抬起那一瞬间有效，
    /// 隔了几秒的正常点击不能被它吞掉，靠这个时间戳兜底。
    @State private var dragEndTime = Date.distantPast
    /// 在这个时刻之前不要开始画选。
    /// 普通模式长按 0.35s 会进入选择模式并选中那张，可手指这时还按在屏幕上，
    /// 画选手势一旦挂上就会立刻再翻转一次、把刚选上的取消掉 —— 用这个窗口挡掉。
    @State private var dragBlockedUntil = Date.distantPast
    /// 上一次采样到的格子，用来把两次采样之间的路径补齐（手指快滑时事件很稀疏）
    @State private var dragLastHitID: UUID?
    /// 当前手指位置。自动滚动时手指不动、内容在动，要用它重新判断手指下面是哪一格
    @State private var dragPoint: CGPoint?
    /// 自动滚动：拖到上下边缘时继续滚，不然选不到屏幕外
    @State private var autoScrollDirection = 0
    @State private var autoScrollTask: Task<Void, Never>?
    /// ScrollViewProxy 存一份，自动滚动要用。SwiftUI 没有别的办法在手势回调里拿到它。
    @State private var scrollProxy: ScrollViewProxy?

    /// 网格的坐标空间名。手势位置和各格 frame 都在这个空间里比，才不会因为滚动而错位。
    static let gridSpace = "albumGrid"

    /// 选择模式下的滑动多选（画选）。
    ///
    /// **默认关闭。** 受 SwiftUI 限制，画选必须先按住约 0.1 秒才能启动
    /// （立即响应的拖拽手势会把 ScrollView 的滚动彻底抢走），手感始终比系统相册差一截。
    /// 与其留着这个半吊子的交互干扰「点击单选」，不如先收起来。
    ///
    /// 下面的实现是完整的（含反向划回撤销、边缘自动滚动），想再试把它改成 `true` 即可。
    static let enableDragSelection = false

    var body: some View {
        // 底栏做成悬浮玻璃层：内容垫在下面，滚动时能从毛玻璃里透出来。
        // 只有选择模式才显示 —— 浏览时底部留空，让照片多占一块地方。
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if !mediaItems.isEmpty { subtitleRow }
                if mediaItems.isEmpty { emptyView } else { gridView }
            }
            if selection.selectingMode {
                bottomBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: selection.selectingMode)
        // 「选择」按钮在导航栏右上角。只在退出选择模式时清空勾选 ——
        // 进入时清空会和长按勾选的第一个项目抢时序（onChange 是下一帧才跑）。
        .onChange(of: selection.selectingMode) { _, on in
            if !on {
                selection.selectedItems = []
                endDrag()          // 退出选择模式时把画选状态和自动滚动一并收掉
            }
        }
        .task { loadAssets() }
        // 删除失败（权限、iCloud 同步中、资产已不存在等）时给个明确提示，
        // 不要静默失败——用户会以为删掉了
        .alert("删除失败", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("好", role: .cancel) { deleteError = nil }
        } message: {
            Text(deleteError ?? "")
        }
        .alert("分享失败", isPresented: Binding(
            get: { shareError != nil },
            set: { if !$0 { shareError = nil } }
        )) {
            Button("好", role: .cancel) { shareError = nil }
        } message: {
            Text(shareError ?? "")
        }
        .alert("修正日期", isPresented: Binding(
            get: { fixDatesMessage != nil },
            set: { if !$0 { fixDatesMessage = nil } }
        )) {
            Button("好", role: .cancel) { fixDatesMessage = nil }
        } message: {
            Text(fixDatesMessage ?? "")
        }
        .sheet(isPresented: $shareFlowShown) {
            if shareStage == .picker {
                SystemPhotoPicker(assetIds: pendingPickerIds) { providers in
                    // 先收起选择器，等它的 dismiss 动画走完再弹分享面板。
                    // 同一个 sheet 关掉马上重开也要留这点时间，否则系统会把
                    // 紧接着的 present 直接忽略（不报错，就是不出来）。
                    shareFlowShown = false
                    guard !providers.isEmpty else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        pendingShareItems = providers
                        shareStage = .share
                        shareFlowShown = true
                    }
                }
            } else {
                ShareSheet(items: pendingShareItems)
            }
        }
        .sheet(isPresented: $showPlaySettings) {
            PlaySettingsView(duration: $duration, playMode: $playMode, loopMode: $loopMode)
        }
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
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        // 先按当前勾选把播放列表快照出来，再刷新网格 ——
                        // 顺序反了的话 loadAssets 会清空勾选，就一张也播不了
                        startPlaying()
                        refreshAfterViewerDelete()
                    }
                },
                onDelete: { item, completion in
                    Self.deleteAssets(assetIds: [item.assetId]) { ok, message in
                        if ok { viewerDeletedSomething = true }
                        completion(ok, message)
                    }
                },
                onFixedDate: {
                    // 修正日期 = 删旧图 + 加新图，收起后重载网格才能反映变化
                    viewerDeletedSomething = true
                },
                onDismiss: {
                    viewerTarget = nil
                    refreshAfterViewerDelete()
                }
            )
        }
        // 幻灯片用全屏覆盖显示：它不在导航栈里，导航栏自然不会出现。
        // 用 `item:` 而不是 `isPresented:` —— 播放列表和播放参数都跟着 item 一起传进去，
        // 不依赖闭包捕获 @State 的时序（那样会拿到旧值：空数组导致黑屏，或 playMode
        // 还是默认的「顺序」导致选了随机却按顺序播）。
        .fullScreenCover(item: $playback) { target in
            SlideShowPlayer(
                items: target.items,
                duration: target.duration, playMode: target.playMode, loopMode: target.loopMode,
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

    // MARK: - 网格

    /// 按天分组后的一段。`entries` 保留全局下标 —— 点进查看器要用它定位到
    /// `mediaItems` 里的原始位置，分组后直接拿组内下标会错位。
    struct DaySection: Identifiable {
        let id: Date
        let entries: [DayEntry]
    }

    /// 分组里的一个格子。单独包一层是为了拿到稳定的 `Identifiable` ——
    /// Swift 的 key path 不能指向元组元素，`ForEach` 没法直接用 (index, item) 元组。
    struct DayEntry: Identifiable {
        let id: UUID
        let index: Int
        let item: MediaItem
    }

    /// 把当前顺序的 `mediaItems` 切成连续的日块。列表已经按拍摄时间排好，
    /// 顺序扫一遍、日期一变就开新组即可，不用重新排序。
    var daySections: [DaySection] {
        var result: [DaySection] = []
        var currentDay: Date?
        var bucket: [DayEntry] = []

        for (idx, item) in mediaItems.enumerated() {
            // 拿不到拍摄时间的（极少见）统一归到「未知日期」
            let day = item.date.map { Calendar.current.startOfDay(for: $0) } ?? Date.distantPast
            let entry = DayEntry(id: item.id, index: idx, item: item)
            if day != currentDay {
                if let currentDay, !bucket.isEmpty {
                    result.append(DaySection(id: currentDay, entries: bucket))
                }
                currentDay = day
                bucket = [entry]
            } else {
                bucket.append(entry)
            }
        }
        if let currentDay, !bucket.isEmpty {
            result.append(DaySection(id: currentDay, entries: bucket))
        }
        return result
    }

    /// 日期视图真正用于渲染的分组顺序：**完全跟着排序方向走**，不再做任何补偿。
    ///
    /// 这里踩过一个坑：之前为了「一进来就能看到最新照片」，不管排序方向如何都把组序
    /// 倒过来，结果变成两个维度缠在一起 —— 组间永远最新在上、只有组内顺序变，
    /// 用户切「旧→新」时几乎看不出变化，还以为没生效，得再点一次才对上。
    ///
    /// 现在语义统一成一条时间轴：
    /// - **新→旧**（默认）：最新的一天在最上面，组内从晚到早；
    /// - **旧→新**：最旧的一天在最上面，组内从早到晚。
    ///
    /// `mediaItems` 在 `loadAssets` 里就按 `sortReversed` 取好了顺序，
    /// 直接顺着切组即可，组序和组内会自动一致。
    var displaySections: [DaySection] {
        daySections
    }

    /// 组标题：今天 / 昨天 / 10月24日，跨年的补上年份
    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    static let yearDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    static func dayTitle(_ day: Date) -> String {
        if day == .distantPast { return "未知日期" }
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "今天" }
        if cal.isDateInYesterday(day) { return "昨天" }
        if cal.component(.year, from: day) == cal.component(.year, from: Date()) {
            return dayFormatter.string(from: day)
        }
        return yearDayFormatter.string(from: day)
    }

    var gridView: some View {
        // 列宽自己算出来、再显式固定给每个 cell：`GridItem(.adaptive)` 只保证列宽一致，
        // 无法让 cell 知道自己有多宽，而 cell 的方形尺寸必须由外部决定（见 MediaThumbnailView）。
        GeometryReader { geo in
            let mode = selection.viewMode
            // 全部照片贴边无缝，缩略图连成一片；日期视图留 2pt 细缝（系统相册的观感）
            let spacing: CGFloat = mode == .immersive ? 0 : 2
            let inset: CGFloat = mode == .immersive ? 0 : 2
            // 系统相册的列数：iPhone 3 列、iPad 5 列左右，每格 120～150pt。
            // 之前固定 72pt，iPad 上会算出 10 列、每格才 65pt，密得像缩略图墙。
            // 折算成「每格最小宽度」，两种设备就都落在正确的列数上：
            // iPhone 393pt → 3 列（约 128pt/格）；iPad mini 744pt → 5 列（约 147pt/格）
            let minimum: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 140 : 118
            let usable = max(minimum, geo.size.width - inset * 2)
            let count = max(1, Int((usable + spacing) / (minimum + spacing)))
            let side = (usable - spacing * CGFloat(count - 1)) / CGFloat(count)
            let columns = Array(repeating: GridItem(.fixed(side), spacing: spacing), count: count)

            ScrollViewReader { proxy in
                ScrollView {
                    switch mode {
                    case .immersive:
                        LazyVGrid(columns: columns, spacing: 0) {
                            ForEach(Array(mediaItems.enumerated()), id: \.element.id) { idx, item in
                                thumbnailCell(item, index: idx, side: side)
                            }
                        }

                    case .date:
                        LazyVStack(alignment: .leading, spacing: 14, pinnedViews: [.sectionHeaders]) {
                            ForEach(displaySections) { section in
                                Section {
                                    LazyVGrid(columns: columns, spacing: spacing) {
                                        ForEach(section.entries) { entry in
                                            thumbnailCell(entry.item, index: entry.index, side: side)
                                        }
                                    }
                                    .padding(.horizontal, inset)
                                } header: {
                                    dayHeader(for: section)
                                }
                            }
                        }
                    }
                }
                // 给浮起来的底栏让出位置，否则滚到底时最后一排会被玻璃条压住
                .safeAreaPadding(.bottom, selection.selectingMode ? 118 : 78)
                // 手势位置和各格 frame 都换算到这个空间里，滚动了也不会错位
                .coordinateSpace(name: Self.gridSpace)
                .onPreferenceChange(CellFramePreference.self) { cellFrames = $0 }
                .onAppear {
                    scrollProxy = proxy          // 自动滚动要用，留在手势回调里拿不到
                    scrollToNewest(proxy)
                }
                .onChange(of: selection.viewMode) { _, _ in scrollToNewest(proxy) }
                // 排序方向变了必须**重新加载**：`mediaItems` 的顺序是 fetch 时就定好的，
                // 只反转数组而不重新取，组序（displaySections）和组内顺序会对不上，
                // 表现就是「切了好像没反应」。
                .onChange(of: selection.sortReversed) { _, _ in loadAssets() }
                // 数据换了一批（重新加载完成）再滚到当前排序的开头，避免用旧数据滚错位置
                .onChange(of: mediaItems.first?.id) { _, _ in scrollToNewest(proxy) }
            }
        }
    }

    /// 进相册 / 切视图 / 切排序之后，把视口对到「当前排序的开头」。
    ///
    /// 排序语义现在是统一的一条时间轴，所以两个视图都滚到各自的开头就行：
    /// - **新→旧**：开头是最新的，滚到顶部；
    /// - **旧→新**：开头是最旧的，也滚到顶部（系统相册切「最旧在前」时同样如此）。
    ///
    /// 切视图必须显式滚，否则 ScrollView 会沿用上一档的偏移量 ——
    /// 从「全部照片」拉到底再切到「日期」，会直接落在最老的那几天上。
    func scrollToNewest(_ proxy: ScrollViewProxy) {
        if selection.viewMode == .date {
            guard let top = displaySections.first?.id else { return }
            scroll(proxy, to: top, anchor: .top)
            return
        }
        guard let targetID = mediaItems.first?.id else { return }
        scroll(proxy, to: targetID, anchor: .top)
    }

    /// 滚两次：LazyVGrid / LazyVStack 首帧只创建可见的格子，
    /// 目标还在屏幕外时第一次 `scrollTo` 会静默失效（不报错也不滚）。
    /// 等布局稳定后补一次；如果第一次已经成功，第二次是原地不动，看不出来。
    func scroll<ID: Hashable>(_ proxy: ScrollViewProxy, to id: ID, anchor: UnitPoint) {
        DispatchQueue.main.async {
            proxy.scrollTo(id, anchor: anchor)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
    }

    /// 日期视图的吸顶分组标题。
    ///
    /// 选择模式下整行变成「按日期整组选」的开关：点一下把这一天全选，
    /// 已经全选的点一下全部取消，支持部分选中的中间态（显示成减号）。
    /// 一张张点太费劲时，这是最省事的批量入口。
    func dayHeader(for section: DaySection) -> some View {
        let ids = section.entries.map { $0.item.id }
        let selectedCount = ids.reduce(0) { $0 + (selection.selectedItems.contains($1) ? 1 : 0) }
        let allSelected = !ids.isEmpty && selectedCount == ids.count

        return HStack(alignment: .center, spacing: 6) {
            Text(Self.dayTitle(section.id))
                .font(.title3.weight(.semibold))
            Text("\(section.entries.count)")
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer(minLength: 0)

            if selection.selectingMode {
                HStack(spacing: 4) {
                    if selectedCount > 0 {
                        Text(allSelected ? "取消" : "全选")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.blue)
                    }
                    Image(systemName: allSelected
                          ? "checkmark.circle.fill"
                          : (selectedCount > 0 ? "minus.circle.fill" : "circle"))
                        .font(.system(size: 19))
                        .foregroundColor(selectedCount > 0 ? .blue : .secondary)
                }
                // 右侧留一点内边距，免得贴着屏幕边缘不好点
                .padding(.trailing, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        // 吸顶时必须有不透明底，否则照片会从标题下面透出来
        .background(.bar)
        // 选择模式下整行可点。非选择模式不挂手势 —— 这里本来也没有「选中」这回事
        .contentShape(Rectangle())
        .onTapGesture {
            guard selection.selectingMode else { return }
            toggleDaySelection(ids)
        }
    }

    /// 单个缩略图连同角标、勾选标记和手势。两档视图共用一份，
    /// 免得把这一长串修饰符抄三遍、改的时候漏掉一处。
    func thumbnailCell(_ item: MediaItem, index: Int, side: CGFloat) -> some View {
        MediaThumbnailView(item: item, side: side)
            // 选中时轻微压暗就行 —— 原来那圈紫色粗边框太扎眼，
            // 也跟查看器里的毛玻璃风格不搭
            .overlay {
                if selection.selectedItems.contains(item.id) {
                    Color.black.opacity(0.22)
                }
            }
            // 左下角角标：视频显示时长、实况显示 LIVE。
            // 系统相册就是左下角的白字（带一层阴影保证亮图上也看得清），
            // 之前放在左上角的圆形播放图标 / 黑色胶囊都不是系统的样子。
            .overlay(alignment: .bottomLeading) {
                if item.type == .video, item.duration > 0 {
                    Text(Self.durationText(item.duration))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .padding(5)
                } else if item.type == .livePhoto {
                    Text("LIVE")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .padding(5)
                }
            }
            // 勾选标记：右下角一个蓝色小圆（跟系统相册一致）。
            // 选择模式下**每个**格子都要有标记：未选中是白描边空心圆，
            // 选中才变蓝底白勾 —— 之前只有选中项才有标记，看不出哪些没选。
            .overlay(alignment: .bottomTrailing) {
                if selection.selectingMode {
                    if selection.selectedItems.contains(item.id) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 20, height: 20)
                            .background(Color.blue, in: Circle())
                            .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                            .padding(5)
                    } else {
                        Circle()
                            .fill(.black.opacity(0.12))
                            .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                            .frame(width: 20, height: 20)
                            .padding(5)
                    }
                }
            }
            // 普通模式：点一下 = 全屏查看；选择模式：点一下 = 勾选/取消。
            // 两种模式下长按缩略图都能直接切换勾选，不用先进模式。
            .contentShape(Rectangle())
            // 把每格的位置报上去，画选时靠它判断手指落在哪一格。
            // 只在「选择模式 + 画选开着」时采集 —— 平时浏览不需要，
            // 白白让每个格子多一层布局。
            .background {
                if Self.enableDragSelection, selection.selectingMode {
                    GeometryReader { g in
                        Color.clear.preference(
                            key: CellFramePreference.self,
                            value: [item.id: g.frame(in: .named(Self.gridSpace))]
                        )
                    }
                }
            }
            // 选择模式下的画选手势。注意不能用 `minimumDistance: 0` 的裸 DragGesture：
            // 那会把 ScrollView 的滚动彻底抢掉，几百张照片根本滚不动。
            // 用「短长按打头 + 再拖」的组合，直接滑动仍然是滚动，按住拖才是画选。
            .modifier(SelectionDragModifier(
                enabled: Self.enableDragSelection && selection.selectingMode,
                space: Self.gridSpace,
                itemID: item.id,
                onBegin: { beginDrag(from: $0) },
                onChange: { extendDrag(to: $0) },
                onEnd: { endDrag() }
            ))
            .onTapGesture {
                // 长按已经处理过这次触摸，别再点一遍把刚选上的取消掉。
                // 只拦"刚抬手"那一瞬间，隔一会儿的正常点击照常生效。
                if suppressNextTap {
                    suppressNextTap = false
                    if Date().timeIntervalSince(dragEndTime) < 0.4 { return }
                }
                if selection.selectingMode { toggleSelection(item) }
                else { viewerTarget = ViewerTarget(index: index) }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                // 选择模式里长按交给上面的画选手势，这里再来一次会把刚选上的又取消掉
                guard !selection.selectingMode else { return }
                // 手指还按着，先挡住画选手势，否则它挂上就立刻把这张又取消掉
                dragBlockedUntil = Date().addingTimeInterval(0.6)
                selection.selectingMode = true
                toggleSelection(item)
            }
            // 画选的起点格子滚出屏幕后会被 LazyVGrid 卸载。
            // 这里只清起点标记，**不结束画选** —— 手指还在拖、自动滚动还在跑，
            // 中途掐断会让「拖到边缘继续选」这件事直接失效。
            // 结束时交给手势的 onEnded；万一 onEnded 丢了，beginDrag 会自愈。
            .onDisappear {
                if dragAnchorID == item.id { dragAnchorID = nil }
            }
    }

    /// 工具栏是这次布局问题的根源：控件太多，在 iPhone 竖屏下放不下，
    /// 会把外层 VStack 撑得比屏幕还宽 —— 于是 gridView 的 GeometryReader 拿到
    /// 一个偏大的宽度，网格就溢出到屏幕外、右侧按钮也被裁掉。
    ///
    /// 用 `ViewThatFits` 让它在"单行放得下"时用单行、放不下时自动换成两行，
    /// 这样任何屏幕宽度下都不会撑宽容器。
    /// 底部悬浮条：**只选择模式才出现**。
    ///
    /// 浏览模式下不显示任何东西 —— 排序挪到了导航栏「视图」菜单里，
    /// 播放参数收在齿轮弹层里，浏览时不需要这条占着屏幕。
    /// 选择模式的操作栏：**居中一颗毛玻璃胶囊**（跟系统相册一致）。
    ///
    /// 之前中间有个 `Spacer` 把按钮推到两端 —— iPhone 竖屏还看不太出来，
    /// iPad / 横屏下整条被拉得很开，按钮散在两头很难看。
    /// 现在改成「内容决定宽度 + 整行居中」，任何宽度下都是一颗紧凑的胶囊。
    var bottomBar: some View {
        HStack(spacing: 8) {
            shareButton
            deleteButton
            fixDatesButton
            playSettingsButton
            playButton
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        // ultraThin 透得明显，滚动时能看清背后的照片轮廓；
        // 一圈极淡的白描边保证在浅色照片上也能勾出边界
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5))
        // fixedSize 让胶囊收缩到内容宽度，再 frame(maxWidth: .infinity) 在整行居中。
        // 顺序不能反：先 fixedSize 再 frame 才是"紧凑胶囊 + 居中"，
        // 反过来会先撑满整行、胶囊依旧是一条长条。
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: .infinity)
    }

    /// 打开播放设置面板的齿轮按钮。
    var playSettingsButton: some View {
        Button(action: { showPlaySettings = true }) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.primary)
                .frame(width: 34, height: 34)
                .background(Color.white, in: Circle())
        }
        .buttonStyle(.plain)
    }

    /// 分享勾选的条目。先把原图 / 原视频导出到临时目录，再交给系统分享面板 ——
    /// 这样对方收到的是原始文件，元数据和画质都不损失。
    var shareButton: some View {
        Button(action: shareSelected) {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                Text(exporting ? "导出中…" : "分享")
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.primary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Color.white, in: Capsule())
        }
        .disabled(selection.selectedItems.isEmpty || exporting)
        .opacity(selection.selectedItems.isEmpty ? 0.45 : 1)
        .buttonStyle(.plain)
    }

    /// 删除勾选的条目。点击后 PhotoKit 会再弹一次系统确认框，用户确认才真正执行，
    /// 删掉的项进「最近删除」，30 天内还能恢复。
    var deleteButton: some View {
        Button(action: deleteSelected) {
            HStack(spacing: 6) {
                Image(systemName: "trash")
                Text(deleting ? "删除中…" : "删除")
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.red)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Color.white, in: Capsule())
        }
        .disabled(selection.selectedItems.isEmpty || deleting)
        .opacity(selection.selectedItems.isEmpty ? 0.45 : 1)
        .buttonStyle(.plain)
    }

    /// 批量修正选中实况照片的拍摄日期（生成新副本并替换原图）。
    ///
    /// 做成**常驻图标按钮**：之前只在「选中项里含实况照片」时才出现，
    /// 用户没勾到实况时完全看不到入口，还以为功能没了。
    /// 现在一直在，未选中实况照片时淡显不可点。
    var fixDatesButton: some View {
        Button(action: fixSelectedDates) {
            Group {
                if fixingDates {
                    ProgressView().scaleEffect(0.75)
                } else {
                    Image(systemName: "calendar.badge.clock")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                }
            }
            .frame(width: 34, height: 34)
            .background(Color.white, in: Circle())
        }
        .disabled(selection.selectedItems.isEmpty || fixingDates)
        .opacity(selection.selectedItems.isEmpty ? 0.35 : 1)
        .buttonStyle(.plain)
    }

    /// 选中项的 assetId 列表（照片、视频、实况都算）。
    var selectedAssetIds: [String] {
        let ids = selection.selectedItems
        return mediaItems.filter { ids.contains($0.id) }.map(\.assetId)
    }

    /// 批量修正：逐张补日期存回相册，成功后一次性删原图（进最近删除），再刷新网格。
    func fixSelectedDates() {
        let ids = selectedAssetIds
        guard !ids.isEmpty, !fixingDates else { return }
        let assets = ids.compactMap {
            PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject
        }
        guard !assets.isEmpty else { return }

        fixingDates = true
        AlbumContent.fixDatesAndSaveToLibrary(assets, deleteOriginal: true) { success, failed, message in
            fixingDates = false
            selection.selectedItems = []
            loadAssets()
            if success > 0 {
                fixDatesMessage = failed == 0
                    ? "已修正 \(success) 张的拍摄日期，请到系统相册分享"
                    : "已修正 \(success) 张，\(failed) 张失败"
            } else if let message {
                fixDatesMessage = message
            }
        }
    }

    var playButton: some View {
        Button(action: startPlaying) {
            Label("播放 (\(selection.selectedItems.count))", systemImage: "play.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.black)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .background(Color.white, in: Capsule())
        }
        .disabled(selection.selectedItems.isEmpty)
        .opacity(selection.selectedItems.isEmpty ? 0.45 : 1)
        .buttonStyle(.plain)
    }

    /// 视频时长文字：跟系统相册一样显示「0:12」，超过一小时才是「1:02:03」。
    /// 用 `rounded()` 而不是截断 —— 系统相册对短视频也是四舍五入到整秒。
    static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    func toggleSelection(_ item: MediaItem) {
        if selection.selectedItems.contains(item.id) { selection.selectedItems.remove(item.id) }
        else { selection.selectedItems.insert(item.id) }
    }

    /// 按日期整组选中 / 取消。
    ///
    /// 判断依据是「这一组是不是已经全选了」：全选就整组取消，否则整组补上。
    /// 这样部分选中时点一下是「补齐剩下的」，符合直觉；再点一下才是清空。
    func toggleDaySelection(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        let allSelected = ids.allSatisfy { selection.selectedItems.contains($0) }
        if allSelected {
            selection.selectedItems.subtract(ids)
        } else {
            selection.selectedItems.formUnion(ids)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: - 滑动多选

    /// 显示顺序下的全部条目 id。自动滚动要按这个顺序找「下一个」，
    /// 不能直接拿 `mediaItems` —— 日期视图把最新的分组排到了上面，顺序是反的。
    var displayIDs: [UUID] {
        if selection.viewMode == .immersive { return mediaItems.map(\.id) }
        return displaySections.flatMap { $0.entries.map(\.item.id) }
    }

    /// 所有可见格子的外接矩形，用来判断手指是否拖到了边缘
    var visibleBounds: CGRect {
        cellFrames.values.reduce(CGRect.null) { $0.union($1) }
    }

    /// 按下拖起来的瞬间：记住起点。
    /// 起点会被立刻翻转一次（未选 → 选中 / 已选 → 取消），
    /// 所以按住不放就等于点选这张，按住再拖就是「从这张开始连续翻转」。
    func beginDrag(from id: UUID) {
        // 刚靠长按进了选择模式，这一下触摸还按在屏幕上 —— 不能当成画选
        guard Date() >= dragBlockedUntil else { return }
        // 同一次长按会回调两次（`.first(true)` 和第一次 `.second`），只处理第一次
        if dragAnchorID == id, dragActive { return }
        // 上一次手势的 onEnded 丢了（比如内容重建），状态残留 → 先收尾再重开
        if dragActive { endDrag() }

        dragActive = true
        dragAnchorID = id
        dragLastHitID = id
        dragPoint = nil
        suppressNextTap = true
        visit([id])
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func extendDrag(to point: CGPoint) {
        guard dragActive else { return }
        dragPoint = point
        if let hit = hitTest(point), hit != dragLastHitID {
            // 手指快滑时 onChanged 的采样很稀疏，中间会整整跳过几格；
            // 按显示顺序把两次命中之间的区间补齐，一路扫过去才不会漏。
            visit(idsBetween(dragLastHitID, hit))
            dragLastHitID = hit
        }
        updateAutoScroll(for: point)
    }

    func endDrag() {
        guard dragActive else { return }
        stopAutoScroll()
        dragActive = false
        dragAnchorID = nil
        dragLastHitID = nil
        dragPoint = nil
        dragVisited = [:]
        dragEndTime = Date()
    }

    /// 手指下面那一格。格子互不重叠，第一个命中的就是唯一答案。
    func hitTest(_ point: CGPoint) -> UUID? {
        cellFrames.first { $0.value.contains(point) }?.key
    }

    /// 翻转这批格子的选中状态：第一次经过 → 翻转；再次经过（手指划回来）→ 恢复。
    ///
    /// 这样就同时得到了两种手感：从已选的图起手，沿途是取消；划回原处，取消的那几张又回来了。
    func visit(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids {
            if let original = dragVisited.removeValue(forKey: id) {
                // 这一格本次拖拽里已经翻过一次了，再划过来说明手指退回来了 → 还原
                if original { selection.selectedItems.insert(id) }
                else { selection.selectedItems.remove(id) }
            } else {
                dragVisited[id] = selection.selectedItems.contains(id)
                if selection.selectedItems.contains(id) { selection.selectedItems.remove(id) }
                else { selection.selectedItems.insert(id) }
            }
        }
    }

    func idsBetween(_ a: UUID?, _ b: UUID) -> [UUID] {
        let ids = displayIDs
        guard let a, let i = ids.firstIndex(of: a), let j = ids.firstIndex(of: b) else { return [b] }
        return i <= j ? Array(ids[i...j]) : Array(ids[j...i])
    }

    // MARK: 边缘自动滚动

    func updateAutoScroll(for point: CGPoint) {
        let bounds = visibleBounds
        guard !bounds.isNull, bounds.height > 0 else { stopAutoScroll(); return }
        let edge: CGFloat = 64
        if point.y < bounds.minY + edge { startAutoScroll(-1) }
        else if point.y > bounds.maxY - edge { startAutoScroll(1) }
        else { stopAutoScroll() }
    }

    /// 拖到上下边缘就持续滚，否则只能选到当前这一屏。
    /// 每 70ms 挪一次，视觉上接近连续滚动 —— ScrollViewProxy 只有「滚到某个 id」，
    /// 没有「滚 N 个点」的接口，所以用「滚到下一格」来近似。
    func startAutoScroll(_ direction: Int) {
        guard autoScrollDirection != direction else { return }
        stopAutoScroll()
        autoScrollDirection = direction
        autoScrollTask = Task { @MainActor in
            while !Task.isCancelled {
                stepAutoScroll(direction)
                try? await Task.sleep(nanoseconds: 70_000_000)
            }
        }
    }

    func stopAutoScroll() {
        autoScrollTask?.cancel()
        autoScrollTask = nil
        autoScrollDirection = 0
    }

    func stepAutoScroll(_ direction: Int) {
        guard let proxy = scrollProxy else { return }
        let ids = displayIDs
        guard !ids.isEmpty else { return }

        let visible = ids.filter { cellFrames[$0] != nil }
        guard let edgeID = direction < 0 ? visible.first : visible.last,
              let i = ids.firstIndex(of: edgeID) else { return }

        // 一次挪两格：太少看着像卡住，太多会一冲到底
        let target = min(max(i + direction * 2, 0), ids.count - 1)
        guard target != i else { return }

        withAnimation(.linear(duration: 0.12)) {
            proxy.scrollTo(ids[target], anchor: direction < 0 ? .top : .bottom)
        }

        // 滚动之后格子会从手指底下换过去，把新露出来的也补上。
        // 这一轮拿到的还是旧布局，要等下一轮（70ms 后）才真正命中，无伤大雅。
        if let p = dragPoint, let hit = hitTest(p), hit != dragLastHitID {
            visit(idsBetween(dragLastHitID, hit))
            dragLastHitID = hit
        }
    }

    func startPlaying() {
        let selected = mediaItems.filter { selection.selectedItems.contains($0.id) }
        guard !selected.isEmpty else { return }
        // 播放参数跟列表一起快照：fullScreenCover 的内容闭包可能拿到旧的 @State，
        // 只靠闭包读 playMode 会出现「选了随机、首次却按顺序播」。
        playback = PlaybackTarget(
            items: selected,
            duration: duration,
            playMode: playMode,
            loopMode: loopMode
        )
    }

    /// 查看器收起后的收尾：只有在里面真的删过图才重载网格。
    /// 重载不是必需的日常动作 —— 它会重新生成所有条目的 UUID，
    /// 勾选状态、胶片带下标全部作废，所以没事不要乱调。
    func refreshAfterViewerDelete() {
        guard viewerDeletedSomething else { return }
        viewerDeletedSomething = false
        selection.selectedItems = []
        loadAssets()
    }

    /// 删除勾选的条目。
    /// `selectedItems` 存的是 `MediaItem.id`（本地生成的 UUID），不是相册里的标识，
    /// 所以要先回 `mediaItems` 里查出真正的 `assetId`（PHAsset.localIdentifier）。
    func deleteSelected() {
        let ids = selection.selectedItems
        guard !ids.isEmpty, !deleting else { return }

        let assetIds = mediaItems.filter { ids.contains($0.id) }.map(\.assetId)
        guard !assetIds.isEmpty else { return }

        deleting = true
        Self.deleteAssets(assetIds: assetIds) { ok, message in
            deleting = false
            if ok {
                selection.selectedItems = []
                selection.selectingMode = false
                // 重新拉一遍：日期分组、总数、「全选」用到的 id 列表都要跟着更新
                loadAssets()
            } else if let message {
                deleteError = message
            }
            // 取消（ok == false 且无 message）不算错误，保持当前勾选
        }
    }

    /// 真正执行删除，网格和全屏查看器共用。
    /// `completion(success, message)`：success 为 false 且 message 为 nil 表示用户在
    /// 系统确认框里点了取消，调用方不应当把它当成错误提示出来。
    static func deleteAssets(assetIds: [String],
                             completion: @escaping (Bool, String?) -> Void) {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: assetIds, options: nil)
        var assets: [PHAsset] = []
        fetch.enumerateObjects { asset, _, _ in assets.append(asset) }
        guard !assets.isEmpty else {
            completion(false, "找不到要删除的项目，可能已经被移除了")
            return
        }

        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        } completionHandler: { success, error in
            DispatchQueue.main.async {
                if success { completion(true, nil); return }
                if let nsError = error as NSError?,
                   nsError.code == PHPhotosError.userCancelled.rawValue {
                    completion(false, nil)
                    return
                }
                completion(false, error?.localizedDescription ?? "删除失败，请稍后重试")
            }
        }
    }

    /// 这些资产里有没有实况照片。
    static func containsLivePhoto(_ assetIds: [String]) -> Bool {
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: assetIds, options: nil)
        var found = false
        fetch.enumerateObjects { asset, _, stop in
            if asset.mediaSubtypes.contains(.photoLive) {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// 选中项里**含实况照片**时，改弹系统相册选择器，转发它生成的条目。
    ///
    /// **保持 `false`**：sheet bug 修复后重测过 —— OPPO 互联的接收页能打开、
    /// 缩略图正常，但下方永远是空白，没有设备列表、没有发送按钮。
    /// 即条目是系统原样生成的也一样。OPPO 只支持「从系统相册 App 直接发起」
    /// 的实况分享，对第三方 App 经分享面板进来的实况条目渲染不出发送流程，
    /// 这是 OPPO 自己的实现限制。
    static let useLivePhotoPickerRelay = false

    /// 分享勾选的条目。
    ///
    /// 普通照片/视频和实况照片都走自己导出原文件，交裸 `URL`（补 EXIF、
    /// 改文件时间、加顶部预览）。实况照片导出为「图 + 配对视频」两个散文件。
    func shareSelected() {
        let ids = selection.selectedItems
        guard !ids.isEmpty, !exporting else { return }

        let assetIds = mediaItems.filter { ids.contains($0.id) }.map(\.assetId)
        guard !assetIds.isEmpty else { return }

        // 含实况照片 → 走系统选择器转发（系统造的条目 OPPO 才认）
        if Self.useLivePhotoPickerRelay, Self.containsLivePhoto(assetIds) {
            pendingPickerIds = assetIds
            shareStage = .picker
            shareFlowShown = true
            return
        }

        if Self.useSystemPickerShare {
            pendingPickerIds = assetIds
            shareStage = .picker
            shareFlowShown = true
            return
        }

        exporting = true
        DispatchQueue.global(qos: .userInitiated).async {
            var regularItems: [Any] = []
            for assetId in assetIds {
                let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
                guard let asset = fetch.firstObject else { continue }
                // 实况照片 → .livp 单文件；普通照片/视频 → 散文件。
                // 都是裸 URL，包一层 SharePreviewSource 只为了加顶部预览。
                let preview = Self.previewSource(for: asset)
                let urls = Self.exportAssetToTemporaryFiles(asset)
                for url in Self.shareItems(for: urls) {
                    regularItems.append(SharePreviewSource(item: url,
                                                           title: preview.title,
                                                           thumbnail: preview.thumbnail))
                }
            }

            DispatchQueue.main.async {
                exporting = false
                if regularItems.isEmpty {
                    shareError = "导出失败，可能是 iCloud 里的原图还没下载完"
                    return
                }
                pendingShareItems = regularItems
                shareStage = .share
                shareFlowShown = true
            }
        }
    }

    /// 给分享面板顶部预览用的：原文件名 + 缩略图。
    ///
    /// 在后台线程同步取，缩略图只要 600pt 见方，开销可忽略。
    static func previewSource(for asset: PHAsset) -> (title: String, thumbnail: UIImage?) {
        let title = PHAssetResource.assetResources(for: asset)
            .first?.originalFilename ?? "照片"

        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.resizeMode = .fast
        var image: UIImage?
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 600, height: 600),
            contentMode: .aspectFit,
            options: options
        ) { img, info in
            if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
            image = img
        }
        return (title, image)
    }

    /// 用 `requestLivePhotoForAsset` 拿实况照片的 `PHLivePhoto` 对象。
    ///
    /// 这是苹果官方论坛确认的做法：直接把 `PHLivePhoto` 放进 `activityItems`，
    /// 系统相册分享实况照片走的就是这一条。对象由系统生成、元数据完整，
    /// 接收方（OPPO 互联）能据此还原动态和拍摄时间。
    ///
    /// 同步等待（调用方在后台线程），拿不到（iCloud 未下载等）返回 nil，
    /// 调用方会退回「跳过这张」而不是发一个残缺文件。
    static func requestLivePhotoObject(_ asset: PHAsset) -> PHLivePhoto? {
        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.version = .current

        var result: PHLivePhoto?
        let semaphore = DispatchSemaphore(value: 0)
        PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: .zero,          // .zero = 原尺寸
            contentMode: .aspectFit,
            options: options
        ) { livePhoto, _ in
            result = livePhoto
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 60)
        return result
    }

    /// 分享方式开关。
    ///
    /// - `false`（当前）：自己导出原文件，交裸 `URL` 给分享面板。
    ///   点一次就出面板，兼容性最好，第三方互传工具都认。
    /// - `true`：弹系统相册选择器，把系统给的条目转发给分享面板。
    ///
    /// **为什么默认关掉**：`preselectedAssetIdentifiers` 在 `selectionLimit = 0`
    /// （不限数量）时**不生效** —— 苹果只在限定数量时应用预选。所以用户在我们的网格里
    /// 已经选好一遍，弹出来的系统相册里却一张都没勾，界面上也看不出已选状态，
    /// 还得再挑一次。绕这一圈换来的收益（条目由系统生成）抵不过这个体验代价。
    static let useSystemPickerShare = false

    /// 分享时交给面板的条目类型开关。
    ///
    /// **实测结论：包成 `NSItemProvider` 会让 OPPO 互联整个分享失败** ——
    /// 选中照片后点「OPPO 互联」，它加载不到条目，直接把面板关掉退回相册，
    /// 一张都传不出去。裸 `URL` 虽然会让接收端按文件时间显示（见下方说明），
    /// 但至少内容能稳稳妥妥传过去，所以默认固定走裸 URL。
    /// 打开这个开关会退回 `shareProvider` 的类型化投递方式。
    static let useTypedItemProvider = false

    /// 实况照片是否以自造条目的形式交给分享面板。
    ///
    /// **实测结论：我们自造的条目在 OPPO 互联上必挂**，所以这里固定 `false`。
    /// 实况照片现在直接交 `PHLivePhoto` 对象（见 `requestLivePhotoObject`），
    /// 不再走这里。
    static let useLivePhotoItem = false

    /// 混选「实况照片 + 普通照片/视频」时，是否自动分成两批发。
    ///
    /// OPPO 互联对「PHLivePhoto 对象 + 裸 URL」混在同一个分享面板里的行为不可控
    /// （有闪退/丢图风险）。打开这里时，混选会被拆成两批依次发：
    /// 第一批普通照片/视频，第二批实况照片，全程自动、用户无需回网格重选。
    ///
    /// 关掉则全部混在一起一个面板发（省一步，但要看 OPPO 是否吃得住）。
    static let splitMixedShare = true

    /// 把导出好的文件交给 `UIActivityViewController`。
    ///
    /// 普通照片 / 视频仍然交裸 `URL`（最稳，不会被接收端拒绝）。
    /// 只有**实况照片**（同目录下同基名的图片 + 配对视频）会被合成一个条目，
    /// 条目上同时挂着图和视频两种文件表示 —— 见 `livePhotoProvider`。
    static func shareItems(for urls: [URL]) -> [Any] {
        guard useLivePhotoItem else {
            guard useTypedItemProvider else { return urls }
            return urls.map { shareProvider(for: $0) }
        }

        // 打包模式：一个 `.pvt` 目录就是一张实况照片
        if useLivePhotoBundleEnabled {
            var items: [Any] = []
            for url in urls {
                if url.pathExtension.lowercased() == "pvt" {
                    items.append(livePhotoBundleProvider(bundle: url))
                } else {
                    items.append(url)
                }
            }
            return items.isEmpty ? urls : items
        }

        // 按「所在目录 + 去扩展名的文件名」分组：同一张实况照片的两个文件
        // 基名相同、扩展名不同，正好落进同一组
        var groups: [String: [URL]] = [:]
        var order: [String] = []
        for url in urls {
            let key = url.deletingPathExtension().path
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(url)
        }

        var items: [Any] = []
        for key in order {
            let files = groups[key] ?? []
            let photo = files.first { isImageFile($0) }
            let movie = files.first { isVideoFile($0) }
            if files.count >= 2, let photo, let movie {
                items.append(livePhotoProvider(photo: photo, movie: movie))
            } else {
                // 单张照片、单段视频：照旧交裸 URL
                items.append(contentsOf: files)
            }
        }
        return items.isEmpty ? urls : items
    }

    static func isImageFile(_ url: URL) -> Bool {
        ["heic", "heif", "jpg", "jpeg", "png", "tif", "tiff", "dng"]
            .contains(url.pathExtension.lowercased())
    }

    static func isVideoFile(_ url: URL) -> Bool {
        ["mov", "mp4", "m4v", "qt"].contains(url.pathExtension.lowercased())
    }

    /// 把「图片 + 配对视频」合成**一个**分享条目交给面板。
    ///
    /// 要点有三条，都是实测踩出来的：
    /// 1. 条目上每一路都用**文件表示**注册，绝不 `registerItem` 交对象 ——
    ///    分享到接收方是跨进程的，要经过 `NSSecureCoding`，`PHLivePhoto` 过不去。
    /// 2. `suggestedName` 必须带扩展名，否则系统复制出来的文件没有后缀，对方判不出类型。
    /// 3. 具体类型（`public.heic`）和抽象类型（`public.image`）都要注册，
    ///    因为 UTI 匹配是单向的：注册抽象类型时对方按具体类型取会落空。
    ///
    /// 另外在同一条目上再挂一个 `com.apple.live-photo-bundle`（指向 `.pvt` 包），
    /// 认得实况照片的接收方优先走那一路。
    static func livePhotoProvider(photo: URL, movie: URL) -> NSItemProvider {
        let provider = NSItemProvider()

        // 接收方保存时用的文件名 —— **必须带扩展名**。
        // 早先这里给的是去掉扩展名的基名（`IMG_1234`），系统据此复制出来的文件就没有后缀，
        // 接收方判断不出类型，直接报「拉取失败」，面板关掉退回我们 App。
        provider.suggestedName = photo.lastPathComponent

        // 每一个类型都用**文件表示**注册，绝不返回对象。
        //
        // 之前这里用 `registerItem(forTypeIdentifier: "com.apple.live-photo")` 现场组装
        // `PHLivePhoto` 交出去 —— 在本进程内是对的，但分享面板到接收方是**跨进程**的，
        // 条目要经过 NSSecureCoding 序列化，`PHLivePhoto` 过不去，接收方一请求就失败，
        // 表现就是「点 OPPO 互联直接回到我们这个软件」。系统相册能做到是因为它有
        // 自己的私有通道，第三方 App 复制不了。
        //
        // UTI 匹配是**单向**的：注册 `public.image` 时对方请求 `public.heic` 匹配不上；
        // 反之注册 `public.heic`，对方请求 `public.image` 能匹配上。所以具体类型和
        // 抽象类型都要注册，否则接收方一查落空就放弃整个分享。
        for uti in representedTypes(for: photo, abstract: UTType.image) {
            provider.registerFileRepresentation(forTypeIdentifier: uti,
                                                fileOptions: [],
                                                visibility: .all) { completion in
                completion(photo, false, nil)
                return nil
            }
        }

        for uti in representedTypes(for: movie, abstract: UTType.movie) {
            provider.registerFileRepresentation(forTypeIdentifier: uti,
                                                fileOptions: [],
                                                visibility: .all) { completion in
                completion(movie, false, nil)
                return nil
            }
        }

        return provider
    }

    /// 把整个 `.pvt` 包当**一张实况照片**交出去。
    ///
    /// `.pvt` 目录里的「图 + 配对视频」是系统自己认得的实况照片结构，
    /// 关键是必须以 `com.apple.live-photo-bundle` 类型的**文件表示**交付：
    /// 之前直接把目录 URL 塞进分享面板，系统不知道要当包传，接收方拿到的
    /// 是个空壳，所以「传过去看不到内容」。
    ///
    /// 同时把包内那两张图、视频也单独注册一遍 —— 不认实况包的接收方退一步
    /// 还能拿到静态图，不至于整批分享失败。
    static func livePhotoBundleProvider(bundle: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = bundle.lastPathComponent

        let children = (try? FileManager.default.contentsOfDirectory(
            at: bundle, includingPropertiesForKeys: nil)) ?? []
        let photo = children.first { isImageFile($0) }
        let movie = children.first { isVideoFile($0) }

        if let bundleUTI = livePhotoBundleUTI {
            provider.registerFileRepresentation(forTypeIdentifier: bundleUTI,
                                                fileOptions: [],
                                                visibility: .all) { completion in
                // 包是目录，走 coordinated 读，让系统按「包」而不是「文件夹」处理
                completion(bundle, true, nil)
                return nil
            }
        }

        if let photo {
            for uti in representedTypes(for: photo, abstract: UTType.image) {
                provider.registerFileRepresentation(forTypeIdentifier: uti,
                                                    fileOptions: [],
                                                    visibility: .all) { completion in
                    completion(photo, false, nil)
                    return nil
                }
            }
        }

        if let movie {
            for uti in representedTypes(for: movie, abstract: UTType.movie) {
                provider.registerFileRepresentation(forTypeIdentifier: uti,
                                                    fileOptions: [],
                                                    visibility: .all) { completion in
                    completion(movie, false, nil)
                    return nil
                }
            }
        }

        return provider
    }

    /// iOS 上实况照片包的类型标识。取不到就说明这台系统不认 `.pvt`，
    /// 打包路径要整体关掉（否则会写出一堆对方读不懂的目录）。
    static let livePhotoBundleUTI: String? = {
        if let type = UTType("com.apple.live-photo-bundle") { return type.identifier }
        return UTType(filenameExtension: "pvt")?.identifier
    }()

    /// 一个文件对外声明的全部类型：具体类型（`public.heic`）+ 抽象类型（`public.image`）。
    ///
    /// 顺序有讲究：具体类型先注册，接收方按具体类型取时能直接命中，
    /// 不用让系统在多个条目之间做 UTI 协商。
    static func representedTypes(for url: URL, abstract: UTType) -> [String] {
        var list: [String] = []
        if let concrete = UTType(filenameExtension: url.pathExtension)?.identifier {
            list.append(concrete)
        }
        if !list.contains(abstract.identifier) {
            list.append(abstract.identifier)
        }
        return list
    }

    /// 把导出好的文件包成 `NSItemProvider` 再交给分享面板。
    ///
    /// 思路是让接收端认得出「这是图片/视频」而不是「一个文件路径」，
    /// 从而去读 EXIF 和 mov 容器里的拍摄时间。
    /// 但只注册具体 UTI（`public.heic`）时，接收端若按 `public.image` 去取会取不到，
    /// 于是整个分享被放弃 —— 这就是 OPPO 互联失败的原因。默认不启用。
    static func shareProvider(for url: URL) -> NSItemProvider {
        let provider = NSItemProvider()
        // 类型由扩展名推断，推不出来才退到 public.data
        let uti = UTType(filenameExtension: url.pathExtension)?.identifier
            ?? UTType.data.identifier
        provider.registerFileRepresentation(forTypeIdentifier: uti,
                                            fileOptions: [],
                                            visibility: .all) { completion in
            // 直接给出文件地址，让接收端自己读，避免系统再复制一份、把时间冲掉
            completion(url, false, nil)
            return nil
        }
        // 接收端保存时用的文件名
        provider.suggestedName = url.lastPathComponent
        return provider
    }

    /// Live Photo 导出时是否打包成 `.pvt`（实况照片包）。
    ///
    /// **保持 `false`**：打包出来的目录只能靠自造条目交付，而自造条目在 OPPO 互联上
    /// 必挂；裸传目录对方又会拿到空壳。含实况照片的分享现在统一走
    /// `useLivePhotoPickerRelay`（系统选择器转发），不经过这里。
    /// 留着这个开关是因为 `livePhotoBundleProvider` 对隔空投送、信息这类
    /// 认 `com.apple.live-photo-bundle` 的接收端仍然是对的形态。
    static let useLivePhotoBundle = false

    /// 打包路径的实际生效开关：系统得认 `com.apple.live-photo-bundle` 才有意义。
    /// 取不到这个类型时自动退回散文件，不会写出一堆对方读不懂的目录。
    static var useLivePhotoBundleEnabled: Bool {
        useLivePhotoBundle && livePhotoBundleUTI != nil
    }

    /// 所有导出临时文件的根目录。集中放一处，才好统一清理。
    private static var shareExportRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("SlideShowShare", isDirectory: true)
    }

    /// 清掉不再使用的导出目录。
    ///
    /// 每次分享/修正日期都会在 tmp 里留一份完整副本（图 + 配对视频，4K 视频可能几百 MB），
    /// 而系统只在存储吃紧时才回收 tmp —— 不主动清就会一直堆在那里。
    ///
    /// - Parameter seconds: 只清「最后修改时间早于 `now - seconds`」的目录。
    ///   默认 3600 秒（1 小时），因为分享面板还开着的时候，那些 URL 仍被系统持有，
    ///   删掉会让面板里的预览/传输失败。冷启动时传 0 全部清掉 —— 那时不可能有正在用的。
    static func purgeStaleExports(olderThan seconds: TimeInterval = 3600) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-seconds)
        guard let children = try? fm.contentsOfDirectory(
            at: shareExportRoot,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for child in children {
            let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            // 读不到修改时间就按过期处理：真过期的清掉是对的，
            // 而正在用的目录刚写过文件，时间一定读得到。
            if let modified, modified > cutoff { continue }
            try? fm.removeItem(at: child)
        }
    }

    /// 把 PHAsset 导出成临时文件，返回可分享的 URL 列表。
    ///
    /// Live Photo 是「静态图 + 一段配对视频」两部分，必须两个都导、而且**同名不同扩展名**，
    /// 接收方（隔空投送、信息、照片 App）才会把它们重新配成一张 Live Photo。
    /// 只导图片的话，对方收到的就是一张普通静态照。
    ///
    /// 文件名和时间戳都要尽量保持相册里的原样。之前用「原文件名 + UUID 后缀 + 统一写到
    /// 同一个临时目录」，外加没管文件时间，结果传给 OPPO 互联这类第三方时：
    /// 视频还能靠 mov 容器里的 creation_time 显示正确时间，图片就变成「刚刚拍的」了。
    static func exportAssetToTemporaryFiles(_ asset: PHAsset) -> [URL] {
        // 先把早先留下、已经没人用的导出目录清掉。每次分享/修正日期都会写一份完整副本
        // （4K 视频动辄几百 MB），系统只在存储吃紧时才回收 tmp，不主动清会一直堆着。
        // 只清 1 小时前的：分享面板还开着的时候那些 URL 仍被持有，不能删。
        purgeStaleExports()

        // 每张资产单独一个子目录：既能原样保留文件名（IMG_1234.HEIC），
        // 又不会因为多张照片重名而互相覆盖
        let dir = shareExportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let urls = writeAsset(asset, into: dir)

        // 1) 先把「内容里没写拍摄时间」的文件补上。
        //    典型场景：微信 / 微博 / 各种 App 存下来的图，导入相册时 EXIF 被剥掉了 ——
        //    相册数据库里 `creationDate` 是对的（所以在这个 App 里日期显示正常），
        //    但文件本身没有 DateTimeOriginal，接收端只能退回文件时间，就成了「发送时间」。
        //
        //    实况照片的静态图**也补**：它同样会缺 EXIF（比如从别处「存为实况」的图）。
        //    安全性靠 `ensureImageCaptureDate` 里的 `CGImageDestinationCopyImageSource` ——
        //    它只替换元数据块、不重编码像素，MakerApple（配对标识 key 17）原样保留，
        //    所以不会破坏静态图和配对视频之间的绑定。
        let isLivePhoto = asset.mediaSubtypes.contains(.photoLive)
        for file in flattenedFiles(urls) {
            let isVideo = ["mov", "mp4", "m4v"].contains(file.pathExtension.lowercased())
            // 实况静态图走 CopyImageSource 那条路，并打开配对标识校验：
            // 改完如果 MakerApple 没了就回滚，宁可这张不补也不能弄断
            // 它和配对视频之间的绑定（那会让它在苹果设备上也变成静态图）
            if let date = asset.creationDate,
               isLivePhoto, !isVideo,
               ["jpg", "jpeg", "heic", "heif"].contains(file.pathExtension.lowercased()) {
                Self.ensureImageCaptureDate(at: file, date: date, requireMakerApple: true)
                continue
            }
            Self.injectShootingDate(into: file, date: asset.creationDate)
        }

        // 2) 再把文件时间统一改回拍摄时间。
        //    必须放在改写之后 —— 写文件会把修改时间刷成「现在」。
        for url in urls {
            stamp(url, with: asset.creationDate)
            // 打包模式下 url 是 `.pvt` 目录，里面还躺着图片和视频两个文件，要一起改；
            // 普通文件走这里会因为不是目录而直接跳过
            if let children = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil) {
                for child in children { stamp(child, with: asset.creationDate) }
            }
        }

        // 3) 实况照片：把「图 + 配对视频」打包成 `.livp` 单文件。
        //    `.livp` 是苹果定义的实况照片交换格式（本质 zip：HEIC + MOV），
        //    是**一个普通文件**，走裸 URL 传输没有 `.pvt` 目录「空壳」的问题；
        //    打包前已完成 EXIF 补写和时间戳，字节零转码零损失。
        //    打包失败就退回两个散文件，至少内容还在。
        if isLivePhoto, Self.useLivePhotoLivp, urls.count >= 2,
           let livp = Self.makeLivp(from: urls, dir: dir) {
            for url in urls where url != livp {
                try? FileManager.default.removeItem(at: url)
            }
            return [livp]
        }
        return urls
    }

    /// 修正一张照片/视频的拍摄日期，并保存回相册（生成一份日期正确的新副本）。
    ///
    /// 支持三种情况，按资产类型自动走对应分支：
    /// - **实况照片**：图 + 配对视频 → 新副本仍是真正的 live；
    /// - **普通照片**：单图 → 新照片；
    /// - **视频**：单视频 → 新视频。
    ///
    /// 步骤：
    /// 1. 复用 `exportAssetToTemporaryFiles` 导出 —— 里面已做无损补 EXIF、
    ///    改容器时间、改文件时间；
    /// 2. 用 `PHAssetCreationRequest` 存回相册，并归回原图所在的用户相簿；
    /// 3. `creationDate` 沿用相册里原日期（相册里本来就是对的，错的是文件里的 EXIF）；
    /// 4. `deleteOriginal` 时删掉原资产 —— 会进「最近删除」（30 天可恢复），
    ///    且系统会强制弹确认框，用户点取消则保留原图。
    static func fixDateAndSaveToLibrary(_ asset: PHAsset,
                                        deleteOriginal: Bool,
                                        completion: @escaping (Bool, Bool, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let urls = Self.exportAssetToTemporaryFiles(asset)
            let isLive = asset.mediaSubtypes.contains(.photoLive)
            let photo = urls.first(where: { Self.isImageFile($0) })
            let video = urls.first(where: { Self.isVideoFile($0) })

            // 实况要有图 + 配对视频；普通照片/视频只要有其一
            let hasEnough = isLive ? (photo != nil && video != nil) : (photo != nil || video != nil)
            guard hasEnough else {
                DispatchQueue.main.async { completion(false, false, "导出失败，可能是原图还没从 iCloud 下载") }
                return
            }
            let date = asset.creationDate

            // 创建前先记下原图所在的**用户自建相簿**：新照片默认只进「全部照片」，
            // 不归回原相簿的话，用户从某个相簿进去修正后就找不到它了。
            // 智能相簿（最近项目、实况照片等）由系统自动维护，不用手动加。
            let containingAlbums = PHAssetCollection.fetchAssetCollectionsContaining(
                asset, with: .album, options: nil)
            var albumIDs: [String] = []
            containingAlbums.enumerateObjects { collection, _, _ in
                if collection.assetCollectionSubtype == .albumRegular {
                    albumIDs.append(collection.localIdentifier)
                }
            }

            // 相簿对象在 change block **之前**取好。苹果要求 change block 里只放
            // 创建/修改请求，在里面 fetch 属于未定义行为区（容易被 Photos 内部断言打到）。
            let targetAlbums: [PHAssetCollection] = albumIDs.compactMap { id in
                PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            }

            // change block 里拿不到创建后的资产，只能靠 placeholder 的 localIdentifier 事后回查。
            // 用一个引用盒子带出来：直接在闭包里捕获 var，在严格并发检查下会报
            // "mutation of captured variable in concurrently-executing code"。
            final class CreatedIDBox { var value: String? }
            let createdBox = CreatedIDBox()

            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                // 按类型添加资源：实况 = 图 + 配对视频；照片 = 图；视频 = 视频
                if isLive, let photo, let video {
                    request.addResource(with: .photo, fileURL: photo, options: nil)
                    request.addResource(with: .pairedVideo, fileURL: video, options: nil)
                } else if let photo {
                    request.addResource(with: .photo, fileURL: photo, options: nil)
                } else if let video {
                    request.addResource(with: .video, fileURL: video, options: nil)
                }
                if let date { request.creationDate = date }

                // 把新照片加回原图所在的用户相簿，让「原相簿里的那张」原位替换
                if let placeholder = request.placeholderForCreatedAsset {
                    createdBox.value = placeholder.localIdentifier
                    for collection in targetAlbums {
                        PHAssetCollectionChangeRequest(for: collection)?
                            .addAssets([placeholder] as NSArray)
                    }
                }
            }) { success, error in
                guard success else {
                    DispatchQueue.main.async { completion(false, false, error?.localizedDescription ?? "保存失败") }
                    return
                }

                // 回查一遍：原本是实况的话，新副本必须仍然是实况。
                // `.photo + .pairedVideo` 只有在 MakerApple 配对标识完整时才生成真·实况；
                // 标识丢了的话会静静变成「普通照片 + 孤儿视频」，光看 success 发现不了。
                // 这种情况**绝不能删原图**，否则用户就只剩一张不是实况的副本了。
                if isLive, let createdID = createdBox.value,
                   let created = PHAsset.fetchAssets(withLocalIdentifiers: [createdID], options: nil).firstObject,
                   !created.mediaSubtypes.contains(.photoLive) {
                    DispatchQueue.main.async {
                        completion(false, false,
                                   "新副本没能保持实况（配对信息丢失）。已在相册生成一张普通照片，原图未删除，可手动清理。")
                    }
                    return
                }

                // 新副本保存成功。可选删除原图（进最近删除，系统会弹确认框）
                guard deleteOriginal else {
                    DispatchQueue.main.async { completion(true, false, "已保存修正后的照片，请到系统相册分享它") }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.deleteAssets([asset] as NSArray)
                }) { deleted, delError in
                    DispatchQueue.main.async {
                        if deleted {
                            completion(true, true, "已保存修正后的照片，原照片已移入「最近删除」")
                        } else if let ns = delError as NSError?,
                                  ns.code == PHPhotosError.userCancelled.rawValue {
                            completion(true, false, "已保存修正后的照片（原照片保留）")
                        } else {
                            completion(true, false, "已保存修正后的照片（删除原照片失败）")
                        }
                    }
                }
            }
        }
    }

    /// 批量修正实况照片的日期：逐张生成新副本，最后一次性删原图（弹一次确认框）。
    ///
    /// 串行处理，避免并发写 Photos 库；每张复用 `fixDateAndSaveToLibrary`
    /// （不删原图），全部创建成功后统一 `deleteAssets`。
    /// completion(successCount, failedCount, message)。
    static func fixDatesAndSaveToLibrary(_ assets: [PHAsset],
                                         deleteOriginal: Bool,
                                         completion: @escaping (Int, Int, String?) -> Void) {
        guard !assets.isEmpty else {
            DispatchQueue.main.async { completion(0, 0, nil) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            var succeeded: [PHAsset] = []
            var failedCount = 0

            for asset in assets {
                let sem = DispatchSemaphore(value: 0)
                var okFlag = false
                Self.fixDateAndSaveToLibrary(asset, deleteOriginal: false) { ok, _, _ in
                    okFlag = ok
                    sem.signal()
                }
                // 加超时：单张那条路上任何分支漏调 completion，无超时的 wait 会把整批
                // 永久挂死 —— UI 上的「修正中」再也不会结束，用户只能杀 App。
                // 信号量的 wait/signal 同时保证 okFlag 的可见性，不会读到旧值。
                if sem.wait(timeout: .now() + 120) == .timedOut {
                    failedCount += 1
                    continue
                }
                if okFlag { succeeded.append(asset) } else { failedCount += 1 }
            }

            // 全部创建完，一次性删原图（进最近删除；系统弹一次「删除 N 张」确认框）
            if deleteOriginal, !succeeded.isEmpty {
                let sem = DispatchSemaphore(value: 0)
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.deleteAssets(succeeded as NSArray)
                }) { _, _ in sem.signal() }
                // 这里等的是用户点系统确认框，慢是正常的，给到 5 分钟。
                // 超时也不影响结果：新副本已经建好了，只是不再等删除确认。
                _ = sem.wait(timeout: .now() + 300)
            }

            DispatchQueue.main.async {
                completion(succeeded.count, failedCount,
                           failedCount > 0 ? "有 \(failedCount) 张修正失败" : nil)
            }
        }
    }

    /// 实况照片导出是否打包成 `.livp`（苹果官方实况照片交换格式）。
    ///
    /// **实测保持 `false`**：`.livp` 能稳定传到 OPPO（裸 URL，不闪退），
    /// 但 OPPO 收到后不认识这个格式，显示成问号文件。第 5 条失败路径。
    /// 实况照片现在退回「图 + 配对视频」两个散文件 —— 能传、信息完整，
    /// OPPO 上显示为一张照片加一段视频。
    static let useLivePhotoLivp = false

    /// 把「图 + 配对视频」打成一个 `.livp`（zip，store 模式不压缩）。
    ///
    /// HEIC/MOV 本身已是压缩格式，zip 用 store（不二次压缩）只做打包，
    /// 写入和读取都最快，且实现里没有第三方依赖、不受系统 zip 细节影响。
    private static func makeLivp(from urls: [URL], dir: URL) -> URL? {
        let photo = urls.first { isImageFile($0) }
        let movie = urls.first { isVideoFile($0) }
        guard let photo, let movie else { return nil }
        let base = photo.deletingPathExtension().lastPathComponent

        var entries: [(name: String, data: Data, modified: Date)] = []
        for file in [photo, movie] {
            guard let data = try? Data(contentsOf: file) else { return nil }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            entries.append((file.lastPathComponent, data, modified))
        }

        let livpURL = dir.appendingPathComponent("\(base).livp")
        do {
            try Self.zipStoreData(entries: entries).write(to: livpURL)
        } catch {
            return nil
        }
        return livpURL
    }

    // MARK: zip 打包（store 模式，无第三方依赖）

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data {
            c = crc32Table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    /// ZIP 规范的 DOS 时间（本地时区，秒按 2 秒粒度）。
    private static func dosTimeComponents(_ date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let d = UInt16(clamp(c.year!, min: 1980, max: 2107) - 1980) << 9
            | UInt16(clamp(c.month!, min: 1, max: 12)) << 5
            | UInt16(clamp(c.day!, min: 1, max: 31))
        let t = UInt16(clamp(c.hour!, min: 0, max: 23)) << 11
            | UInt16(clamp(c.minute!, min: 0, max: 59)) << 5
            | UInt16(clamp(c.second!, min: 0, max: 59) / 2)
        return (t, d)
    }

    private static func clamp(_ value: Int, min minValue: Int, max maxValue: Int) -> Int {
        Swift.min(Swift.max(value, minValue), maxValue)
    }

    /// 构造一个 store 模式（method 0，不压缩）的 zip 容器。
    private static func zipStoreData(entries: [(name: String, data: Data, modified: Date)]) -> Data {
        var out = Data()
        var central = Data()
        var count = 0

        for entry in entries {
            let crc = crc32(entry.data)
            let (t, d) = dosTimeComponents(entry.modified)
            let name = Data(entry.name.utf8)
            let offset = UInt32(out.count)

            // local file header
            appendLE(UInt32(0x0403_4b50), to: &out)   // signature
            appendLE(UInt16(20), to: &out)            // version needed
            appendLE(UInt16(0), to: &out)             // flags
            appendLE(UInt16(0), to: &out)             // method: store
            appendLE(t, to: &out)
            appendLE(d, to: &out)
            appendLE(crc, to: &out)
            appendLE(UInt32(entry.data.count), to: &out)   // compressed size
            appendLE(UInt32(entry.data.count), to: &out)   // uncompressed size
            appendLE(UInt16(name.count), to: &out)
            appendLE(UInt16(0), to: &out)             // extra length
            out.append(name)
            out.append(entry.data)

            // central directory record
            appendLE(UInt32(0x0201_4b50), to: &central)
            appendLE(UInt16(20), to: &central)        // version made by
            appendLE(UInt16(20), to: &central)        // version needed
            appendLE(UInt16(0), to: &central)         // flags
            appendLE(UInt16(0), to: &central)         // method
            appendLE(t, to: &central)
            appendLE(d, to: &central)
            appendLE(crc, to: &central)
            appendLE(UInt32(entry.data.count), to: &central)
            appendLE(UInt32(entry.data.count), to: &central)
            appendLE(UInt16(name.count), to: &central)
            appendLE(UInt16(0), to: &central)         // extra
            appendLE(UInt16(0), to: &central)         // comment
            appendLE(UInt16(0), to: &central)         // disk number start
            appendLE(UInt16(0), to: &central)         // internal attrs
            appendLE(UInt32(0), to: &central)         // external attrs
            appendLE(offset, to: &central)
            central.append(name)
            count += 1
        }

        let centralOffset = UInt32(out.count)
        out.append(central)

        // end of central directory
        appendLE(UInt32(0x0605_4b50), to: &out)
        appendLE(UInt16(0), to: &out)                 // disk number
        appendLE(UInt16(0), to: &out)                 // disk with central dir
        appendLE(UInt16(count), to: &out)
        appendLE(UInt16(count), to: &out)
        appendLE(UInt32(central.count), to: &out)
        appendLE(centralOffset, to: &out)
        appendLE(UInt16(0), to: &out)                 // comment length
        return out
    }

    /// 把 `writeAsset` 的结果摊平成「真正的文件列表」：
    /// 通常是几个文件，打包模式下是 `.pvt` 目录里那几个。
    private static func flattenedFiles(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        for url in urls {
            if let children = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil), !children.isEmpty {
                result.append(contentsOf: children)
            } else {
                result.append(url)
            }
        }
        return result
    }

    /// 真正把资源写到 `dir` 里。拆出来是为了让调用方在写完后统一补时间戳。
    ///
    /// 注意：实况照片现在在 `shareSelected`/`shareCurrent` 里直接走
    /// `requestLivePhotoObject` 交 `PHLivePhoto` 对象，**不会**进到这里。
    /// 这里保留的 live 分支只是兜底（比如未来某条调用路径仍走文件导出）。
    private static func writeAsset(_ asset: PHAsset, into dir: URL) -> [URL] {
        // Live Photo：图片 + 配对视频。
        // 打包模式下两者放进 `<基名>.pvt/` 目录 —— 这个目录就是我们交给接收端的
        // 「一张实况照片」；否则退回两个散文件（同基名不同扩展名）。
        if asset.mediaSubtypes.contains(.photoLive) {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let photoRes = resources.first(where: { $0.type == .photo }),
                  let videoRes = resources.first(where: { $0.type == .pairedVideo }) else {
                return []
            }
            let base = Self.originalBaseName(for: photoRes)
            let photoExt = Self.originalExt(for: photoRes,
                                            fallback: UTType(photoRes.uniformTypeIdentifier)?.preferredFilenameExtension ?? "heic")
            let videoExt = Self.originalExt(for: videoRes,
                                            fallback: UTType(videoRes.uniformTypeIdentifier)?.preferredFilenameExtension ?? "mov")

            // `.pvt` 这个扩展名会被系统识别成 com.apple.live-photo-bundle，
            // 也就是一个「包」而不是普通文件夹
            let target = Self.useLivePhotoBundleEnabled
                ? dir.appendingPathComponent("\(base).pvt", isDirectory: true)
                : dir
            if Self.useLivePhotoBundleEnabled {
                try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }

            let photoURL = target.appendingPathComponent("\(base).\(photoExt)")
            let videoURL = target.appendingPathComponent("\(base).\(videoExt)")

            guard Self.writeResource(photoRes, to: photoURL),
                  Self.writeResource(videoRes, to: videoURL) else {
                return []
            }
            return Self.useLivePhotoBundleEnabled ? [target] : [photoURL, videoURL]
        }

        // 视频：直接拷贝原始资源，不转码
        if asset.mediaType == .video {
            guard let resource = PHAssetResource.assetResources(for: asset)
                .first(where: { $0.type == .video || $0.type == .fullSizeVideo }) else { return [] }
            let ext = Self.originalExt(for: resource,
                                       fallback: UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "mov")
            let url = dir.appendingPathComponent("\(Self.originalBaseName(for: resource)).\(ext)")
            return Self.writeResource(resource, to: url) ? [url] : []
        }

        // 普通照片：优先**直接写原始资源**，字节级保留原文件名、EXIF（含 DateTimeOriginal）
        // 和原始编码（HEIC 还是 HEIC）。
        //
        // 之前走 requestImageDataAndOrientation，虽然也能拿到带 EXIF 的数据，但那条路
        // 会按「当前版本」重新取图，接收端拿到的时间和文件时间一旦对不上就没救了。
        // 原始资源是相册里真正存的那份字节，和系统相册分享出去的完全一致。
        //
        // 例外：照片被编辑过（裁剪/滤镜）时原始资源已经不是用户看到的那张，只能走重新取图。
        if !asset.hasAdjustments,
           let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) {
            let ext = Self.originalExt(for: resource,
                                       fallback: UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "heic")
            let url = dir.appendingPathComponent("\(Self.originalBaseName(for: resource)).\(ext)")
            return Self.writeResource(resource, to: url) ? [url] : []
        }

        // 编辑过的照片：取当前渲染版本
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true   // 原图只在 iCloud 上时允许下载
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isSynchronous = true            // 调用方在后台线程，同步等结果最省事

        // 尽量沿用相册里的原始文件名；拿不到就按拍摄时间起名。
        // 千万不要用随机 UUID —— 接收端看不懂这种名字，只能退回去看文件时间。
        let base = PHAssetResource.assetResources(for: asset)
            .first(where: { $0.type == .photo })
            .map { Self.originalBaseName(for: $0) }
            ?? Self.timeBasedName(asset.creationDate)

        var result: URL?
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, _ in
            guard let data else { return }
            let ext = UTType(uti ?? "")?.preferredFilenameExtension ?? "jpg"
            let url = dir.appendingPathComponent("\(base).\(ext)")
            // 写失败不再吞掉：导出物会缺一个文件，调用方拿到空数组就会提示失败，
            // 比"静默返回一个坏文件"好诊断。
            do {
                try data.write(to: url)
                result = url
            } catch {
                print("[SlideShow] 写导出文件失败：\(url.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        return result.map { [$0] } ?? []
    }

    /// 相册里的原始文件名（不含扩展名）。
    /// Live Photo 的图片和视频必须共用同一个基名，这是接收方重新配成实况照片的前提，
    /// 所以这里绝不能像以前那样追加 UUID 后缀。
    private static func originalBaseName(for resource: PHAssetResource) -> String {
        let name = (resource.originalFilename as NSString).deletingPathExtension
        return name.isEmpty ? UUID().uuidString : name
    }

    /// 相册里的原始扩展名，大小写照抄（`IMG_1234.HEIC` 的 `.HEIC`）。
    /// 有些接收端会按文件名里的日期/序号规则解析拍摄时间，格式越接近原样越保险。
    private static func originalExt(for resource: PHAssetResource, fallback: String) -> String {
        let ext = (resource.originalFilename as NSString).pathExtension
        return ext.isEmpty ? fallback : ext
    }

    /// 拿不到原始文件名时的兜底：按拍摄时间起名（IMG_20240102_153045）
    private static func timeBasedName(_ date: Date?) -> String {
        guard let date else { return "IMG_\(UUID().uuidString.prefix(8))" }
        return "IMG_\(fileNameFormatter.string(from: date))"
    }

    private static let fileNameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()

    /// 把文件时间改回拍摄时间。
    ///
    /// 静态图就算 EXIF 里带着 DateTimeOriginal，很多接收端（OPPO 互联、安卓相册、
    /// Windows 资源管理器）也不读，直接拿文件的创建/修改时间当拍摄时间展示；
    /// 视频则因为 mov 容器自带 creation_time 而侥幸正确。两边都补上才一致。
    ///
    /// 用 `URLResourceValues` 而不是 `setAttributes`：后者在部分容器/网络文件系统上
    /// 对 creationDate 会静默失败（`try?` 一吞就什么都不知道了），前者失败会抛错，
    /// 这里再退回老 API 兜一次。
    // MARK: - 补写「内容里的拍摄时间」

    /// 给缺拍摄时间的文件补上，图片写 EXIF，视频改容器里的 `creation_time`。
    ///
    /// 为什么需要这一步：相册数据库里的 `creationDate` 和文件内容里的时间是**两回事**。
    /// 相机拍的原图自带完整的 EXIF，所以传出去时间是对的；但微信、微博、各种 App
    /// 保存下来的图在导入相册时 EXIF 基本被剥干净了 —— 在 iOS 相册里看着日期正常，
    /// 是因为那是 Photos 数据库记录的，不是文件里写的。接收端读不到就只能拿文件时间顶替。
    private static func injectShootingDate(into url: URL, date: Date?) {
        guard let date else { return }
        switch url.pathExtension.lowercased() {
        case "mov", "mp4", "m4v", "qt":
            patchMovieCreationTime(at: url, date: date)
        case "jpg", "jpeg":
            // 走字节级替换，图像数据一个字节都不动（画质零损失）
            ensureJpegCaptureDate(at: url, date: date)
        case "tif", "tiff", "png", "heic", "heif":
            // 这几类走 `CGImageDestinationCopyImageSource`：只换元数据、不重编码像素。
            // HEIC 曾经被排除在外，因为当时用的 `AddImageFromSource` 会重压
            // （9.3MB → 1.6MB）；换成 CopyImageSource 后体积基本不变，
            // 而且 MakerApple 原样保留（实况照片的配对标识就在里面）。
            ensureImageCaptureDate(at: url, date: date)
        default:
            break
        }
    }

    /// EXIF 里的时间格式是固定的 `yyyy:MM:dd HH:mm:ss`，且必须是 POSIX 区域，
    /// 否则某些地区设置下会输出成别的纪年/格式，接收端解析不了。
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()

    /// 文件里是否已经有拍摄时间（只读元数据，不动文件）。
    ///
    /// 有就完全不动 —— 相机的原图都走这条，等于零风险、零损耗。
    private static func hasCaptureDate(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let original = exif[kCGImagePropertyExifDateTimeOriginal] as? String
        else { return false }
        return !original.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// JPEG：**字节级替换 EXIF 段**，图像数据一个字节都不碰。
    ///
    /// 之前用 ImageIO 重写，实测会把整个 JPEG 重新编码（段结构全变了），
    /// 色度被重采样，出来的文件比原图小一截 —— 用户能看出画质差别。
    ///
    /// 为了尽量少动，按三档处理：
    /// 1. 已经有拍摄时间 → 一个字节都不动（`hasCaptureDate` 提前返回）
    /// 2. 三个时间标签都在、只是内容为空/无效 → 就地覆写那 20 字节，TIFF 结构零变化
    /// 3. 缺标签 → 重建 TIFF，但把原有每一条 entry 和全部外部数据都搬过去
    ///    （相机型号、镜头、GPS、MakerNote、缩略图都不会丢）
    private static func ensureJpegCaptureDate(at url: URL, date: Date) {
        guard !hasCaptureDate(url) else { return }
        guard let data = try? Data(contentsOf: url), data.count > 4,
              data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xD8 else { return }

        let base = data.startIndex
        var pos = 2
        var oldExif: Range<Int>?

        // 顺次走各个段，找到第一个 EXIF（APP1 + "Exif\0\0"）。结构有任何异常就放弃，
        // 宁可这张图没补上日期，也不能写出一张打不开的图。
        while pos + 4 <= data.count {
            guard data[base + pos] == 0xFF else { return }
            let marker = data[base + pos + 1]
            if marker == 0xDA { break }        // 到图像数据了，后面不会再有大段
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) {
                pos += 2
                continue
            }
            let len = Int(data[base + pos + 2]) << 8 | Int(data[base + pos + 3])
            guard len >= 2, pos + 2 + len <= data.count else { return }
            if marker == 0xE1, len >= 8 {
                let payload = base + pos + 4
                if String(bytes: data[payload..<payload + 6], encoding: .ascii) == "Exif\0\0" {
                    oldExif = pos..<(pos + 2 + len)
                    break
                }
            }
            pos += 2 + len
        }

        let text = exifDateFormatter.string(from: date)

        guard let range = oldExif else {
            // 本来就没有 EXIF：插一个最小段（没有旧字段可保留）
            let segment = makeExifSegment(orientation: 1, text: text)
            var out = Data([0xFF, 0xD8])
            out.append(contentsOf: segment)
            out.append(data[(base + 2)...])
            try? out.write(to: url)
            return
        }

        // 已有 EXIF：FFE1(2) + 长度(2) + "Exif\0\0"(6) 之后才是 TIFF 本体
        let tiffRange = (base + range.lowerBound + 10)..<(base + range.upperBound)
        var tiff = Array(data[tiffRange])

        // 档 2：能原地写就原地写，结构一个字节都不变
        if patchDateTagsInPlace(&tiff, text: text) {
            var out = data
            out.replaceSubrange(tiffRange, with: tiff)      // 等长替换，索引不变
            try? out.write(to: url)
            return
        }

        // 档 3：重建，但保留所有原有字段
        guard let rebuilt = rebuildExif(tiff, text: text) else { return }
        let payload = Array("Exif".utf8) + [0, 0] + rebuilt
        guard payload.count + 2 <= Int(UInt16.max) else { return }
        let segLen = UInt16(payload.count + 2)

        var out = Data()
        out.append(data[data.startIndex..<(base + range.lowerBound)])   // 前面的段原样留着（APP0 等）
        out.append(contentsOf: [0xFF, 0xE1, UInt8(segLen >> 8), UInt8(segLen & 0xFF)])
        out.append(contentsOf: payload)
        out.append(data[(base + range.upperBound)...])                  // 之后的段和内数据原样
        try? out.write(to: url)
    }

    // MARK: - EXIF 的字节级读写

    /// EXIF 日期字段固定 20 字节：19 个字符 + 结尾 NUL。
    private static func exifStamp(_ text: String) -> [UInt8] {
        var bytes = Array(text.utf8.prefix(19))
        while bytes.count < 20 { bytes.append(0) }
        return bytes
    }

    /// TIFF 里的一条 IFD 条目。
    private struct TiffEntry {
        var tag: UInt16
        var type: UInt16
        var count: UInt32
        /// 4 字节值字段原文。数据内联时就是数据本身；否则是外部数据的偏移。
        var raw: [UInt8]
        /// 长度超过 4 字节时，实际指向的字节内容
        var data: [UInt8]?
    }

    /// 各 TIFF 类型的单元素字节数。遇到不认识的类型就放弃整次重建 ——
    /// 不知道长度就没法安全搬运，宁可这张图不补日期。
    private static func tiffTypeUnit(_ type: UInt16) -> Int? {
        switch type {
        case 1, 2, 6, 7: return 1          // BYTE / ASCII / SBYTE / UNDEFINED
        case 3, 8: return 2                // SHORT / SSHORT
        case 4, 9, 11, 13: return 4        // LONG / SLONG / FLOAT / IFD
        case 5, 10, 12: return 8           // RATIONAL / SRATIONAL / DOUBLE
        default: return nil
        }
    }

    private static func readU16(_ b: [UInt8], _ o: Int, _ little: Bool) -> UInt32? {
        guard o >= 0, o + 2 <= b.count else { return nil }
        let a = UInt32(b[o]), c = UInt32(b[o + 1])
        return little ? (a | (c << 8)) : ((a << 8) | c)
    }

    private static func readU32(_ b: [UInt8], _ o: Int, _ little: Bool) -> UInt32? {
        guard o >= 0, o + 4 <= b.count else { return nil }
        guard let lo = readU16(b, o, little), let hi = readU16(b, o + 2, little) else { return nil }
        return little ? (lo | (hi << 16)) : ((lo << 16) | hi)
    }

    private static func writeU16(_ b: inout [UInt8], _ o: Int, _ v: UInt16, _ little: Bool) {
        guard o >= 0, o + 2 <= b.count else { return }
        if little {
            b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8(v >> 8)
        } else {
            b[o] = UInt8(v >> 8); b[o + 1] = UInt8(v & 0xFF)
        }
    }

    private static func writeU32(_ b: inout [UInt8], _ o: Int, _ v: UInt32, _ little: Bool) {
        guard o >= 0, o + 4 <= b.count else { return }
        let bytes = u32Bytes(v, little)
        for k in 0..<4 { b[o + k] = bytes[k] }
    }

    private static func u32Bytes(_ v: UInt32, _ little: Bool) -> [UInt8] {
        little
            ? [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
            : [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    /// 读 TIFF 头：字节序 + IFD0 偏移。
    private static func tiffHeader(_ tiff: [UInt8]) -> (little: Bool, ifd0: Int)? {
        guard tiff.count >= 8 else { return nil }
        let little: Bool
        if tiff[0] == 0x49, tiff[1] == 0x49 { little = true }
        else if tiff[0] == 0x4D, tiff[1] == 0x4D { little = false }
        else { return nil }
        guard let off = readU32(tiff, 4, little), off >= 8, Int(off) < tiff.count else { return nil }
        return (little, Int(off))
    }

    /// 解析一个 IFD，返回条目列表和下一个 IFD 的偏移。任何越界都返回 nil。
    private static func parseTiffIFD(_ tiff: [UInt8], at offset: Int, _ little: Bool)
        -> (entries: [TiffEntry], next: UInt32)? {
        guard let n = readU16(tiff, offset, little) else { return nil }
        let count = Int(n)
        guard count <= 1024, offset + 2 + count * 12 + 4 <= tiff.count else { return nil }

        var entries: [TiffEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let e = offset + 2 + i * 12
            guard let tag = readU16(tiff, e, little),
                  let type = readU16(tiff, e + 2, little),
                  let cnt = readU32(tiff, e + 4, little),
                  let unit = tiffTypeUnit(UInt16(type)) else { return nil }

            let size = unit * Int(cnt)
            var entry = TiffEntry(tag: UInt16(tag), type: UInt16(type), count: cnt,
                                  raw: Array(tiff[(e + 8)..<(e + 12)]), data: nil)
            if size > 4 {
                guard let off = readU32(tiff, e + 8, little), off > 0,
                      Int(off) + size <= tiff.count else { return nil }
                entry.data = Array(tiff[Int(off)..<(Int(off) + size)])
            }
            entries.append(entry)
        }
        guard let next = readU32(tiff, offset + 2 + count * 12, little) else { return nil }
        return (entries, next)
    }

    /// 档 2：三个时间标签都在、且都能就地写满 20 字节时，直接覆写。
    ///
    /// 这是最理想的情况 —— 连 TIFF 重排都省了，相机参数、MakerNote 的偏移
    /// 全都不受影响。返回 `false` 表示没法原地改，交给重建处理。
    private static func patchDateTagsInPlace(_ tiff: inout [UInt8], text: String) -> Bool {
        guard let (little, ifd0Off) = tiffHeader(tiff),
              let (ifd0, _) = parseTiffIFD(tiff, at: ifd0Off, little),
              let exifPtr = ifd0.first(where: { $0.tag == 0x8769 }),
              let exifOff = readU32(exifPtr.raw, 0, little).map(Int.init),
              let (exif, _) = parseTiffIFD(tiff, at: exifOff, little) else { return false }

        // 三个标签必须齐全，缺一个就得走重建（重建会重排全部偏移）
        var targets: [Int] = []
        for (entries, tag) in [(ifd0, UInt16(0x0132)),
                               (exif, UInt16(0x9003)),
                               (exif, UInt16(0x9004))] {
            guard let entry = entries.first(where: { $0.tag == tag }),
                  entry.type == 2,                       // ASCII
                  entry.count >= 20,
                  let body = entry.data, body.count >= 20,
                  let off = entryOffsetIn(tiff, entry: entry, little: little),
                  off + 20 <= tiff.count else { return false }
            targets.append(off)
        }

        let stamp = exifStamp(text)
        for off in targets {
            tiff.replaceSubrange(off..<(off + 20), with: stamp)
        }
        return true
    }

    /// 找到一条 entry 的外部数据在原 TIFF 里的偏移。内联条目返回 nil。
    private static func entryOffsetIn(_ tiff: [UInt8], entry: TiffEntry, little: Bool) -> Int? {
        guard entry.data != nil else { return nil }
        // 外部数据的条目，值字段里存的就是偏移（`parseTiffIFD` 原样保留了这 4 字节）
        return readU32(entry.raw, 0, little).map(Int.init)
    }

    /// 手工拼一个只含「方向 + 三个时间标签」的 EXIF 段。
    /// 小端（"II"）写，布局固定，偏移是算出来的：
    ///  0  TIFF 头 8 字节 → 8 IFD0（3 条，42 字节）→ 50 ExifIFD（2 条，30 字节）→ 80 字符串区
    private static func makeExifSegment(orientation: UInt16, text: String) -> [UInt8] {
        var stamp = Array(text.utf8)
        if stamp.count > 19 { stamp = Array(stamp.prefix(19)) }
        while stamp.count < 20 { stamp.append(0) }

        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func le32(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ value: [UInt8]) -> [UInt8] {
            le16(tag) + le16(type) + le32(count) + value
        }

        let exifIFDOffset: UInt32 = 50
        let dateOffset: UInt32 = 80
        let digitizedOffset: UInt32 = 100

        var tiff: [UInt8] = []
        tiff += [0x49, 0x49]                                       // "II"：小端
        tiff += le16(42)
        tiff += le32(8)                                            // IFD0 偏移

        tiff += le16(3)                                            // IFD0 条目数
        tiff += entry(0x0112, 3, 1, le16(orientation) + [0, 0])    // Orientation
        tiff += entry(0x0132, 2, 20, le32(dateOffset))             // DateTime
        tiff += entry(0x8769, 4, 1, le32(exifIFDOffset))           // ExifIFD 指针
        tiff += le32(0)

        tiff += le16(2)                                            // ExifIFD 条目数
        tiff += entry(0x9003, 2, 20, le32(dateOffset))             // DateTimeOriginal
        tiff += entry(0x9004, 2, 20, le32(digitizedOffset))        // DateTimeDigitized
        tiff += le32(0)

        tiff += stamp                                              // 80
        tiff += stamp                                              // 100

        let payload = Array("Exif".utf8) + [0, 0] + tiff
        let length = UInt16(payload.count + 2)
        return [0xFF, 0xE1, UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }

    /// 档 3：重建 TIFF，**保留原有每一条 entry 和全部外部数据**，只补上缺的时间标签。
    ///
    /// 搬过去的东西包括：相机厂商 / 型号、镜头、光圈快门 ISO、GPS、MakerNote、
    /// 缩略图（含 IFD1 里的 JPEGInterchangeFormat），以及所有不认识的自定义标签。
    /// 旧实现是"造一个只含方向 + 三个时间的最小 EXIF"，等于把这些全丢了。
    ///
    /// 布局（偏移从 TIFF 头算起）：
    /// ```
    /// 0            8 字节头
    /// 8            IFD0
    /// ...          ExifIFD → Interop → GPS → IFD1（缩略图的 IFD）
    /// ...          数据区：各 entry 的外部数据，缩略图字节
    /// ```
    /// 已知局限：MakerNote 内部若硬编码了「相对 TIFF 头的绝对偏移」，重排后会失效，
    /// 某些厂商的私有字段可能读不准。这只影响元数据展示，不影响图片本身，
    /// 而拍摄时间走的是 DateTimeOriginal，不受影响。
    private static func rebuildExif(_ tiff: [UInt8], text: String) -> [UInt8]? {
        guard let (little, ifd0Off) = tiffHeader(tiff),
              let (ifd0In, ifd0Next) = parseTiffIFD(tiff, at: ifd0Off, little) else { return nil }

        func pointerTarget(_ entries: [TiffEntry], _ tag: UInt16) -> Int? {
            guard let e = entries.first(where: { $0.tag == tag }),
                  let v = readU32(e.raw, 0, little) else { return nil }
            return Int(v)
        }

        var ifd0 = ifd0In
        var exif: [TiffEntry] = []
        var interop: [TiffEntry] = []
        var gps: [TiffEntry] = []
        var ifd1: [TiffEntry] = []

        if let off = pointerTarget(ifd0, 0x8769) {
            guard let (e, _) = parseTiffIFD(tiff, at: off, little) else { return nil }
            exif = e
        }
        if let off = pointerTarget(exif, 0xA005) {
            guard let (e, _) = parseTiffIFD(tiff, at: off, little) else { return nil }
            interop = e
        }
        if let off = pointerTarget(ifd0, 0x8825) {
            guard let (e, _) = parseTiffIFD(tiff, at: off, little) else { return nil }
            gps = e
        }
        if ifd0Next != 0, let (e, _) = parseTiffIFD(tiff, at: Int(ifd0Next), little) {
            ifd1 = e
        }

        // 缩略图：0x0201 指向偏移、0x0202 是长度。取不到就把这两个标签摘掉，
        // 免得留下一条指向新文件里随机位置的悬空偏移。
        var thumb: [UInt8]?
        if let offEntry = ifd1.first(where: { $0.tag == 0x0201 }),
           let lenEntry = ifd1.first(where: { $0.tag == 0x0202 }),
           let off = readU32(offEntry.raw, 0, little).map(Int.init),
           let len = readU32(lenEntry.raw, 0, little).map(Int.init),
           off > 0, len > 0, off + len <= tiff.count {
            thumb = Array(tiff[off..<(off + len)])
        }
        if thumb == nil {
            ifd1.removeAll { $0.tag == 0x0201 || $0.tag == 0x0202 }
        }

        let stamp = exifStamp(text)

        // 补齐时间标签。已有标签就地换内容，长度不够就整条换掉。
        func upsert(_ entries: inout [TiffEntry], tag: UInt16) {
            guard let i = entries.firstIndex(where: { $0.tag == tag }) else {
                entries.append(TiffEntry(tag: tag, type: 2, count: 20,
                                         raw: [0, 0, 0, 0], data: stamp))
                return
            }
            var e = entries[i]
            if var body = e.data, body.count >= 20 {
                body.replaceSubrange(0..<20, with: stamp)   // 多余的字节留着不动
                e.data = body
            } else {
                e.type = 2
                e.count = 20
                e.data = stamp
            }
            entries[i] = e
        }

        upsert(&ifd0, tag: 0x0132)      // DateTime
        upsert(&exif, tag: 0x9003)      // DateTimeOriginal
        upsert(&exif, tag: 0x9004)      // DateTimeDigitized

        // 指针标签先占好位置（数量会影响后面算偏移），值等偏移定下来再写
        func ensurePointer(_ entries: inout [TiffEntry], tag: UInt16) {
            guard !entries.contains(where: { $0.tag == tag }) else { return }
            entries.append(TiffEntry(tag: tag, type: 4, count: 1, raw: [0, 0, 0, 0], data: nil))
        }
        ensurePointer(&ifd0, tag: 0x8769)                 // ExifIFD
        if !gps.isEmpty { ensurePointer(&ifd0, tag: 0x8825) }
        if !interop.isEmpty { ensurePointer(&exif, tag: 0xA005) }

        // TIFF 规范要求 IFD 内按 tag 升序，照做（大多数读取器容忍无序，但升序更保险）
        ifd0.sort { $0.tag < $1.tag }
        exif.sort { $0.tag < $1.tag }
        interop.sort { $0.tag < $1.tag }
        gps.sort { $0.tag < $1.tag }
        ifd1.sort { $0.tag < $1.tag }

        let ifd0At = 8
        let exifAt = ifd0At + 2 + ifd0.count * 12 + 4
        let interopAt = exifAt + 2 + exif.count * 12 + 4
        let gpsAt = interopAt + (interop.isEmpty ? 0 : 2 + interop.count * 12 + 4)
        let ifd1At = gpsAt + (gps.isEmpty ? 0 : 2 + gps.count * 12 + 4)
        let dataAt = ifd1At + (ifd1.isEmpty ? 0 : 2 + ifd1.count * 12 + 4)

        func setPointer(_ entries: inout [TiffEntry], tag: UInt16, to value: Int) {
            guard let i = entries.firstIndex(where: { $0.tag == tag }) else { return }
            entries[i].raw = u32Bytes(UInt32(value), little)
            entries[i].data = nil
        }
        setPointer(&ifd0, tag: 0x8769, to: exifAt)
        if !gps.isEmpty { setPointer(&ifd0, tag: 0x8825, to: gpsAt) }
        if !interop.isEmpty { setPointer(&exif, tag: 0xA005, to: interopAt) }

        // 分配数据区：按 IFD 顺序依次排下去，缩略图排在最后
        var cursor = dataAt
        var blob: [UInt8] = []
        func allocate(_ entries: inout [TiffEntry]) {
            for i in entries.indices {
                guard let body = entries[i].data else { continue }
                entries[i].raw = u32Bytes(UInt32(cursor), little)
                blob.append(contentsOf: body)
                cursor += body.count
            }
        }
        allocate(&ifd0)
        allocate(&exif)
        allocate(&interop)
        allocate(&gps)
        if let thumb {
            if let i = ifd1.firstIndex(where: { $0.tag == 0x0201 }) {
                ifd1[i].raw = u32Bytes(UInt32(cursor), little)
            }
            blob.append(contentsOf: thumb)
            cursor += thumb.count
        }
        allocate(&ifd1)

        // 写回去
        var out = [UInt8](repeating: 0, count: dataAt)
        out[0] = little ? 0x49 : 0x4D
        out[1] = little ? 0x49 : 0x4D
        writeU16(&out, 2, 42, little)
        writeU32(&out, 4, UInt32(ifd0At), little)

        func emit(_ entries: [TiffEntry], at offset: Int, next: UInt32) {
            writeU16(&out, offset, UInt16(entries.count), little)
            for (i, e) in entries.enumerated() {
                let p = offset + 2 + i * 12
                writeU16(&out, p, e.tag, little)
                writeU16(&out, p + 2, e.type, little)
                writeU32(&out, p + 4, e.count, little)
                for k in 0..<4 { out[p + 8 + k] = e.raw[k] }
            }
            writeU32(&out, offset + 2 + entries.count * 12, next, little)
        }

        // IFD0 的 next 指针要指回缩略图 IFD（IFD1），写 0 的话缩略图就孤立了
        emit(ifd0, at: ifd0At, next: ifd1.isEmpty ? 0 : UInt32(ifd1At))
        emit(exif, at: exifAt, next: 0)
        if !interop.isEmpty { emit(interop, at: interopAt, next: 0) }
        if !gps.isEmpty { emit(gps, at: gpsAt, next: 0) }
        if !ifd1.isEmpty { emit(ifd1, at: ifd1At, next: 0) }

        out.append(contentsOf: blob)
        return out
    }

    /// PNG / TIFF 这类少见格式走 ImageIO 重写兜底。
    /// JPEG 不用它 —— 重写会把整张图重新编码，画质有损，见 `ensureJpegCaptureDate`。
    /// HEIC / TIF / PNG / 实况静态图：用 `CGImageDestinationCopyImageSource` 补写拍摄时间。
    ///
    /// 这里刻意**不用** `CGImageDestinationAddImageFromSource` —— 那条路会把整张图
    /// 重新压缩编码，实测 9.3MB 的 HEIC 被压到 1.6MB，画质肉眼可见地掉；
    /// 而 HEIC 恰恰是 iPhone 原图和实况照片静态图的主流格式，绝不能重编码。
    ///
    /// `CopyImageSource` 是「复制图像源」：像素数据原样搬运，只替换元数据块。
    /// 本机实测（32756 字节的 HEIC）输出 33544 字节 —— 只多 788 字节纯元数据，
    /// 像素尺寸不变，说明确实没有重编码。
    ///
    /// 三个坑（都踩过了，别再改回去）：
    /// 1. `kCGImageDestinationMetadata` 必须传 **`CGMutableImageMetadata`**，
    ///    传字典会静默失败（返回 false 且报 "must be a CGImageMetadataRef"）；
    /// 2. copy 成功后**不要**再调 `CGImageDestinationFinalize` —— 它内部已经写完了，
    ///    这里再调会返回 false，让人误判成失败；
    /// 3. 实况静态图要 `requireMakerApple`：改完校验 `{MakerApple}` 还在不在，
    ///    不在就丢弃结果、保留原文件，宁可这张不补也不能弄断它和配对视频的绑定。
    private static func ensureImageCaptureDate(at url: URL,
                                               date: Date,
                                               requireMakerApple: Bool = false) {
        guard !hasCaptureDate(url) else { return }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return }

        // 实况静态图：记下原本有没有配对标识，改完要核对
        let hadMakerApple = requireMakerApple && hasMakerApple(url)

        // 用现有元数据的可变副本改属性；没有元数据就从空的新建
        let meta: CGMutableImageMetadata
        if let base = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
           let copy = CGImageMetadataCreateMutableCopy(base) {
            meta = copy
        } else {
            meta = CGImageMetadataCreateMutable()
        }

        let text = exifDateFormatter.string(from: date) as CFString
        CGImageMetadataSetValueMatchingImageProperty(
            meta, kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeOriginal, text)
        CGImageMetadataSetValueMatchingImageProperty(
            meta, kCGImagePropertyExifDictionary, kCGImagePropertyExifDateTimeDigitized, text)
        CGImageMetadataSetValueMatchingImageProperty(
            meta, kCGImagePropertyTIFFDictionary, kCGImagePropertyTIFFDateTime, text)

        // 先写临时文件再整体替换：写到一半失败也不会把原文件弄坏
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent("wb-\(UUID().uuidString).\(url.pathExtension)")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, type, 1, nil) else { return }

        var error: Unmanaged<CFError>?
        let ok = CGImageDestinationCopyImageSource(
            dest, src,
            [kCGImageDestinationMetadata: meta] as CFDictionary,
            &error
        )
        guard ok else {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        // 保护：原本有配对标识、改完却没了 → 丢弃结果，保留原文件
        if hadMakerApple && !hasMakerApple(tmp) {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        // 原子替换。原来是「先删原文件、再 move 临时文件」—— move 一旦失败，
        // 原文件已经没了，等于把用户的照片弄丢（实况的静态图丢了，配对视频也就废了）。
        // replaceItemAt 由文件系统保证原子性：要么换成新的，要么原样不动。
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            print("[SlideShow] 替换 \(url.lastPathComponent) 失败，保留原文件：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// 文件里有没有 Apple 的 MakerNote（实况照片的配对标识 key 17 就住在里面）。
    private static func hasMakerApple(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let maker = props["{MakerApple}" as CFString] as? [CFString: Any] else {
            return false
        }
        return !maker.isEmpty
    }

    /// 视频：直接改 mp4/mov 容器里 `mvhd`（整段媒体）和 `tkhd`（每条轨道）的创建/修改时间。
    ///
    /// 这里故意**不重新封装**：`AVAssetExportSession` 走 passthrough 时不允许改元数据，
    /// 一改就得重新编码，画质和时间都不划算。而这几个字段是两个 32 位（或 64 位）整数，
    /// 定长、位置由 offset 算出，原地覆写即可，音视频数据一个字节都不动。
    private static func patchMovieCreationTime(at url: URL, date: Date) {
        guard var data = try? Data(contentsOf: url), !data.isEmpty else { return }
        let base = data.startIndex

        // MP4/MOV 的时间基准是 1904-01-01 00:00:00 UTC
        let seconds = max(0.0, date.timeIntervalSince1970 + 2_082_844_800)

        func be32(_ offset: Int) -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else { return 0 }
            let i = base + offset
            return (UInt32(data[i]) << 24) | (UInt32(data[i + 1]) << 16)
                 | (UInt32(data[i + 2]) << 8) | UInt32(data[i + 3])
        }

        func be64(_ offset: Int) -> UInt64 {
            guard offset >= 0, offset + 8 <= data.count else { return 0 }
            return (UInt64(be32(offset)) << 32) | UInt64(be32(offset + 4))
        }

        /// 命中的时间字段：(起始偏移, 是否 64 位)
        var hits: [(offset: Int, wide: Bool)] = []

        /// 递归走 box 树。只往容器类 box 里钻，不认识的就整块跳过。
        func walk(from start: Int, to end: Int) {
            var pos = start
            while pos + 8 <= end {
                var size = Int(be32(pos))
                let typeStart = base + pos + 4
                let type = String(bytes: data[typeStart..<typeStart + 4], encoding: .ascii) ?? ""
                var header = 8

                if size == 1 {
                    // size == 1 表示后面跟一个 64 位的扩展长度
                    guard pos + 16 <= end else { return }
                    size = Int(be64(pos + 8))
                    header = 16
                } else if size == 0 {
                    // size == 0 表示「一直到文件尾」
                    size = end - pos
                }

                // 长度非法就停：宁可什么都不改，也别把文件写坏
                guard size >= header, pos + size <= end else { return }

                switch type {
                case "moov", "trak", "mdia", "minf", "stbl":
                    walk(from: pos + header, to: pos + size)
                case "mvhd", "tkhd":
                    let version = data[base + pos + header]
                    if version == 1 {
                        guard pos + header + 20 <= end else { break }
                        hits.append((pos + header + 4, true))    // creation_time
                        hits.append((pos + header + 12, true))   // modification_time
                    } else {
                        guard pos + header + 12 <= end else { break }
                        hits.append((pos + header + 4, false))
                        hits.append((pos + header + 8, false))
                    }
                default:
                    break
                }
                pos += size
            }
        }

        walk(from: 0, to: data.count)
        guard !hits.isEmpty else { return }

        for hit in hits {
            if hit.wide {
                let value = UInt64(seconds)
                for k in 0..<8 {
                    let idx = base + hit.offset + k
                    guard idx < data.endIndex else { break }
                    data[idx] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(7 - k)))
                }
            } else {
                let value = UInt32(truncatingIfNeeded: UInt64(seconds))
                for k in 0..<4 {
                    let idx = base + hit.offset + k
                    guard idx < data.endIndex else { break }
                    data[idx] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(3 - k)))
                }
            }
        }
        // 写回失败不抛给调用方（文件内容仍然可用，只是容器里的时间没改），
        // 但一定要留痕：否则"日期没补上"这件事在排查时完全无线索。
        do {
            try data.write(to: url)
        } catch {
            print("[SlideShow] 改写 \(url.lastPathComponent) 的容器时间失败：\(error.localizedDescription)")
        }
    }

    private static func stamp(_ url: URL, with date: Date?) {
        guard let date else { return }
        var target = url
        var values = URLResourceValues()
        values.creationDate = date
        values.contentModificationDate = date
        if (try? target.setResourceValues(values)) != nil { return }
        try? FileManager.default.setAttributes(
            [.creationDate: date, .modificationDate: date],
            ofItemAtPath: url.path
        )
    }

    /// 用 PHAssetResourceManager 把资源写到指定路径，后台线程同步等待结果。
    private static func writeResource(_ resource: PHAssetResource, to url: URL) -> Bool {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true   // 资源只在 iCloud 上时允许下载
        var ok = false
        let sem = DispatchSemaphore(value: 0)
        PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
            ok = (error == nil)
            sem.signal()
        }
        // 大文件从 iCloud 下载可能要几分钟，但绝不能无限等：无超时的 wait 会让整次导出
        // 永久卡住，UI 上就是一直转圈（调用方是后台队列，用户看不到任何进展）。
        if sem.wait(timeout: .now() + 180) == .timedOut { return false }
        return ok
    }

    func loadAssets() {
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: !selection.sortReversed)]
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
                let type: MediaItem.MediaType
                if asset.mediaType == .video {
                    type = .video
                } else if asset.mediaSubtypes.contains(.photoLive) {
                    type = .livePhoto
                } else {
                    type = .photo
                }
                items.append(MediaItem(type: type,
                                       assetId: asset.localIdentifier,
                                       date: asset.creationDate,
                                       duration: asset.duration))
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
    /// 查看器内部维护一份可变副本：在这里删掉一张后要立刻移除并切到相邻张，
    /// 不能等父级的异步回调 —— 父级传进来的数组只是快照，改了也传不回来。
    @State private var localItems: [MediaItem]
    @Binding var selectedItems: Set<UUID>
    let startIndex: Int
    let onPlay: () -> Void
    let onDismiss: () -> Void
    /// 请求父级真正删除某个资产。
    /// completion(success, message)：message 非 nil 表示真出错（要弹提示）；
    /// 用户在系统确认框点取消时 success 为 false 且 message 为 nil，静默处理即可。
    let onDelete: (MediaItem, @escaping (Bool, String?) -> Void) -> Void
    /// 修正日期后通知父级刷新网格（删了旧图 + 加了新图，不重载看不到变化）。
    let onFixedDate: () -> Void

    @State private var index: Int
    @State private var showUI = true
    @State private var hideTask: Task<Void, Never>?
    // 分享：导出中、失败提示
    @State private var exporting = false
    @State private var actionError: String?
    // 删除进行中：系统自己的确认弹窗已经挡了一层，这里再挡一次连点
    @State private var deleting = false
    // 修正日期保存中：对 live 照片补拍摄日期并写回相册
    @State private var fixingDate = false
    @State private var fixMessage: String?
    // 分享流程：和网格里同一套，一个 sheet 两段走（系统选择器 → 分享面板）
    @State private var shareFlowShown = false
    @State private var shareStage: ShareStage = .share
    @State private var pendingPickerIds: [String] = []
    @State private var pendingShareItems: [Any] = []

    init(items: [MediaItem], startIndex: Int, selectedItems: Binding<Set<UUID>>,
         onPlay: @escaping () -> Void,
         onDelete: @escaping (MediaItem, @escaping (Bool, String?) -> Void) -> Void,
         onFixedDate: @escaping () -> Void,
         onDismiss: @escaping () -> Void) {
        self._localItems = State(initialValue: items)
        self._selectedItems = selectedItems
        self.startIndex = startIndex
        self.onPlay = onPlay
        self.onDelete = onDelete
        self.onFixedDate = onFixedDate
        self.onDismiss = onDismiss
        self._index = State(initialValue: startIndex)
    }

    var currentID: UUID? {
        localItems.indices.contains(index) ? localItems[index].id : nil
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
                // 用 MediaItem.id 做身份，不能用下标：删除中间那张后，后面所有页的下标整体前移，
                // SwiftUI 会把它们当成「同一个视图换了内容」，ViewerVideoView / LivePhotoView 的
                // @State（player、started、didStart）就跟着错位复用 —— 表现为新视频页不加载、
                // 或者在别的页上继续出声。
                ForEach(Array(localItems.enumerated()), id: \.element.id) { i, item in
                    page(for: item, isCurrent: i == index, showUI: showUI)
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
        // 分享/导出失败、删除失败都走这一个提示，避免各开一个 alert 打架
        .alert("操作失败", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .alert("修正日期", isPresented: Binding(
            get: { fixMessage != nil },
            set: { if !$0 { fixMessage = nil } }
        )) {
            Button("好", role: .cancel) { fixMessage = nil }
        } message: {
            Text(fixMessage ?? "")
        }
        .sheet(isPresented: $shareFlowShown) {
            if shareStage == .picker {
                SystemPhotoPicker(assetIds: pendingPickerIds) { providers in
                    shareFlowShown = false
                    guard !providers.isEmpty else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        pendingShareItems = providers
                        shareStage = .share
                        shareFlowShown = true
                    }
                }
            } else {
                ShareSheet(items: pendingShareItems)
            }
        }
    }

    /// 点画面：切换控件显隐
    func toggleUI() {
        withAnimation(.easeInOut(duration: 0.2)) { showUI.toggle() }
        if showUI { scheduleHideUI() }
    }

    /// 控件显示 3 秒后自动淡出，免得一直挡着画面（和系统相册一致）。
    /// 视频和实况图片例外：它们的画面由 UIKit 视图接管，点击事件到不了 SwiftUI，
    /// 一旦隐藏就再也唤不回来。
    func scheduleHideUI() {
        hideTask?.cancel()
        guard localItems.indices.contains(index), localItems[index].type == .photo else { return }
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
        } else if item.type == .livePhoto {
            // 查看器里自动循环播放；单击切换控件，长按重播。
            // isActive 必须有：TabView 预加载相邻页时，非当前页不能出声
            LivePhotoView(assetId: item.assetId,
                          autoplay: true,
                          isActive: isCurrent,
                          onTap: { toggleUI() },
                          loops: true)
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

            HStack(spacing: 10) {
                Text("\(index + 1) / \(localItems.count)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.black)
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(Color.white, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)

                // 选择和播放原来在底部，改到右上角，和返回键同一套白色圆样式
                selectButton
                if !selectedItems.isEmpty {
                    playButton
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    /// 底部整体：操作按钮（分享 / 删除）+ 缩略图胶片带，
    /// 模仿系统相册「查看时就能直接操作」的三层结构，
    /// 视频控制条在视频页内部，靠 padding 让位到这里上方
    var bottomStack: some View {
        VStack(spacing: 10) {
            actionRow
            filmStrip
        }
        .padding(.bottom, 10)
    }

    /// 分享 / 删除：和系统相册一致，进到查看器里就能对当前这张直接操作，
    /// 不必先退回网格进选择模式
    var actionRow: some View {
        HStack(spacing: 26) {
            Button(action: shareCurrent) {
                Group {
                    if exporting {
                        ProgressView().tint(.black)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(.black)
                    }
                }
                .frame(width: 44, height: 44)
                .background(Color.white, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
            .buttonStyle(.plain)
            .disabled(exporting)

            // 实况照片：修正拍摄日期后存回相册，之后从系统相册分享才带得上时间
            if localItems.indices.contains(index), localItems[index].type == .livePhoto {
                Button(action: fixDateAndSave) {
                    Group {
                        if fixingDate {
                            ProgressView().tint(.black)
                        } else {
                            Image(systemName: "calendar.badge.clock")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundColor(.black)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .background(Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .disabled(fixingDate || exporting)
            }

            Button(action: deleteCurrent) {
                Image(systemName: "trash")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundColor(.red)
                    .frame(width: 44, height: 44)
                    .background(Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        // 吸收点击：这一条不能触发「点画面隐藏控件」
        .onTapGesture { }
    }

    /// 缩略图胶片带：一排小图，当前那张高亮，点一下直接跳到那张
    var filmStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(Array(localItems.enumerated()), id: \.element.id) { i, item in
                        Button(action: { index = i }) {
                            MediaThumbnailView(item: item, side: 46)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(i == index ? Color.white : Color.clear, lineWidth: 2)
                                )
                                .opacity(i == index ? 1 : 0.55)
                        }
                        .buttonStyle(.plain)
                        .id(item.id)      // 滚动定位也用稳定 id，别用下标
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            .frame(height: 54)
            .onChange(of: index) { _, newValue in
                // 身份改成 item.id 后，scrollTo 也要按 id 定位（下标已经不唯一了）
                guard localItems.indices.contains(newValue) else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(localItems[newValue].id, anchor: .center)
                }
            }
        }
        .onTapGesture { }     // 吸收点击，避免误触发「隐藏控件」
    }

    /// 选择 / 取消：文字胶囊按钮，点一下切换当前这张的勾选状态。
    var selectButton: some View {
        Button(action: toggleSelection) {
            Text(currentSelected ? "取消" : "选择")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.black)
                .padding(.horizontal, 16)
                .frame(height: 38)
                .background(Color.white, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    /// 播放幻灯片。图标用系统相册「开始播放幻灯片放映」那个（play.rectangle）。
    var playButton: some View {
        Button(action: onPlay) {
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(.black)
                .frame(width: 38, height: 38)
                .background(Color.white, in: Circle())
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    func toggleSelection() {
        guard let id = currentID else { return }
        if selectedItems.contains(id) { selectedItems.remove(id) }
        else { selectedItems.insert(id) }
    }

    // MARK: - 查看器内的操作

    /// 分享当前这张。
    /// 实况照片 → 系统选择器转发（系统造的条目）；普通照片/视频 → 散文件裸 URL + 顶部预览。
    func shareCurrent() {
        guard localItems.indices.contains(index), !exporting else { return }
        let assetId = localItems[index].assetId

        // 实况照片 → 走系统选择器转发（系统造的条目 OPPO 才认）
        if AlbumContent.useLivePhotoPickerRelay, AlbumContent.containsLivePhoto([assetId]) {
            pendingPickerIds = [assetId]
            shareStage = .picker
            shareFlowShown = true
            return
        }

        if AlbumContent.useSystemPickerShare {
            pendingPickerIds = [assetId]
            shareStage = .picker
            shareFlowShown = true
            return
        }

        exporting = true
        DispatchQueue.global(qos: .userInitiated).async {
            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
            var items: [Any] = []
            if let asset = fetch.firstObject {
                let preview = AlbumContent.previewSource(for: asset)
                for url in AlbumContent.shareItems(for: AlbumContent.exportAssetToTemporaryFiles(asset)) {
                    items.append(SharePreviewSource(item: url,
                                                    title: preview.title,
                                                    thumbnail: preview.thumbnail))
                }
            }

            DispatchQueue.main.async {
                exporting = false
                if items.isEmpty {
                    actionError = "导出失败，可能是 iCloud 里的原图还没下载完，联网后重试"
                    return
                }
                pendingShareItems = items
                shareStage = .share
                shareFlowShown = true
            }
        }
    }

    /// 修正当前实况照片的拍摄日期并保存回相册。
    /// 保存成功后引导用户去系统相册分享 —— 这是发「真·实况」且带对日期的唯一路径。
    func fixDateAndSave() {
        guard localItems.indices.contains(index), !fixingDate else { return }
        let assetId = localItems[index].assetId
        fixingDate = true

        DispatchQueue.global(qos: .userInitiated).async {
            let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
            guard let asset = fetch.firstObject else {
                DispatchQueue.main.async {
                    fixingDate = false
                    fixMessage = "找不到这张照片，可能已被删除"
                }
                return
            }
            AlbumContent.fixDateAndSaveToLibrary(asset, deleteOriginal: true) { ok, originalDeleted, message in
                fixingDate = false
                guard ok else {
                    fixMessage = message ?? "保存失败"
                    return
                }
                fixMessage = message ?? "已保存修正后的照片，请到系统相册分享它"

                // 原图真的被删了 → 从查看器本地副本摘掉，切到相邻张；
                // 否则（原图保留）当前这张还在，不用动。
                if originalDeleted, let pos = localItems.firstIndex(where: { $0.assetId == assetId }) {
                    selectedItems.remove(localItems[pos].id)
                    localItems.remove(at: pos)
                    if localItems.isEmpty {
                        onDismiss()
                    } else {
                        index = min(pos, localItems.count - 1)
                        showUI = true
                        scheduleHideUI()
                    }
                }
                // 无论删没删原图，相册里都多了一张新照片，通知父级刷新
                onFixedDate()
            }
        }
    }

    /// 删除当前这张。删完立刻从本地副本里摘掉并切到相邻那张，
    /// 不能等父级重载 —— 父级重载是异步的，这中间 TabView 还按旧下标渲染会越界。
    func deleteCurrent() {
        guard localItems.indices.contains(index), !deleting else { return }
        let item = localItems[index]
        deleting = true

        onDelete(item) { ok, message in
            deleting = false
            if let message { actionError = message }
            guard ok else { return }   // 取消或失败：取消什么都不做，失败已经弹了提示

            selectedItems.remove(item.id)
            guard let pos = localItems.firstIndex(where: { $0.id == item.id }) else { return }
            localItems.remove(at: pos)

            if localItems.isEmpty {
                // 最后一张也删掉了，查看器没有可显示的内容，直接收起
                onDismiss()
                return
            }
            // 删的是最后一张就往前挪一格，否则停在原下标（自然显示原来后一张）
            index = min(pos, localItems.count - 1)
            showUI = true
            scheduleHideUI()
        }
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
    /// `timeObserver` 当时注册在哪个 player 上。移除必须用同一个实例 ——
    /// 拿新 player 去移除旧 observer 会抛 `NSInvalidArgumentException`。
    @State private var observedPlayer: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    /// 加载兜底超时（见 `load()`）
    @State private var timeoutWork: DispatchWorkItem?
    /// 手指按在进度条上时不要接受定时器的更新
    @State private var scrubbing = false

    var body: some View {
        ZStack {
            Color.black
            if let player {
                PlayerLayerView(player: player)
            } else if failed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle).foregroundColor(.secondary)
                    Text("无法播放这个视频")
                        .font(.footnote).foregroundColor(.secondary)
                    Text("可能是 iCloud 里的原片还没下载完")
                        .font(.caption2).foregroundColor(.secondary)
                    Button("重试") { retry() }
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 16)
                        .frame(height: 34)
                        .background(Color.white, in: Capsule())
                        .foregroundColor(.black)
                        .padding(.top, 4)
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

        // 兜底超时：iCloud 视频在弱网下 requestPlayerItem 可能长时间不回调，
        // 没有这道保险，用户会一直盯着转圈，也不知道该等还是该退出。
        // 到点还没拿到就切到失败态，那里有「重试」按钮。
        timeoutWork?.cancel()
        let work = DispatchWorkItem { if player == nil { failed = true } }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)

        PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) { item, _ in
            DispatchQueue.main.async {
                timeoutWork?.cancel()
                timeoutWork = nil
                guard let item else { failed = true; return }
                let p = AVPlayer(playerItem: item)
                player = p
                observe(p)
                if active { p.play(); isPlaying = true }   // 加载期间如果已经滑走，就不要出声
            }
        }
    }

    /// 失败后手动重试：把状态清干净再走一遍加载。
    func retry() {
        teardown()
        failed = false
        started = false
        active = isCurrent
        load()
    }

    /// 每 0.1 秒刷新一次进度条
    func observe(_ p: AVPlayer) {
        // 移除时必须用「当初注册它的那个 player」。之前写成 p.removeTimeObserver(...)，
        // p 是新的 player，旧 observer 却挂在旧 player 上 —— 一旦真的走到这条路径，
        // AVFoundation 会抛 NSInvalidArgumentException 直接崩溃。
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        observedPlayer = p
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
            // 查看器里循环播放当前视频：回到开头继续，不进入「已播完」状态
            p.seek(to: .zero) { _ in
                DispatchQueue.main.async {
                    guard active else { return }
                    p.play()
                    isPlaying = true
                    ended = false
                }
            }
        }
    }

    func teardown() {
        timeoutWork?.cancel()
        timeoutWork = nil
        // 从注册 observer 的那个 player 上移除（不一定等于当前的 player）
        if let timeObserver, let observedPlayer {
            observedPlayer.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        observedPlayer = nil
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
    // 幻灯片是沉浸式播放，控件默认隐藏，点画面才出现
    @State private var showUI = false
    @State private var player: AVPlayer?
    // 换页时的交叉淡化：新图解码是异步的，直接换会先露出一帧黑底。
    // 所以把上一张留在底层淡出，新图在上面淡入，整个过程都有画面。
    @State private var outgoingItem: MediaItem?
    @State private var outgoingOpacity: Double = 0
    @State private var incomingOpacity: Double = 1
    /// 淡出层的清理任务。用 Task 而不是 asyncAfter，播放器退出时能取消，
    /// 不会往已经销毁的视图里写状态。
    @State private var fadeTask: Task<Void, Never>?
    /// 控件的自动隐藏任务。必须是可取消的 —— 用 asyncAfter 的话，
    /// 每次换页都会叠加一个定时器，几个来回之后 showUI 被反复置 true/false，控件就闪。
    @State private var hideTask: Task<Void, Never>?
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
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { showUI.toggle() }
                    hideTask?.cancel()
                    guard showUI else { return }
                    hideTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        guard !Task.isCancelled, !paused else { return }
                        withAnimation(.easeInOut(duration: 0.25)) { showUI = false }
                    }
                }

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
            hideTask?.cancel()
        }
        .onChange(of: scenePhase) { _, phase in
            // 从后台/锁屏回来时按真实时间算会瞬间超时跳到下一张，这里重新起算当前这张
            if phase == .active { startTime = Date() }
        }
        .onChange(of: idx) { _, newValue in
            // 先取消上一次的隐藏任务，否则多个定时器叠在一起会让控件反复闪现
            hideTask?.cancel()
            // 换页统一收起控件，保持沉浸；要看就点画面。
            // 视频和实况都允许点击穿透（PlayerLayerUIView 关掉了交互，
            // LivePhotoView 会把 tap 转发出来），所以这里不需要区别对待。
            withAnimation(.easeInOut(duration: 0.2)) { showUI = false }
        }
    }

    @ViewBuilder var contentView: some View {
        if !order.isEmpty, idx < order.count, order[idx] < items.count {
            let item = items[order[idx]]
            if item.type == .video {
                VideoPlayerView(assetId: item.assetId, player: $player, onEnd: next)
            } else if item.type == .livePhoto {
                // 自动播一次，播完由 onPlaybackEnd 切下一张
                LivePhotoView(assetId: item.assetId, autoplay: true, onPlaybackEnd: next)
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
        let type = items[order[idx]].type
        if type == .video { return }
        // 实况图片由 onPlaybackEnd 驱动切换（等动画播完），这里只设兜底，
        // 防止动画加载失败时永远停在这一张
        let limit = type == .livePhoto ? max(duration, 8) : duration
        if elapsedSeconds >= limit { next() }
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

// MARK: - Live Photo

/// 实况图片播放器。
///
/// Live Photo 是「静态图 + 约 3 秒 MOV」，系统提供了 `PHLivePhotoView` 直接播，
/// 不用自己管 AVPlayer。播放结束通过 delegate 回调，幻灯片靠它决定何时切下一张。
struct LivePhotoView: UIViewRepresentable {
    let assetId: String
    /// 幻灯片里自动播一次；查看器里为 false，靠长按触发
    var autoplay = false
    /// 播完通知外部（幻灯片用它来决定什么时候切下一张）
    var onPlaybackEnd: (() -> Void)?
    /// 是否是当前页。`TabView` 的 page 样式会预加载相邻页，
    /// 非当前页必须停播，否则会听到隔壁实况的声音、当前页反而不播。
    var isActive = true
    /// 单击回调。PHLivePhotoView 会吃掉手势，不转发出去的话外层的
    /// 「点画面切换控件」永远收不到。
    var onTap: (() -> Void)?
    /// 播完自动重播（查看器里循环播放）
    var loops = false

    func makeCoordinator() -> Coordinator {
        Coordinator(onPlaybackEnd: onPlaybackEnd, onTap: onTap, loops: loops)
    }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        view.delegate = context.coordinator
        view.backgroundColor = .clear

        // 单击交给外层切换控件；长按重播（跟系统相册一致）
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        view.addGestureRecognizer(tap)
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.replay)
        )
        view.addGestureRecognizer(longPress)
        context.coordinator.view = view
        context.coordinator.isActive = isActive

        load(into: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        let coordinator = context.coordinator
        let wasActive = coordinator.isActive
        coordinator.isActive = isActive

        guard isActive else {
            // 滑走了：立刻停播，避免相邻页的声音串过来
            uiView.stopPlayback()
            coordinator.didStart = false
            return
        }
        // 滑回来、或者图刚加载完，就开播
        if wasActive != isActive || !coordinator.didStart {
            startIfPossible(uiView, coordinator: coordinator)
        }
    }

    private func startIfPossible(_ view: PHLivePhotoView, coordinator: Coordinator) {
        guard autoplay, coordinator.isActive, !coordinator.didStart, view.livePhoto != nil else { return }
        coordinator.didStart = true
        view.startPlayback(with: .full)
    }

    static func dismantleUIView(_ uiView: PHLivePhotoView, coordinator: Coordinator) {
        uiView.stopPlayback()
        uiView.livePhoto = nil
    }

    private func load(into view: PHLivePhotoView, coordinator: Coordinator) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject
        else { return }

        let options = PHLivePhotoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: PHImageManagerMaximumSize,
            contentMode: .aspectFit,
            options: options
        ) { livePhoto, _ in
            guard let livePhoto else { return }
            DispatchQueue.main.async {
                guard view.livePhoto !== livePhoto else { return }
                view.livePhoto = livePhoto
                // 只有当前页才自动播 —— 预加载的相邻页绝不能出声
                guard autoplay, coordinator.isActive, !coordinator.didStart else { return }
                coordinator.didStart = true
                view.startPlayback(with: .full)
            }
        }
    }

    final class Coordinator: NSObject, PHLivePhotoViewDelegate {
        weak var view: PHLivePhotoView?
        private let onPlaybackEnd: (() -> Void)?
        private let onTap: (() -> Void)?
        private let loops: Bool
        var isActive = true
        var didStart = false
        private var reportedEnd = false

        init(onPlaybackEnd: (() -> Void)?, onTap: (() -> Void)?, loops: Bool) {
            self.onPlaybackEnd = onPlaybackEnd
            self.onTap = onTap
            self.loops = loops
        }

        @objc func handleTap() {
            // 有外层回调就交给它；没有就退化成重播
            if let onTap { onTap() } else { replay() }
        }

        @objc func replay() {
            guard let view, view.livePhoto != nil else { return }
            view.startPlayback(with: .full)
        }

        func livePhotoView(_ livePhotoView: PHLivePhotoView,
                           didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
            didStart = false
            // 非当前页不响应，否则预加载的相邻页会自己一直循环出声
            guard isActive else { return }
            // 查看器里循环播放：播完立刻重来，不通知外部
            if loops {
                didStart = true
                livePhotoView.startPlayback(with: .full)
                return
            }
            // 每次播放结束只上报一次
            guard !reportedEnd else { return }
            reportedEnd = true
            onPlaybackEnd?()
            // 允许下一次重播后再次上报
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.reportedEnd = false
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

// MARK: - 播放设置面板

/// 选择模式点齿轮弹出的播放参数面板：每张时长 / 顺序随机 / 循环一次。
///
/// 之前这些参数直接铺在选择模式底部的操作栏里，和分享/删除/修正日期/播放挤在一起。
/// 收进一个弹层后底部只留操作按钮，参数需要时点开调，调完点「完成」即生效。
struct PlaySettingsView: View {
    @Binding var duration: Double
    @Binding var playMode: Int
    @Binding var loopMode: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("每张时长") {
                    HStack {
                        Text("\(Int(duration)) 秒").font(.body)
                        Spacer()
                        Slider(value: $duration, in: 1...30, step: 1)
                            .frame(maxWidth: 180)
                    }
                }
                Section("播放顺序") {
                    Picker("顺序", selection: $playMode) {
                        Text("顺序").tag(0)
                        Text("随机").tag(1)
                    }
                    .pickerStyle(.segmented)
                }
                Section("循环") {
                    Picker("循环", selection: $loopMode) {
                        Text("循环").tag(0)
                        Text("一次").tag(1)
                    }
                    .pickerStyle(.segmented)
                }
            }
            .navigationTitle("播放设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - 系统分享面板

/// 分享流程当前停在哪一段。
///
/// 两段共用一个 `.sheet`：先（可选）系统选择器，再分享面板。
/// 分开挂两个 `.sheet` 会出问题 —— 后弹的那个关掉之后，前一个再也弹不出来，
/// 表现就是「勾完照片点添加，分享面板不出来」。
enum ShareStage {
    case picker
    case share
}

/// 把 `UIActivityViewController` 包成 SwiftUI 的 sheet。
/// iPad 上它是 popover，必须给 sourceView / sourceRect，否则一弹出就崩。
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {
            pop.sourceView = vc.view
            pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY,
                                    width: 0, height: 0)
            pop.permittedArrowDirections = []
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 给分享面板提供「顶部预览」的条目包装。
///
/// 系统相册分享时，面板顶部有一大块图片预览（已选择 N 张照片 + 缩略图）。
/// 第三方 App 拿不到系统相册那个私有接口，但 `UIActivityItemSource` 的
/// `activityViewControllerLinkMetadata` 是公开的 —— 提供标题和缩略图后，
/// 我们的面板顶部也会有图片预览，而不是干巴巴一个文件名。
///
/// `item` 原样透传给接收方（裸 `URL` 或 `PHLivePhoto` 对象），
/// 预览只是「展示层」的事，不影响实际交出去的东西。
final class SharePreviewSource: NSObject, UIActivityItemSource {
    /// 真正交给接收方的内容（URL 或 PHLivePhoto）
    let item: Any
    /// 面板顶部预览里显示的标题（原文件名）
    let title: String
    /// 面板顶部预览里的缩略图
    let thumbnail: UIImage?

    init(item: Any, title: String, thumbnail: UIImage?) {
        self.item = item
        self.title = title
        self.thumbnail = thumbnail
        super.init()
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        item
    }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        item
    }

    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        metadata.title = title
        if let thumbnail {
            metadata.imageProvider = NSItemProvider(object: thumbnail)
        }
        return metadata
    }
}

// MARK: - 系统相册选择器（分享用）

/// 把 `PHPickerViewController` 包成 SwiftUI 的 sheet，只用来「取系统生成的分享条目」。
///
/// 为什么绕这一圈：我们自己用 `PHAssetResourceManager` 导出来的文件，字节是对的，
/// 但交给分享面板时只能是一个普通文件（`public.file-url`）；接收端（OPPO 互联）
/// 按 `public.image` / `public.movie` 去取就会落空，时间也读不到。
/// 而系统选择器返回的 `NSItemProvider` 是**系统造的**，类型、文件表示、实况照片包
/// 都由系统决定 —— 这是第三方 App 能拿到的、最接近「从系统相册分享」的东西。
struct SystemPhotoPicker: UIViewControllerRepresentable {
    /// 预勾选的资产（`PHAsset.localIdentifier`）。让用户在系统 UI 里不用重新挑一遍。
    let assetIds: [String]
    /// 回调给出系统生成的条目；用户点取消时给空数组。
    let onPicked: ([NSItemProvider]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        // 图片 + 视频 + 实况照片都要能选
        config.filter = .any(of: [.images, .videos, .livePhotos])
        // 预选**只在限定数量时生效** —— `selectionLimit = 0`（不限）时苹果直接忽略
        // `preselectedAssetIdentifiers`。所以上限按「网格里已经选了几张」来定。
        // 注意：实测这个预选在不少系统版本上仍会失效（弹出来一张都没勾），
        // 那就只能让用户在里面重新勾一遍 —— 这条路径本来就是给实况照片兜底的。
        config.selectionLimit = assetIds.isEmpty ? 0 : assetIds.count
        config.selection = .ordered
        if !assetIds.isEmpty {
            config.preselectedAssetIdentifiers = assetIds
        }
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPicked: ([NSItemProvider]) -> Void

        init(onPicked: @escaping ([NSItemProvider]) -> Void) {
            self.onPicked = onPicked
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            // 不在这里 dismiss：父级会把 shareFlowShown 置为 false 交给 SwiftUI 收，
            // 自己再 dismiss 一次会和 SwiftUI 的状态打架，导致下一次弹不出来。
            onPicked(results.map(\.itemProvider))
        }
    }
}
