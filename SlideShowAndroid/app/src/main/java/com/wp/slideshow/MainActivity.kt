package com.wp.slideshow

import android.content.ContentUris
import android.net.Uri
import android.os.Bundle
import android.provider.MediaStore
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.animation.*
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DateRange
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.*
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.activity.compose.BackHandler
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem as Media3Item
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import coil.ImageLoader
import coil.compose.AsyncImage
import coil.decode.VideoFrameDecoder
import coil.request.videoFrameMillis
import coil.request.ImageRequest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.abs
import kotlin.math.roundToInt

// 补拍摄时间相关
import android.Manifest
import android.app.Activity
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import java.io.File
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.exifinterface.media.ExifInterface
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

// ── Data ──
/** 偏好设置：视图档位、排序方向、循环播放，跟 iOS 版一样记住上次选择 */
private const val PREFS_NAME = "slideshow_prefs"
private const val KEY_GROUP_BY_DATE = "group_by_date"
private const val KEY_SORT_DESC = "sort_desc"
private const val KEY_LOOP = "loop_play"

/** 全局配色：跟 OPPO 系统相册一致的浅色风格（白底 + 深色文字 + 蓝色强调） */
object AppColors {
    val bg = Color(0xFFF7F7F9)            // 页面底色
    val card = Color(0xFFFFFFFF)          // 卡片 / 栏底色
    val placeholder = Color(0xFFE9E9EE)   // 封面占位
    val textPrimary = Color(0xFF1C1C1E)
    val textSecondary = Color(0xFF8E8E93)
    val accent = Color(0xFF007AFF)        // 蓝色（截图里「调整」那种）
    val danger = Color(0xFFFF3B30)
    val divider = Color(0xFFE5E5EA)
}

data class Album(
    val id: Long,
    val name: String,
    val count: Int,
    val coverUri: Uri?,
    /**
     * 同一个相册（比如「相机」）在图片表和视频表里**各有一个 bucket_id**，
     * 而且这两个 id 可以完全不同。所以两个都记下来，取图时各查各的表。
     * 为 null 表示这个相册里没有该类型的媒体。
     */
    val imageBucketId: Long? = null,
    val videoBucketId: Long? = null,
    /** 封面是不是视频（决定缩略图要不要走视频帧解码） */
    val coverIsVideo: Boolean = false,
    /** 「所有照片」聚合相册：不按 bucket 过滤，查全部 */
    val isAll: Boolean = false
) {
    /** 纯视频相册（相册里只有视频），用来在封面上显示 ▶ 角标 */
    val isVideoOnly: Boolean get() = imageBucketId == null && videoBucketId != null
}
data class MediaItem(
    /**
     * `"i<图片_ID>"` / `"v<视频_ID>"`。
     * 图片和视频的 `_ID` 来自不同的表、会重号，直接用 Long 当 key 会让
     * 「选中的视频」和某张图片共用同一条记录，删除/勾选就会错图。
     */
    val id: String,
    val uri: Uri,
    val name: String,
    val isVideo: Boolean,
    val albumId: Long = 0,
    /** 相册里的时间（毫秒）。排序和「按日期分组」都靠它 */
    val dateMillis: Long = 0,
    /** OPPO/一加 的「动态照片」：单个 JPEG 里内嵌了一段 MP4 */
    val isMotionPhoto: Boolean = false,
    /** 调试用：数据库里的原始 DATE_TAKEN / DATE_ADDED，用来核对日期来源 */
    val dbTaken: Long = 0,
    val dbAdded: Long = 0,
    val dbModified: Long = 0
)

// ── 崩溃日志（调试用：下次启动时弹出来，方便截图反馈） ──

class CrashLogger(private val ctx: Context) : Thread.UncaughtExceptionHandler {
    private val default = Thread.getDefaultUncaughtExceptionHandler()
    override fun uncaughtException(t: Thread, e: Throwable) {
        try {
            ctx.getSharedPreferences("slideshow_crash", Context.MODE_PRIVATE)
                .edit()
                .putString("last", "thread=${t.name}\n\n" + e.stackTraceToString())
                .commit()
        } catch (ignored: Exception) {
        }
        default?.uncaughtException(t, e)
    }
}

// ── Main ──
class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        Thread.setDefaultUncaughtExceptionHandler(CrashLogger(applicationContext))
        super.onCreate(savedInstanceState)
        setContent {
            SlideShowTheme {
                SlideShowApp()
            }
        }
    }
}

@Composable
fun SlideShowTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = lightColorScheme(
            background = AppColors.bg,
            surface = AppColors.card,
            primary = AppColors.accent,
            onPrimary = Color.White,
            onBackground = AppColors.textPrimary,
            onSurface = AppColors.textPrimary
        ),
        content = content
    )
}

// ── App State ──
enum class Screen { ALBUMS, GRID, PLAYER, SETTINGS }

@Composable
fun SlideShowApp() {
    var screen by remember { mutableStateOf(Screen.ALBUMS) }
    var albums by remember { mutableStateOf<List<Album>>(emptyList()) }
    var mediaItems by remember { mutableStateOf<List<MediaItem>>(emptyList()) }
    var selectedAlbum by remember { mutableStateOf<Album?>(null) }
    var selectedIds by remember { mutableStateOf<Set<String>>(emptySet()) }
    var duration by remember { mutableIntStateOf(3) }
    var randomMode by remember { mutableStateOf(false) }
    var fadeTransition by remember { mutableStateOf(true) }
    var zoomEffect by remember { mutableStateOf(false) }


    // 全屏查看器：null = 没在看，否则是当前页下标
    var viewerIndex by remember { mutableStateOf<Int?>(null) }

    // 删除：系统确认框返回后要知道删的是哪几张
    var pendingDelete by remember { mutableStateOf<List<MediaItem>>(emptyList()) }
    var deleteMessage by remember { mutableStateOf<String?>(null) }
    var loadedAlbum by remember { mutableStateOf<Album?>(null) }

    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()

    // 视图档位 / 排序 / 循环，都存 SharedPreferences（iOS 版存的是 UserDefaults）
    val prefs = remember { ctx.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE) }
    var sortDescending by remember { mutableStateOf(prefs.getBoolean(KEY_SORT_DESC, true)) }
    var groupByDate by remember { mutableStateOf(prefs.getBoolean(KEY_GROUP_BY_DATE, true)) }
    var loopPlay by remember { mutableStateOf(prefs.getBoolean(KEY_LOOP, true)) }

    // 读相册权限：没有它 contentResolver.query 会抛 SecurityException（或返回 null），
    // 列表永远空着，界面就一直停在「正在加载相册」。
    var permissionOk by remember { mutableStateOf(hasMediaPermission(ctx)) }
    var loadingAlbums by remember { mutableStateOf(false) }
    var loadingMedia by remember { mutableStateOf(false) }

    fun refreshAlbums() {
        scope.launch {
            loadingAlbums = true
            albums = withContext(Dispatchers.IO) { loadAlbums(ctx) }
            loadingAlbums = false
        }
    }

    val mediaPermLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { _ ->
        permissionOk = hasMediaPermission(ctx)
        if (permissionOk) refreshAlbums() else loadingAlbums = false
    }

    LaunchedEffect(Unit) {
        if (hasMediaPermission(ctx)) {
            refreshAlbums()
        } else {
            // 首次进来直接弹系统授权框
            mediaPermLauncher.launch(mediaPermissions())
        }
    }

    // 换相册或换排序都重新查库：图片和视频是分两次查的，
    // 只在内存里 reverse 会让两组的相对位置错乱，必须重新排序合并。
    LaunchedEffect(selectedAlbum, sortDescending) {
        val album = selectedAlbum ?: return@LaunchedEffect
        loadingMedia = true
        // 加载出错时不要整页崩溃，至少让用户看到提示
        val loaded = try {
            withContext(Dispatchers.IO) { loadMedia(ctx, album, sortDescending) }
        } catch (e: Exception) {
            loadingMedia = false
            mediaItems = emptyList()
            return@LaunchedEffect
        }
        mediaItems = loaded
        loadingMedia = false
        // 进相册时**不**默认全选：一进来所有图都打着勾，用户分不清
        // 「已选」和「没选」，点一下也进不了选择状态。
        if (loadedAlbum != album) {
            selectedIds = emptySet()
            loadedAlbum = album
        }
    }

    // API 30+ 删除走系统弹窗，用户确认后才从列表里摘掉
    val deleteLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult()
    ) { res ->
        if (res.resultCode == Activity.RESULT_OK) {
            val ids = pendingDelete.map { it.id }.toSet()
            mediaItems = mediaItems.filterNot { ids.contains(it.id) }
            selectedIds = selectedIds - ids
            viewerIndex = viewerIndex?.let { idx ->
                if (mediaItems.isEmpty()) null else idx.coerceAtMost(mediaItems.size - 1)
            }
        } else {
            deleteMessage = "已取消删除"
        }
        pendingDelete = emptyList()
    }

    fun requestDelete(targets: List<MediaItem>) {
        if (targets.isEmpty()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            pendingDelete = targets
            try {
                val pi = MediaStore.createDeleteRequest(ctx.contentResolver, targets.map { it.uri })
                deleteLauncher.launch(IntentSenderRequest.Builder(pi.intentSender).build())
            } catch (e: Exception) {
                pendingDelete = emptyList()
                deleteMessage = "请求删除失败：${e.message}"
            }
        } else {
            // API 26–29 没有 createDeleteRequest，直接删（靠 WRITE_EXTERNAL_STORAGE）
            scope.launch {
                val ok = withContext(Dispatchers.IO) {
                    try {
                        targets.forEach { ctx.contentResolver.delete(it.uri, null, null) }
                        true
                    } catch (e: Exception) {
                        false
                    }
                }
                if (ok) {
                    val ids = targets.map { it.id }.toSet()
                    mediaItems = mediaItems.filterNot { ids.contains(it.id) }
                    selectedIds = selectedIds - ids
                    viewerIndex = viewerIndex?.let { idx ->
                        if (mediaItems.isEmpty()) null else idx.coerceAtMost(mediaItems.size - 1)
                    }
                } else {
                    deleteMessage = "删除失败，可能缺少存储权限"
                }
            }
        }
    }

    // 上次崩溃了就把堆栈弹出来（截图给我即可定位）
    val crashPrefs = remember { ctx.getSharedPreferences("slideshow_crash", Context.MODE_PRIVATE) }
    var crashText by remember { mutableStateOf(crashPrefs.getString("last", null)) }
    crashText?.let { text ->
        AlertDialog(
            onDismissRequest = {
                crashText = null
                crashPrefs.edit().remove("last").apply()
            },
            title = { Text("上次崩溃日志") },
            text = {
                Column(Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState())) {
                    Text(text, fontSize = 10.sp)
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    crashText = null
                    crashPrefs.edit().remove("last").apply()
                }) { Text("关闭") }
            }
        )
    }

    val viewing = viewerIndex
    if (viewing != null && mediaItems.isNotEmpty()) {
        // 全屏查看器整个盖住主界面，返回键/左上角都退出查看
        ViewerScreen(
            items = mediaItems,
            startIndex = viewing.coerceIn(0, mediaItems.size - 1),
            selectedIds = selectedIds,
            onToggleSelection = { id ->
                selectedIds = if (selectedIds.contains(id)) selectedIds - id else selectedIds + id
            },
            onPlay = {
                // 跟 iOS 版一致：查看器里点播放直接开始放，退回网格
                viewerIndex = null
                screen = Screen.PLAYER
            },
            onPageChange = { viewerIndex = it },
            onClose = { viewerIndex = null },
            onDelete = { requestDelete(listOf(it)) }
        )
    } else {
        when (screen) {
            Screen.ALBUMS -> AlbumScreen(
                albums = albums,
                needPermission = !permissionOk,
                loading = loadingAlbums,
                onAlbumClick = { album ->
                    selectedAlbum = album
                    screen = Screen.GRID
                },
                onRefresh = { refreshAlbums() },
                onGrantPermission = { mediaPermLauncher.launch(mediaPermissions()) }
            )

            Screen.GRID -> GridScreen(
                imageBucketId = selectedAlbum?.imageBucketId,
                albumName = selectedAlbum?.name ?: "照片",
                items = mediaItems,
                selected = selectedIds,
                groupByDate = groupByDate,
                sortDescending = sortDescending,
                onToggle = { id ->
                    selectedIds = if (selectedIds.contains(id)) selectedIds - id else selectedIds + id
                },
                onOpen = { index -> viewerIndex = index },
                onBack = { screen = Screen.ALBUMS },
                onSelectAll = { selectedIds = mediaItems.map { it.id }.toSet() },
                onDeselectAll = { selectedIds = emptySet() },
                onSetSort = { descending ->
                    if (sortDescending != descending) {
                        sortDescending = descending
                        prefs.edit().putBoolean(KEY_SORT_DESC, descending).apply()
                    }
                },
                onToggleGroup = {
                    groupByDate = !groupByDate
                    prefs.edit().putBoolean(KEY_GROUP_BY_DATE, groupByDate).apply()
                },
                onDeleteSelected = {
                    requestDelete(mediaItems.filter { selectedIds.contains(it.id) })
                },
                onPlay = { screen = Screen.PLAYER },
                onSettings = { screen = Screen.SETTINGS },
                loading = loadingMedia
            )

            Screen.SETTINGS -> SettingsScreen(
                duration = duration,
                onDurationChange = { duration = it },
                randomMode = randomMode,
                onRandomChange = { randomMode = it },
                loopPlay = loopPlay,
                onLoopChange = {
                    loopPlay = it
                    prefs.edit().putBoolean(KEY_LOOP, it).apply()
                },
                fadeTransition = fadeTransition,
                onFadeChange = { fadeTransition = it },
                zoomEffect = zoomEffect,
                onZoomChange = { zoomEffect = it },
                onStart = { screen = Screen.PLAYER },
                onBack = { screen = Screen.GRID }
            )

            Screen.PLAYER -> SlideShowPlayer(
                items = mediaItems.filter { selectedIds.contains(it.id) },
                durationSeconds = duration,
                random = randomMode,
                loop = loopPlay,
                fadeTransition = fadeTransition,
                zoomEffect = zoomEffect,
                onExit = { screen = Screen.GRID }
            )
        }
    }

    deleteMessage?.let { msg ->
        AlertDialog(
            onDismissRequest = { deleteMessage = null },
            title = { Text("删除") },
            text = { Text(msg) },
            confirmButton = {
                TextButton(onClick = { deleteMessage = null }) { Text("好") }
            }
        )
    }
}

// ── Album Screen ──
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AlbumScreen(
    albums: List<Album>,
    needPermission: Boolean,
    loading: Boolean,
    onAlbumClick: (Album) -> Unit,
    onRefresh: () -> Unit,
    onGrantPermission: () -> Unit
) {
    Scaffold(containerColor = AppColors.bg) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            // 大标题 + 右侧按钮，跟系统相册的「图集」页一致
            Row(
                Modifier.fillMaxWidth()
                    .padding(start = 20.dp, end = 12.dp, top = 6.dp, bottom = 10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    "图集",
                    color = AppColors.textPrimary,
                    fontSize = 30.sp,
                    fontWeight = FontWeight.Bold
                )
                Spacer(Modifier.weight(1f))
                TextButton(onClick = onRefresh) {
                    Text("刷新", color = AppColors.accent, fontSize = 14.sp)
                }
            }

            when {
                needPermission -> Box(
                    Modifier.fillMaxSize(),
                    contentAlignment = Alignment.Center
                ) {
                    Column(
                        horizontalAlignment = Alignment.CenterHorizontally,
                        modifier = Modifier.padding(horizontal = 32.dp)
                    ) {
                        Text("🔒", fontSize = 44.sp)
                        Spacer(Modifier.height(12.dp))
                        Text(
                            "需要相册权限",
                            color = AppColors.textPrimary,
                            fontSize = 16.sp,
                            fontWeight = FontWeight.Medium
                        )
                        Spacer(Modifier.height(6.dp))
                        Text(
                            "没有权限读不到任何图集。请允许系统弹窗，或去「设置 → 应用 → 幻灯片播放器 → 权限」里打开",
                            color = AppColors.textSecondary,
                            fontSize = 13.sp,
                            textAlign = TextAlign.Center
                        )
                        Spacer(Modifier.height(16.dp))
                        Button(
                            onClick = onGrantPermission,
                            colors = ButtonDefaults.buttonColors(containerColor = AppColors.accent),
                            shape = RoundedCornerShape(22.dp)
                        ) {
                            Text("去授权", color = Color.White)
                        }
                    }
                }

                albums.isEmpty() -> Box(
                    Modifier.fillMaxSize(),
                    contentAlignment = Alignment.Center
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Text("📂", fontSize = 44.sp)
                        Spacer(Modifier.height(8.dp))
                        Text(
                            if (loading) "正在加载…" else "没有找到图集",
                            color = AppColors.textSecondary
                        )
                        if (!loading) {
                            Spacer(Modifier.height(12.dp))
                            TextButton(onClick = onRefresh) {
                                Text("重新加载", color = AppColors.accent)
                            }
                        }
                    }
                }

                else -> Column {
                    Text(
                        "${albums.size} 个图集",
                        color = AppColors.textSecondary,
                        fontSize = 13.sp,
                        modifier = Modifier.padding(start = 20.dp, bottom = 10.dp)
                    )
                    LazyVerticalGrid(
                        columns = GridCells.Fixed(3),
                        modifier = Modifier.fillMaxSize().padding(horizontal = 16.dp),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        verticalArrangement = Arrangement.spacedBy(16.dp),
                        contentPadding = PaddingValues(bottom = 24.dp)
                    ) {
                        items(albums) { album ->
                            AlbumCard(album = album, onClick = { onAlbumClick(album) })
                        }
                    }
                }
            }
        }
    }
}

@Composable
fun AlbumCard(album: Album, onClick: () -> Unit) {
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable { onClick() }
    ) {
        Box(
            Modifier
                .fillMaxWidth()
                .aspectRatio(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(AppColors.placeholder)
        ) {
            if (album.coverUri != null) {
                AsyncImage(
                    model = ImageRequest.Builder(LocalContext.current).data(album.coverUri)
                        .apply { if (album.coverIsVideo) videoFrameMillis(1000L) }
                        .crossfade(true).build(),
                    imageLoader = MediaLoader.get(LocalContext.current),
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            } else {
                Text("📷", fontSize = 26.sp, modifier = Modifier.align(Alignment.Center))
            }
            if (album.isVideoOnly) {
                Surface(
                    Modifier.align(Alignment.BottomEnd).padding(6.dp),
                    shape = CircleShape,
                    color = Color.Black.copy(alpha = 0.42f)
                ) {
                    Text("▶", color = Color.White, fontSize = 9.sp, modifier = Modifier.padding(3.dp))
                }
            }
        }
        Spacer(Modifier.height(6.dp))
        Text(
            album.name,
            color = AppColors.textPrimary,
            fontSize = 13.sp,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis
        )
        Spacer(Modifier.height(1.dp))
        Text("${album.count}", color = AppColors.textSecondary, fontSize = 11.sp)
    }
}

// ── Grid Screen ──
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GridScreen(
    imageBucketId: Long?,
    albumName: String,
    items: List<MediaItem>,
    selected: Set<String>,
    groupByDate: Boolean,
    sortDescending: Boolean,
    onToggle: (String) -> Unit,
    onOpen: (Int) -> Unit,
    onBack: () -> Unit,
    onSelectAll: () -> Unit,
    onDeselectAll: () -> Unit,
    onSetSort: (Boolean) -> Unit,
    onToggleGroup: () -> Unit,
    onDeleteSelected: () -> Unit,
    onPlay: () -> Unit,
    onSettings: () -> Unit,
    loading: Boolean = false
) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var menuOpen by remember { mutableStateOf(false) }
    var dateDebug by remember { mutableStateOf(false) }
    // 选择模式：只有进入这个模式，点缩略图才是勾选；否则点是看大图。
    // 之前是「进相册默认全选 + 点击永远进查看器」，勾选状态根本没法用。
    var selecting by remember { mutableStateOf(false) }
    // 画选：每个格子的屏幕坐标（普通 map，不进 snapshot，避免滚动时疯狂重组）
    val cellBounds = remember { mutableMapOf<String, Rect>() }
    // 网格容器自己的坐标：子格子报的是 root 坐标，手势给的是相对网格的坐标，
    // 两者要靠它换算（PointerInputScope.layoutCoordinates 在这个 compose 版本还没有）
    val gridCoords = remember { mutableStateOf<LayoutCoordinates?>(null) }
    // 手势闭包里要读「最新的」选中集合，pointerInput 的 key 不能跟着 selected 变，
    // 否则每选一张手势都会被重置、拖到一半就断
    val currentSelected by rememberUpdatedState(selected)

    // 补拍摄时间的状态
    var fixing by remember { mutableStateOf(false) }
    var fixDone by remember { mutableIntStateOf(0) }
    var fixTotal by remember { mutableIntStateOf(0) }
    var fixMessage by remember { mutableStateOf<String?>(null) }
    var pendingPhotos by remember { mutableStateOf<List<PhotoTime>>(emptyList()) }

    fun runFix(photos: List<PhotoTime>) {
        if (photos.isEmpty()) {
            fixing = false
            fixMessage = "这个相册里没有可处理的图片"
            return
        }
        fixTotal = photos.size
        fixDone = 0
        fixing = true
        scope.launch {
            val result = fixDatesBatch(ctx, photos) { done -> fixDone = done }
            clearDateCache()
            fixing = false
            fixMessage = result.summary()
        }
    }

    // Android 11+：系统会弹「是否允许修改这些照片」，用户点了允许才能写回原图
    val writeRequestLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult()
    ) { res ->
        if (res.resultCode == Activity.RESULT_OK) {
            runFix(pendingPhotos)
        } else {
            fixing = false
            fixMessage = "没有授予写入权限，已取消"
        }
    }

    // API 26–29 只能走老式运行时权限
    val legacyPermLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) {
            runFix(pendingPhotos)
        } else {
            fixing = false
            fixMessage = "没有存储写入权限，已取消"
        }
    }

    fun startFixDates() {
        if (fixing) return
        val bucket = imageBucketId
        if (bucket == null) {
            fixMessage = "这个相册里只有视频，没有可以补时间的图片"
            return
        }
        if (selected.isEmpty()) {
            fixMessage = "请先选中要改时间的照片（长按缩略图勾选）"
            return
        }
        fixing = true
        fixMessage = null
        scope.launch {
            val all = withContext(Dispatchers.IO) { queryPhotoTimes(ctx, bucket) }
            // 只处理**选中的**那些。原来无条件把整个相册都算进去，
            // 结果只选了 2 张也会弹「允许修改这个相册的全部照片」。
            val photos = all.filter { selected.contains(it.itemId) }
            pendingPhotos = photos
            if (photos.isEmpty()) {
                fixing = false
                fixMessage = "选中的项目里没有可处理的图片（视频不支持补时间）"
                return@launch
            }
            // createWriteRequest 对一次传入的 URI 数量有上限，超了会抛异常
            if (photos.size > 2000) {
                fixing = false
                fixMessage = "一次最多处理 2000 张，请分几次操作或换个小相册"
                return@launch
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                try {
                    val pi = MediaStore.createWriteRequest(ctx.contentResolver, photos.map { it.uri })
                    writeRequestLauncher.launch(IntentSenderRequest.Builder(pi.intentSender).build())
                } catch (e: Exception) {
                    fixing = false
                    fixMessage = "请求写入权限失败：${e.message}"
                }
            } else {
                val granted = ContextCompat.checkSelfPermission(
                    ctx, Manifest.permission.WRITE_EXTERNAL_STORAGE
                ) == PackageManager.PERMISSION_GRANTED
                if (granted) runFix(photos)
                else legacyPermLauncher.launch(Manifest.permission.WRITE_EXTERNAL_STORAGE)
            }
        }
    }

    fun shareSelected() {
        val targets = items.filter { selected.contains(it.id) }
        if (targets.isEmpty()) return
        try {
            val uris = ArrayList(targets.map { it.uri })
            val intent = Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                type = "*/*"
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            ctx.startActivity(Intent.createChooser(intent, "分享"))
        } catch (e: Exception) {
            fixMessage = "分享失败：${e.message}"
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(albumName, color = AppColors.textPrimary, fontSize = 18.sp) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(
                            Icons.Default.ArrowBack,
                            contentDescription = "返回",
                            tint = AppColors.textPrimary
                        )
                    }
                },
                actions = {
                    // 补时间在处理中时把进度顶到导航栏上，否则点了没任何反馈
                    if (fixing) {
                        Text(
                            "$fixDone/$fixTotal",
                            color = Color.Gray, fontSize = 13.sp,
                            modifier = Modifier.padding(end = 6.dp)
                        )
                    }
                    if (selecting) {
                        val allSelected = items.isNotEmpty() && selected.size == items.size
                        // 跟系统相册一致：左边「全选」文字，右边一个 X
                        TextButton(onClick = {
                            if (allSelected) onDeselectAll() else onSelectAll()
                        }) {
                            Text(
                                if (allSelected) "取消全选" else "全选",
                                color = AppColors.accent, fontSize = 14.sp
                            )
                        }
                        IconButton(onClick = {
                            selecting = false
                            onDeselectAll()
                        }) {
                            Icon(
                                Icons.Default.Close,
                                contentDescription = "完成",
                                tint = AppColors.textPrimary
                            )
                        }
                    } else {
                        TextButton(onClick = { selecting = true }) {
                            Text("选择", color = AppColors.accent, fontSize = 14.sp)
                        }
                        IconButton(onClick = { menuOpen = true }) {
                            Icon(
                                Icons.Default.MoreVert,
                                contentDescription = "更多",
                                tint = AppColors.textPrimary
                            )
                        }
                    }
                    DropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
                        DropdownMenuItem(
                            text = { Text("补拍摄时间") },
                            onClick = { menuOpen = false; startFixDates() },
                            enabled = !fixing
                        )
                        DropdownMenuItem(
                            text = { Text("新 → 旧") },
                            trailingIcon = { if (sortDescending) MenuCheck() },
                            // 点哪个就设成哪个，不再"切换"——
                            // 之前两项都调 toggle，点「旧→新」再点一次会翻回去，看起来像没生效
                            onClick = { menuOpen = false; onSetSort(true) }
                        )
                        DropdownMenuItem(
                            text = { Text("旧 → 新") },
                            trailingIcon = { if (!sortDescending) MenuCheck() },
                            onClick = { menuOpen = false; onSetSort(false) }
                        )
                        DropdownMenuItem(
                            text = { Text("按日期分组") },
                            trailingIcon = { if (groupByDate) MenuCheck() },
                            onClick = { menuOpen = false; onToggleGroup() }
                        )
                        DropdownMenuItem(
                            text = { Text("全部照片（无缝）") },
                            trailingIcon = { if (!groupByDate) MenuCheck() },
                            onClick = { menuOpen = false; onToggleGroup() }
                        )
                        DropdownMenuItem(
                            text = { Text("选择") },
                            onClick = { menuOpen = false; selecting = true }
                        )
                        DropdownMenuItem(
                            text = { Text("重新扫描相册（修复日期可编辑）") },
                            onClick = {
                                menuOpen = false
                                val bucket = imageBucketId
                                if (bucket != null) {
                                    val n = rescanAlbum(ctx, bucket)
                                    fixMessage = if (n > 0) "已发起重新扫描（$n 个文件），稍等几秒再看系统相册" else "没有找到可扫描的文件"
                                } else {
                                    fixMessage = "这个相册里没有图片"
                                }
                            }
                        )
                        DropdownMenuItem(
                            text = { Text("调试：日期来源") },
                            onClick = { menuOpen = false; dateDebug = true }
                        )
                        DropdownMenuItem(
                            text = { Text("删除选中 (${selected.size})") },
                            onClick = { menuOpen = false; onDeleteSelected() },
                            enabled = selected.isNotEmpty()
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = AppColors.bg)
            )
        },
        bottomBar = {
            // 浏览模式不占底栏空间；选择模式下是**居中的一颗胶囊**（跟系统相册一致），
            // 里面按 iOS 版排：分享 / 删除 / 修改时间 / 播放设置 / 播放(N)
            if (selecting) {
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
                    horizontalArrangement = Arrangement.Center
                ) {
                    Row(
                        Modifier
                            .shadow(8.dp, RoundedCornerShape(28.dp))
                            .clip(RoundedCornerShape(28.dp))
                            .background(Color.White.copy(alpha = 0.95f))
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        CircleIconButton(Icons.Default.Share, "分享") { shareSelected() }
                        CircleIconButton(Icons.Default.Delete, "删除", tint = AppColors.danger) {
                            onDeleteSelected()
                        }
                        CircleIconButton(Icons.Default.DateRange, "修改拍摄时间") { startFixDates() }
                        Spacer(Modifier.width(6.dp))
                        CircleIconButton(Icons.Default.Settings, "播放设置") { onSettings() }
                        // 播放：蓝色胶囊 + 选中数量（iOS 版是「播放 (N)」）
                        Button(
                            onClick = onPlay,
                            enabled = selected.isNotEmpty(),
                            colors = ButtonDefaults.buttonColors(containerColor = AppColors.accent),
                            shape = RoundedCornerShape(20.dp),
                            contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp)
                        ) {
                            Icon(
                                Icons.Default.PlayArrow,
                                contentDescription = null,
                                tint = Color.White,
                                modifier = Modifier.size(18.dp)
                            )
                            Spacer(Modifier.width(2.dp))
                            Text(
                                "${selected.size}",
                                color = Color.White,
                                fontSize = 14.sp,
                                fontWeight = FontWeight.Bold
                            )
                        }
                    }
                }
            }
        },
        containerColor = AppColors.bg
    ) { padding ->
        // 分组后每个格子仍要能取到它在**原列表**里的下标（查看器按它定位）。
        // 这两个 remember 必须在 LazyVerticalGrid 外面算 —— 它的 content lambda 是
        // LazyGridScope 而不是 @Composable，里面不能调 remember。
        val indexById = remember(items) { items.withIndex().associate { it.value.id to it.index } }
        val sections = remember(items, groupByDate) {
            if (groupByDate) groupByDay(items) else emptyList()
        }
        LazyVerticalGrid(
            columns = GridCells.Fixed(3),
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(2.dp)
                .onGloballyPositioned { gridCoords.value = it }
                // 选择模式下：长按后拖动 = 连续勾选（跟 iOS 版的画选一致）
                .pointerInput(selecting) {
                    if (!selecting) return@pointerInput
                    var selectMode = true
                    detectDragGesturesAfterLongPress(
                        onDragStart = { offset ->
                            val root = gridCoords.value?.localToRoot(offset) ?: offset
                            val hit = cellBounds.entries.firstOrNull { it.value.contains(root) }?.key
                            // 起点的状态决定这一笔是「选」还是「取消」
                            selectMode = hit?.let { !currentSelected.contains(it) } ?: true
                            if (hit != null && selectMode != currentSelected.contains(hit)) {
                                onToggle(hit)
                            }
                        },
                        onDrag = { change, _ ->
                            change.consume()
                            val root = gridCoords.value?.localToRoot(change.position) ?: change.position
                            val hit = cellBounds.entries.firstOrNull { it.value.contains(root) }?.key
                            if (hit != null && selectMode != currentSelected.contains(hit)) {
                                onToggle(hit)
                            }
                        },
                        onDragEnd = {},
                        onDragCancel = {}
                    )
                },
            // 「按日期」用 2dp 细缝；「全部照片」是 iOS 版的 immersed 档，要求无缝铺满
            horizontalArrangement = Arrangement.spacedBy(if (groupByDate) 2.dp else 0.dp),
            verticalArrangement = Arrangement.spacedBy(if (groupByDate) 2.dp else 0.dp)
        ) {
            if (groupByDate) {
                sections.forEach { section ->
                    item(span = { GridItemSpan(maxLineSpan) }, key = "day-${section.dayStart}") {
                        DayHeader(section.title, section.items.size)
                    }
                    items(section.items, key = { it.id }) { item ->
                        Box(Modifier.onGloballyPositioned { cellBounds[item.id] = it.boundsInRoot() }) {
                            ThumbCell(
                                item = item,
                                selected = selected.contains(item.id),
                                showBadge = selecting,
    cornerRadius = if (groupByDate) 4.dp else 0.dp,
                                onClick = {
                                    // 选择模式下点击 = 勾选/取消；平时点击 = 看大图
                                    if (selecting) onToggle(item.id) else onOpen(indexById[item.id] ?: 0)
                                },
                                onLongClick = {
                                    // 浏览时长按进选择模式；选择模式下长按交给画选手势，这里不动
                                    if (!selecting) {
                                        selecting = true
                                        onToggle(item.id)
                                    }
                                }
                            )
                        }
                    }
                }
            } else {
                items(items, key = { it.id }) { item ->
                    Box(Modifier.onGloballyPositioned { cellBounds[item.id] = it.boundsInRoot() }) {
                        ThumbCell(
                            item = item,
                            selected = selected.contains(item.id),
                            showBadge = selecting,
    cornerRadius = if (groupByDate) 4.dp else 0.dp,
                            onClick = {
                                // 选择模式下点击 = 勾选/取消；平时点击 = 看大图
                                if (selecting) onToggle(item.id) else onOpen(indexById[item.id] ?: 0)
                            },
                            onLongClick = {
                                // 浏览时长按进选择模式；选择模式下长按交给画选手势，这里不动
                                if (!selecting) {
                                    selecting = true
                                    onToggle(item.id)
                                }
                            }
                        )
                    }
                }
            }
        }

        // 加载中 / 空相册：给个明确提示，别让用户对着白屏
        if (items.isEmpty()) {
            Box(
                Modifier.fillMaxSize().padding(padding),
                contentAlignment = Alignment.Center
            ) {
                if (loading) {
                    // 不用 CircularProgressIndicator：material3 1.1.2 与运行时 animation-core 1.6.0
                    // 版本不匹配，它的关键帧动画会抛 NoSuchMethodError（之前整页闪退的原因）
                    Text("正在载入…", color = AppColors.textSecondary)
                } else {
                    Text("这个相册是空的", color = AppColors.textSecondary)
                }
            }
        }
    }

    // 调试：把每张照片的三个原始日期打出来，用来核对"为什么归到那天"
    if (dateDebug) {
        AlertDialog(
            onDismissRequest = { dateDebug = false },
            title = { Text("日期来源（前 30 条）") },
            text = {
                val fmt = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm", java.util.Locale.CHINA)
                // 只算一次（读 EXIF 是 I/O，不能每帧重算）
                val dump = remember(items) {
                    items.take(30).joinToString("\n\n") { item ->
                        val taken = if (item.dbTaken > 0)
                            fmt.format(java.util.Date(item.dbTaken)) else "0"
                        val added = if (item.dbAdded > 0)
                            fmt.format(java.util.Date(item.dbAdded * 1000L)) else "0"
                        val modified = if (item.dbModified > 0)
                            fmt.format(java.util.Date(item.dbModified * 1000L)) else "0"
                        val exifRaw = readExifRaw(ctx, item.uri) ?: "无"
                        val used = if (item.dateMillis > 0)
                            fmt.format(java.util.Date(item.dateMillis)) else "0"
                        "${item.name}\nTAKEN=$taken\nADDED=$added\nMODIFIED=$modified\nEXIF=$exifRaw\n采用=$used"
                    }
                }
                Column(
                    Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState())
                ) {
                    Text(dump, fontSize = 11.sp)
                }
            },
            confirmButton = {
                TextButton(onClick = { dateDebug = false }) { Text("关闭") }
            }
        )
    }

    // 处理结果
    fixMessage?.let { text ->
        AlertDialog(
            onDismissRequest = { fixMessage = null },
            title = { Text("补拍摄时间") },
            text = { Text(text) },
            confirmButton = {
                TextButton(onClick = { fixMessage = null }) { Text("好") }
            }
        )
    }
}

/** 白色圆底 + 图标，跟 iOS 版顶部/底部的圆形按钮同一套观感 */
@Composable
fun CircleIconButton(
    icon: ImageVector,
    contentDescription: String,
    tint: Color = AppColors.textPrimary,
    onClick: () -> Unit
) {
    Box(
        Modifier
            .size(40.dp)
            .clip(CircleShape)
            .background(Color.White)
            .clickable(
                indication = null,
                interactionSource = remember { MutableInteractionSource() }
            ) { onClick() },
        contentAlignment = Alignment.Center
    ) {
        Icon(icon, contentDescription = contentDescription, tint = tint, modifier = Modifier.size(20.dp))
    }
}

/** 菜单里表示"当前选中"的对勾 */
@Composable
fun MenuCheck() {
    Text("✓", color = AppColors.accent, fontSize = 14.sp, fontWeight = FontWeight.Bold)
}

// ── 勾选标记 ──

/**
 * 选中状态的小圆标。用 Canvas 画，而不是 Surface + "✓" 文字 ——
 * 文字对勾在圆里会偏、字重也不受控，看起来就是一个"丑"字。
 */
@Composable
fun SelectionBadge(selected: Boolean, modifier: Modifier = Modifier) {
    Canvas(modifier.size(22.dp)) {
        val r = size.minDimension / 2f
        if (selected) {
            drawCircle(color = AppColors.accent, radius = r)
            val check = Path().apply {
                moveTo(size.width * 0.28f, size.height * 0.52f)
                lineTo(size.width * 0.45f, size.height * 0.69f)
                lineTo(size.width * 0.74f, size.height * 0.34f)
            }
            drawPath(
                check,
                color = Color.White,
                style = Stroke(
                    width = size.width * 0.10f,
                    cap = StrokeCap.Round,
                    join = StrokeJoin.Round
                )
            )
        } else {
            // 未选中：半透明黑底 + 白描边，亮图和暗图上都能看见
            drawCircle(color = Color.Black.copy(alpha = 0.14f), radius = r)
            drawCircle(
                color = Color.White,
                radius = r - size.width * 0.045f,
                style = Stroke(width = size.width * 0.075f)
            )
        }
    }
}

// ── 网格单元格 ──

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ThumbCell(
    item: MediaItem,
    selected: Boolean,
    showBadge: Boolean,
    cornerRadius: Dp,
    onClick: () -> Unit,
    onLongClick: () -> Unit
) {
    Box(
        Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(cornerRadius))
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
    ) {
        AsyncImage(
            model = ImageRequest.Builder(LocalContext.current).data(item.uri)
                .apply { if (item.isVideo) videoFrameMillis(1000L) }
                .crossfade(true).size(200).build(),
            imageLoader = MediaLoader.get(LocalContext.current),
            contentDescription = null,
            contentScale = ContentScale.Crop,
            modifier = Modifier.fillMaxSize()
        )
        // 选中只是轻微压暗，不再画那圈紫色边框
        if (selected) {
            Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.18f)))
        }
        if (item.isVideo) {
            Surface(
                Modifier.align(Alignment.BottomStart).padding(4.dp),
                shape = RoundedCornerShape(3.dp),
                color = Color.Black.copy(alpha = 0.45f)
            ) {
                Text(
                    "▶",
                    color = Color.White,
                    fontSize = 8.sp,
                    modifier = Modifier.padding(horizontal = 3.dp, vertical = 1.dp)
                )
            }
        } else if (item.isMotionPhoto) {
            Surface(
                Modifier.align(Alignment.BottomStart).padding(4.dp),
                shape = RoundedCornerShape(3.dp),
                color = Color.Black.copy(alpha = 0.45f)
            ) {
                Text(
                    "动态",
                    color = Color.White,
                    fontSize = 8.sp,
                    modifier = Modifier.padding(horizontal = 3.dp, vertical = 1.dp)
                )
            }
        }
        // 只在选择模式下显示勾选圈（系统相册也是这样）
        if (showBadge) {
            // iOS 版是右下角（bottomTrailing），左下角留给视频时长/▶ 角标
            SelectionBadge(
                selected = selected,
                modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp)
            )
        }
    }
}

// ── 按日期分组 ──

data class DaySection(val dayStart: Long, val title: String, val items: List<MediaItem>)

@Composable
fun DayHeader(title: String, count: Int) {
    Row(
        Modifier.fillMaxWidth().padding(start = 6.dp, top = 12.dp, bottom = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(title, color = AppColors.textPrimary, fontSize = 15.sp, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.width(8.dp))
        Text("$count", color = AppColors.textSecondary, fontSize = 12.sp)
    }
}

/**
 * 按「天」切分。列表本身已经排好序（新→旧 或 旧→新），这里只做**连续切分**；
 * 用 groupBy 会拿到 Map、丢掉顺序，日期标题就乱了。
 */
fun groupByDay(items: List<MediaItem>): List<DaySection> {
    if (items.isEmpty()) return emptyList()
    val fmt = SimpleDateFormat("yyyy年M月d日", Locale.CHINA)
    val cal = Calendar.getInstance()
    val today = startOfDay(System.currentTimeMillis(), cal)
    val yesterday = today - 24L * 60 * 60 * 1000

    val out = mutableListOf<DaySection>()
    var currentDay: Long? = null
    var buffer = mutableListOf<MediaItem>()

    fun flush() {
        val day = currentDay ?: return
        if (buffer.isEmpty()) return
        val title = when {
            day == 0L -> "未知日期"
            day == today -> "今天"
            day == yesterday -> "昨天"
            else -> fmt.format(Date(day))
        }
        out.add(DaySection(day, title, buffer.toList()))
        buffer = mutableListOf()
    }

    for (item in items) {
        val day = if (item.dateMillis <= 0) 0L else startOfDay(item.dateMillis, cal)
        if (currentDay != day) {
            flush()
            currentDay = day
        }
        buffer.add(item)
    }
    flush()
    return out
}

private fun startOfDay(millis: Long, cal: Calendar): Long {
    cal.timeInMillis = millis
    cal.set(Calendar.HOUR_OF_DAY, 0)
    cal.set(Calendar.MINUTE, 0)
    cal.set(Calendar.SECOND, 0)
    cal.set(Calendar.MILLISECOND, 0)
    return cal.timeInMillis
}

// ── 全屏查看器 ──

/**
 * 全屏查看：左右滑翻页、点画面切换控件、右上角删除。
 * 勾选留在网格里做（长按），这里只管「看」和「删」。
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun ViewerScreen(
    items: List<MediaItem>,
    startIndex: Int,
    selectedIds: Set<String>,
    onToggleSelection: (String) -> Unit,
    onPlay: () -> Unit,
    onPageChange: (Int) -> Unit,
    onClose: () -> Unit,
    onDelete: (MediaItem) -> Unit
) {
    val pagerState = rememberPagerState(initialPage = startIndex) { items.size }
    val stripState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    var showUI by remember { mutableStateOf(true) }

    BackHandler { onClose() }

    LaunchedEffect(pagerState.currentPage) {
        onPageChange(pagerState.currentPage)
        // 胶片带跟着当前页滚动
        stripState.animateScrollToItem(pagerState.currentPage)
        // 换页时重新显示控件（跟 iOS 一致）。之前不重置：从照片（3 秒自动隐藏后）
        // 滑到视频，showUI 还是 false，播放/暂停按钮就永远不出来。
        showUI = true
    }

    // 控件 3 秒后自动淡出（跟 iOS 版一致）；视频页保持可见，否则点不到进度条
    val current = items.getOrNull(pagerState.currentPage)
    LaunchedEffect(pagerState.currentPage, showUI) {
        if (!showUI) return@LaunchedEffect
        if (current?.isVideo == true) return@LaunchedEffect
        delay(3000)
        showUI = false
    }

    Box(Modifier.fillMaxSize().background(Color.Black)) {
        HorizontalPager(state = pagerState, modifier = Modifier.fillMaxSize()) { page ->
            val item = items[page]
            if (item.isVideo) {
                ViewerVideo(
                    item.uri,
                    isCurrent = page == pagerState.currentPage,
                    showUI = showUI,
                    onTap = { showUI = !showUI }
                )
            } else {
                PhotoPage(item.uri, onTap = { showUI = !showUI })
            }
        }

        // ── 顶部控件 ──
        // 用 Box + 三个对齐位（左/中/右）来排，不用 Row + Spacer：
        // 一行里塞满 5 个元素时总宽会超过屏幕，Spacer 的 weight 被压成 0，
        // 结果就是返回键和页码贴在一起、右边两个圆互相压住。
        AnimatedVisibility(
            visible = showUI,
            modifier = Modifier.align(Alignment.TopCenter),
            enter = fadeIn(),
            exit = fadeOut()
        ) {
            val currentItem = items.getOrNull(pagerState.currentPage)
            val currentSelected = currentItem?.let { selectedIds.contains(it.id) } == true
            Box(
                Modifier.fillMaxWidth().statusBarsPadding()
                    .padding(horizontal = 12.dp).padding(top = 4.dp)
            ) {
                Box(Modifier.align(Alignment.CenterStart)) {
                    GlassCircleButton(onClick = onClose) {
                        Icon(Icons.Default.ArrowBack, contentDescription = "返回", tint = Color.Black)
                    }
                }

                // 页码居中，像标题一样
                Box(
                    Modifier.align(Alignment.Center)
                        .height(36.dp)
                        .shadow(3.dp, RoundedCornerShape(18.dp))
                        .background(Color.White, RoundedCornerShape(18.dp))
                        .padding(horizontal = 14.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        "${pagerState.currentPage + 1} / ${items.size}",
                        color = Color.Black, fontSize = 13.sp
                    )
                }

                Row(
                    Modifier.align(Alignment.CenterEnd),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    // 选择 / 取消当前这张
                    Box(
                        Modifier.height(36.dp)
                            .shadow(3.dp, RoundedCornerShape(18.dp))
                            .background(Color.White, RoundedCornerShape(18.dp))
                            .clickable(
                                indication = null,
                                interactionSource = remember { MutableInteractionSource() }
                            ) { currentItem?.let { onToggleSelection(it.id) } }
                            .padding(horizontal = 14.dp),
                        contentAlignment = Alignment.Center
                    ) {
                        Text(
                            if (currentSelected) "取消" else "选择",
                            color = Color.Black, fontSize = 13.sp
                        )
                    }
                    // 有选中项才出现播放按钮（iOS 版也是这么做的）
                    if (selectedIds.isNotEmpty()) {
                        GlassCircleButton(onClick = onPlay) {
                            Icon(Icons.Default.PlayArrow, contentDescription = "播放", tint = Color.Black)
                        }
                    }
                }
            }
        }

        // ── 底部胶片带（46dp 缩略图、当前项白框） ──
        AnimatedVisibility(
            visible = showUI,
            modifier = Modifier.align(Alignment.BottomCenter),
            enter = fadeIn(),
            exit = fadeOut()
        ) {
            LazyRow(
                state = stripState,
                // navigationBarsPadding 必须在外层，height 在内层，否则高度被导航栏吃掉
                modifier = Modifier.fillMaxWidth().navigationBarsPadding().height(54.dp),
                contentPadding = PaddingValues(horizontal = 10.dp, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                itemsIndexed(items, key = { _, item -> item.id }) { index, item ->
                    val isCurrent = index == pagerState.currentPage
                    Box(
                        Modifier.size(46.dp)
                            .alpha(if (isCurrent) 1f else 0.55f)
                            .clip(RoundedCornerShape(5.dp))
                            .then(
                                if (isCurrent) Modifier.border(2.dp, Color.White, RoundedCornerShape(5.dp))
                                else Modifier
                            )
                            .clickable {
                                scope.launch { pagerState.animateScrollToPage(index) }
                            }
                    ) {
                        AsyncImage(
                            model = ImageRequest.Builder(LocalContext.current).data(item.uri)
                                .apply { if (item.isVideo) videoFrameMillis(1000L) }
                                .crossfade(true).size(160).build(),
                            imageLoader = MediaLoader.get(LocalContext.current),
                            contentDescription = null,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier.fillMaxSize()
                        )
                    }
                }
            }
        }
    }
}

/**
 * 可双指缩放的图片。
 *
 * 关键：**只在两指以上时才消费事件**。用 detectTransformGestures 会连单指拖动一起吃掉，
 * Pager 就再也滑不动了 —— 所以这里自己用 awaitEachGesture 数按下的手指数。
 */
/** 照片页：先按静图显示，后台检测是不是动态照片（检测放在这里，避免进相册时全量读文件头） */
@Composable
fun PhotoPage(uri: Uri, onTap: () -> Unit) {
    val ctx = LocalContext.current
    var isMotion by remember(uri) { mutableStateOf<Boolean?>(null) }

    LaunchedEffect(uri) {
        if (isMotion == null) {
            isMotion = withContext(Dispatchers.IO) {
                MotionPhotoHelper.isMotionPhoto(ctx, uri)
            }
        }
    }

    if (isMotion == true) {
        MotionPhotoView(uri, onTap = onTap)
    } else {
        ZoomableImage(uri, onTap = onTap)
    }
}

/** 动态照片页：默认显示静图 + 居中播放键，点播放提取内嵌 MP4 用 ExoPlayer 播 */
@Composable
fun MotionPhotoView(uri: Uri, onTap: () -> Unit) {
    val ctx = LocalContext.current
    val scope = rememberCoroutineScope()
    var videoUri by remember(uri) { mutableStateOf<Uri?>(null) }
    var extracting by remember(uri) { mutableStateOf(false) }

    if (videoUri != null) {
        ViewerVideo(videoUri!!, isCurrent = true, showUI = true, onTap = { videoUri = null })
        return
    }

    Box(Modifier.fillMaxSize()) {
        // 点图片空白处 = 切换控件；中间的播放键在它上面，优先响应
        Box(Modifier.fillMaxSize().pointerInput(uri) { detectTapGestures { onTap() } }) {
            AsyncImage(
                model = ImageRequest.Builder(ctx).data(uri).crossfade(true).build(),
                contentDescription = null,
                contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize()
            )
        }
        Box(
            Modifier.align(Alignment.Center).size(64.dp).clip(CircleShape)
                .background(Color.Black.copy(alpha = 0.5f))
                .clickable(enabled = !extracting) {
                    extracting = true
                    scope.launch(Dispatchers.IO) {
                        val f = MotionPhotoHelper.extractVideo(ctx, uri, ctx.cacheDir)
                        withContext(Dispatchers.Main) {
                            extracting = false
                            videoUri = f?.let { Uri.fromFile(it) }
                        }
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            Text(
                if (extracting) "…" else "▶",
                color = Color.White,
                fontSize = if (extracting) 20.sp else 24.sp
            )
        }
    }
}

/**
 * 查看器里的照片页：点一下切换控件。
 *
 * 双指缩放暂时去掉了 —— 之前的 awaitEachGesture 实现会抢掉 HorizontalPager 的左右滑动，
 * 单指根本滑不动。等找到不阻塞 Pager 的捏合手势再补回来，先保证能左右翻页。
 */
@Composable
fun ZoomableImage(uri: Uri, onTap: () -> Unit) {
    AsyncImage(
        model = ImageRequest.Builder(LocalContext.current).data(uri).crossfade(true).build(),
        contentDescription = null,
        contentScale = ContentScale.Fit,
        modifier = Modifier
            .fillMaxSize()
            // detectTapGestures 只认点按，不抢拖拽，Pager 的左右滑动不受影响
            .pointerInput(uri) { detectTapGestures(onTap = { onTap() }) }
    )
}

/** iOS 版那种「白色圆底 + 黑色图标 + 阴影」，38dp 视觉、44dp 热区 */
@Composable
fun GlassCircleButton(
    size: Dp = 38.dp,
    onClick: () -> Unit,
    content: @Composable () -> Unit
) {
    Box(
        Modifier
            .size(size + 6.dp)
            .clickable(
                indication = null,
                interactionSource = remember { MutableInteractionSource() }
            ) { onClick() },
        contentAlignment = Alignment.Center
    ) {
        Box(
            Modifier
                .size(size)
                .shadow(3.dp, CircleShape)
                .background(Color.White, CircleShape),
            contentAlignment = Alignment.Center
        ) { content() }
    }
}


/** 查看器里的视频页：纯画面 + 底部播放/进度/静音；点画面由 onTap 转发出去 */
@Composable
fun ViewerVideo(uri: Uri, isCurrent: Boolean, showUI: Boolean, onTap: () -> Unit) {
    val ctx = LocalContext.current
    val player = remember(uri) { ExoPlayer.Builder(ctx).build() }
    var playing by remember(uri) { mutableStateOf(true) }
    var muted by remember(uri) { mutableStateOf(false) }
    var progress by remember(uri) { mutableFloatStateOf(0f) }
    var positionMs by remember(uri) { mutableLongStateOf(0L) }
    var durationMs by remember(uri) { mutableLongStateOf(0L) }

    // 切到后台 / 锁屏必须暂停，否则声音会在后台继续播
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) player.pause()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    DisposableEffect(uri) {
        player.setMediaItem(Media3Item.fromUri(uri))
        player.prepare()
        // 注意：这里**不**直接 play()。HorizontalPager 会预加载相邻页，
        // 每个视频页都有自己的 ExoPlayer，一上来就 play 会导致同时两路声音。
        // 播放与否交给下面按 isCurrent 控制。
        onDispose { player.release() }
    }

    // 只让「当前这一页」出声：滑走立刻暂停，滑回来再播
    LaunchedEffect(isCurrent) {
        if (isCurrent) player.play() else player.pause()
    }

    // 轮询进度：ExoPlayer 没有 AVPlayer 那种周期回调
    LaunchedEffect(uri) {
        while (true) {
            delay(200)
            val total = player.duration
            if (total > 0) {
                durationMs = total
                positionMs = player.currentPosition.coerceAtLeast(0L)
                progress = (positionMs.toFloat() / total).coerceIn(0f, 1f)
                playing = player.isPlaying
            }
        }
    }

    Box(Modifier.fillMaxSize()) {
        AndroidView(
            factory = { PlayerView(it).apply { this.player = player; useController = false } },
            modifier = Modifier.fillMaxSize()
        )
        // 点画面层放在画面之上、控件之下：PlayerView 会吃掉点击，必须单独铺一层
        Box(Modifier.fillMaxSize().pointerInput(Unit) { detectTapGestures { onTap() } })

        if (showUI) {
            // 悬浮卡片控制条。**必须抬到胶片带上方**：
            // 胶片带是查看器的兄弟节点（画在这层之上），控制条留在最底部会被它整块盖住，
            // 表现就是"播放/暂停和静音点不到、还跟下面的缩略图重合"。
            Row(
                Modifier
                    .align(Alignment.BottomCenter)
                    .navigationBarsPadding()
                    // 胶片带占底部 (54 + 上下 padding)，这里再让出一点间隔
                    .padding(bottom = 70.dp, start = 12.dp, end = 12.dp)
                    .clip(RoundedCornerShape(24.dp))
                    .background(Color.Black.copy(alpha = 0.55f))
                    .padding(horizontal = 6.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Box(
                    Modifier.size(40.dp).clip(CircleShape)
                        .clickable { if (player.isPlaying) player.pause() else player.play() },
                    contentAlignment = Alignment.Center
                ) {
                    PlayerGlyph(if (playing) 1 else 0)
                }
                Text(
                    "${formatDuration(positionMs)} / ${formatDuration(durationMs)}",
                    color = Color.White, fontSize = 12.sp
                )
                LinearProgressIndicator(
                    progress = progress,
                    modifier = Modifier.weight(1f).padding(horizontal = 10.dp),
                    color = Color.White,
                    trackColor = Color.White.copy(alpha = 0.28f)
                )
                Box(
                    Modifier.size(40.dp).clip(CircleShape)
                        .clickable {
                            muted = !muted
                            player.volume = if (muted) 0f else 1f
                        },
                    contentAlignment = Alignment.Center
                ) {
                    PlayerGlyph(if (muted) 3 else 2)
                }
            }
        }
    }
}

/** 播放器小图标（material-icons-core 里没有 Pause/Volume，用 Canvas 画） */
@Composable
fun PlayerGlyph(kind: Int, tint: Color = Color.White) {
    // 0=播放 1=暂停 2=有声 3=静音
    Canvas(Modifier.size(20.dp)) {
        val w = size.width
        val h = size.height
        when (kind) {
            0 -> {
                val p = Path().apply {
                    moveTo(w * 0.30f, h * 0.20f)
                    lineTo(w * 0.80f, h * 0.50f)
                    lineTo(w * 0.30f, h * 0.80f)
                    close()
                }
                drawPath(p, tint)
            }
            1 -> {
                val bw = w * 0.16f
                drawRect(tint, topLeft = Offset(w * 0.30f, h * 0.20f), size = Size(bw, h * 0.60f))
                drawRect(tint, topLeft = Offset(w * 0.54f, h * 0.20f), size = Size(bw, h * 0.60f))
            }
            else -> {
                // 喇叭
                val sp = Path().apply {
                    moveTo(w * 0.12f, h * 0.38f)
                    lineTo(w * 0.28f, h * 0.38f)
                    lineTo(w * 0.44f, h * 0.22f)
                    lineTo(w * 0.44f, h * 0.78f)
                    lineTo(w * 0.28f, h * 0.62f)
                    lineTo(w * 0.12f, h * 0.62f)
                    close()
                }
                drawPath(sp, tint)
                if (kind == 2) {
                    drawArc(
                        color = tint,
                        startAngle = -50f,
                        sweepAngle = 100f,
                        useCenter = false,
                        topLeft = Offset(w * 0.36f, h * 0.26f),
                        size = Size(w * 0.40f, h * 0.48f),
                        style = Stroke(width = w * 0.07f, cap = StrokeCap.Round)
                    )
                } else {
                    drawLine(
                        tint,
                        start = Offset(w * 0.58f, h * 0.34f),
                        end = Offset(w * 0.86f, h * 0.66f),
                        strokeWidth = w * 0.07f,
                        cap = StrokeCap.Round
                    )
                }
            }
        }
    }
}

/** 毫秒 → 0:12 / 1:02:03 */
fun formatDuration(ms: Long): String {
    val total = (ms / 1000).coerceAtLeast(0)
    return if (total >= 3600) {
        "%d:%02d:%02d".format(total / 3600, (total % 3600) / 60, total % 60)
    } else {
        "%d:%02d".format(total / 60, total % 60)
    }
}

// ── Settings Screen ──
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    duration: Int,
    onDurationChange: (Int) -> Unit,
    randomMode: Boolean,
    onRandomChange: (Boolean) -> Unit,
    loopPlay: Boolean,
    onLoopChange: (Boolean) -> Unit,
    fadeTransition: Boolean,
    onFadeChange: (Boolean) -> Unit,
    zoomEffect: Boolean,
    onZoomChange: (Boolean) -> Unit,
    onStart: () -> Unit,
    onBack: () -> Unit
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("幻灯片", color = AppColors.textPrimary, fontSize = 18.sp) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(
                            Icons.Default.ArrowBack,
                            contentDescription = "返回",
                            tint = AppColors.textPrimary
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = AppColors.bg)
            )
        },
        containerColor = AppColors.bg
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            // Transition
            SettingsRow("过渡动画", "渐隐", onClick = {})
            Divider(color = AppColors.divider)
            // Duration：跟 iOS 版一样用滑块（1–30 秒）
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("每张时长", color = AppColors.textPrimary, fontSize = 15.sp)
                Slider(
                    value = duration.toFloat(),
                    onValueChange = { onDurationChange(it.roundToInt()) },
                    valueRange = 1f..30f,
                    steps = 28,
                    modifier = Modifier.weight(1f).padding(horizontal = 12.dp)
                )
                Text("${duration}s", color = AppColors.textSecondary, fontSize = 14.sp)
            }
            Divider(color = AppColors.divider)
            // Random
            SettingsToggle("随机播放", randomMode, onRandomChange)
            Divider(color = AppColors.divider)
            SettingsToggle("循环播放", loopPlay, onLoopChange)
            Divider(color = AppColors.divider)
            // Zoom effect
            SettingsToggle("逐渐放大效果", zoomEffect, onZoomChange)
            Divider(color = AppColors.divider)

            Spacer(Modifier.weight(1f))
            // Start button
            Button(
                onClick = onStart,
                modifier = Modifier.fillMaxWidth().padding(16.dp),
                colors = ButtonDefaults.buttonColors(containerColor = AppColors.accent),
                shape = RoundedCornerShape(22.dp)
            ) {
                Text("开始播放 ▶", color = Color.White, fontWeight = FontWeight.Bold, modifier = Modifier.padding(8.dp))
            }
        }
    }
}

@Composable
fun SettingsRow(label: String, value: String, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable { onClick() }.padding(horizontal = 16.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, color = AppColors.textPrimary, fontSize = 15.sp)
        Spacer(Modifier.weight(1f))
        Text(value, color = AppColors.textSecondary, fontSize = 14.sp)
        Text(" >", color = AppColors.textSecondary, fontSize = 14.sp)
    }
}

@Composable
fun SettingsToggle(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, color = AppColors.textPrimary, fontSize = 15.sp)
        Spacer(Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onChange, colors = SwitchDefaults.colors(checkedTrackColor = AppColors.accent))
    }
}

// ── Player ──
@Composable
fun SlideShowPlayer(
    items: List<MediaItem>,
    durationSeconds: Int,
    random: Boolean,
    loop: Boolean,
    fadeTransition: Boolean,
    zoomEffect: Boolean,
    onExit: () -> Unit
) {
    var idx by remember { mutableIntStateOf(0) }
    var order by remember { mutableStateOf(listOf<Int>()) }
    var paused by remember { mutableStateOf(false) }
    var showUI by remember { mutableStateOf(true) }
    var progress by remember { mutableFloatStateOf(0f) }
    var visible by remember { mutableStateOf(true) }

    // 系统返回键 / 手势返回：直接退出播放。
    // 没有这个 BackHandler 时，系统返回会把整个 Activity 关掉（或者根本没反应）。
    BackHandler { onExit() }

    // 切后台暂停轮播（视频页的声音由 VideoPlayer 自己暂停，照片页则要继续往下跳）。
    // 回到前台时只有「因为切后台才暂停的」才自动恢复，用户手动暂停的不动。
    var pausedByLifecycle by remember { mutableStateOf(false) }
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> {
                    if (!paused) {
                        paused = true
                        pausedByLifecycle = true
                    }
                }
                Lifecycle.Event.ON_START -> {
                    if (pausedByLifecycle) {
                        paused = false
                        pausedByLifecycle = false
                    }
                }
                else -> {}
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    // 局部函数必须先声明后使用：下面的 AnimatedContent 和 LaunchedEffect 都会调它，
    // 所以放在所有用法之前（原来放在函数末尾，Kotlin 直接报 Unresolved reference）。
    fun next() {
        if (idx + 1 >= order.size) {
            if (loop) {
                // 循环：回到第一张；随机模式重新洗一次，否则每轮顺序都一样
                if (random && order.size > 1) order = order.shuffled()
                idx = 0
                progress = 0f
            } else {
                onExit()
            }
            return
        }
        idx++; progress = 0f
    }

    LaunchedEffect(Unit) {
        order = (items.indices).toList()
        if (random) order = order.shuffled()
    }

    // 跟 iOS 版一致：3 秒后自动收起控件（暂停时不收，否则看不到中间那个播放键）
    LaunchedEffect(showUI, paused, idx) {
        if (!showUI || paused) return@LaunchedEffect
        delay(3000)
        showUI = false
    }

    fun togglePause() {
        paused = !paused
    }

    Box(Modifier.fillMaxSize().background(Color.Black)) {
        // Media content
        if (order.isNotEmpty() && idx < order.size) {
            val item = items[order[idx]]
            AnimatedContent(
                targetState = item.id,
                transitionSpec = {
                    if (fadeTransition) fadeIn() togetherWith fadeOut()
                    else EnterTransition.None togetherWith ExitTransition.None
                }
            ) { id ->
                if (item.isVideo) {
                    VideoPlayer(uri = item.uri, onEnd = { next() })
                } else {
                    AsyncImage(
                        model = ImageRequest.Builder(LocalContext.current).data(item.uri).crossfade(true).build(),
                        contentDescription = null,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize()
                    )
                }
            }
        }

        // 点画面切换控件。**必须放在控件层之前**：放在后面会盖住整块界面，
        // 顶部「< 返回」就点不到了 —— 之前的"点返回没反应"就是这个原因。
        Box(
            Modifier.fillMaxSize().clickable(
                indication = null,
                interactionSource = remember { MutableInteractionSource() }
            ) { showUI = !showUI }
        )

        // Overlay UI
        AnimatedVisibility(visible = showUI || paused, enter = fadeIn(), exit = fadeOut()) {
            Column(Modifier.fillMaxSize()) {
                // Top bar（跟 iOS 版一致：白色圆返回 + 白色页码胶囊）
                Row(
                    Modifier.fillMaxWidth().statusBarsPadding()
                        .padding(horizontal = 10.dp).padding(top = 4.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    GlassCircleButton(onClick = onExit) {
                        Icon(Icons.Default.ArrowBack, contentDescription = "返回", tint = Color.Black)
                    }
                    Spacer(Modifier.weight(1f))
                    Box(
                        Modifier.height(38.dp)
                            .shadow(3.dp, RoundedCornerShape(19.dp))
                            .background(Color.White, RoundedCornerShape(19.dp))
                            .padding(horizontal = 16.dp),
                        contentAlignment = Alignment.Center
                    ) {
                        Text("${idx + 1} / ${order.size}", color = Color.Black, fontSize = 13.sp)
                    }
                }
                Spacer(Modifier.weight(1f))
                // Bottom
                LinearProgressIndicator(
                    progress = progress,
                    modifier = Modifier.fillMaxWidth().height(2.dp),
                    color = AppColors.accent, trackColor = Color.White.copy(alpha = 0.15f)
                )
            }
        }

        // 画面正中的大圆按钮（iOS 版的样式）：暂停时一直显示，播放中只在控件显示时露出
        if (showUI || paused) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                GlassCircleButton(size = 76.dp, onClick = { togglePause() }) {
                    Text(
                        if (paused) "▶" else "❚❚",
                        color = Color.Black,
                        fontSize = 26.sp,
                        fontWeight = FontWeight.Medium
                    )
                }
            }
        }
    }

    // Timer for photos
    LaunchedEffect(idx, paused) {
        if (paused || order.isEmpty()) return@LaunchedEffect
        if (items[order[idx]].isVideo) return@LaunchedEffect
        progress = 0f
        val total = durationSeconds * 1000L
        val step = 100L
        var elapsed = 0L
        while (elapsed < total) {
            delay(step)
            elapsed += step
            progress = (elapsed.toFloat() / total).coerceAtMost(1f)
        }
        next()
    }

}

// ── Video Player ──
@Composable
fun VideoPlayer(uri: Uri, onEnd: () -> Unit) {
    val ctx = LocalContext.current
    val player = remember { ExoPlayer.Builder(ctx).build() }

    // 切到后台 / 锁屏必须暂停，否则视频声音会在后台一直播
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) player.pause()
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    DisposableEffect(uri) {
        player.setMediaItem(Media3Item.fromUri(uri))
        player.prepare()
        player.play()
        val listener = object : androidx.media3.common.Player.Listener {
            override fun onPlaybackStateChanged(state: Int) {
                if (state == androidx.media3.common.Player.STATE_ENDED) onEnd()
            }
        }
        player.addListener(listener)
        onDispose { player.release() }
    }
    AndroidView(factory = { PlayerView(ctx).apply { this.player = player; useController = false } }, modifier = Modifier.fillMaxSize())
}

/** 共享图片加载器：加上 VideoFrameDecoder，视频 URI 也能出缩略图（否则是黑的） */
object MediaLoader {
    @Volatile private var instance: ImageLoader? = null
    fun get(ctx: Context): ImageLoader = instance ?: synchronized(this) {
        instance ?: ImageLoader.Builder(ctx.applicationContext)
            .components { add(VideoFrameDecoder.Factory()) }
            .crossfade(true)
            .build().also { instance = it }
    }
}

/** EXIF 日期常见格式 */
private val EXIF_DATE_PATTERNS = listOf(
    "yyyy:MM:dd HH:mm:ss",
    "yyyy-MM-dd HH:mm:ss",
    "yyyy:MM:dd HH:mm:ss.SSS"
)

/** 挡掉 0 / 秒级时间戳 / 乱码：只接受 2000–2100 年之间的毫秒值 */
private fun isPlausibleDate(ms: Long): Boolean =
    ms in 946_684_800_000L..4_102_444_800_000L

/**
 * 读文件 EXIF 里的拍摄时间（和 iOS 的 creationDate 同源）；读不到返回 null。
 *
 * 先走 FileDescriptor，再退回 InputStream —— 前者对 HEIC / 大文件更可靠，
 * 之前只用了 InputStream，部分图会读失败，于是退化到文件名/入库时间。
 */
private fun readExifDateMillis(ctx: Context, uri: Uri): Long? {
    try {
        ctx.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
            parseExifDate(ExifInterface(pfd.fileDescriptor))?.let { return it }
        }
    } catch (e: Exception) {
        // 走到下面的 InputStream 再试一次
    }
    return try {
        ctx.contentResolver.openInputStream(uri)?.use { stream ->
            parseExifDate(ExifInterface(stream))
        }
    } catch (e: Exception) {
        null
    }
}

/** 读 EXIF 的原始日期字符串（调试用，确认到底是"没有"还是"格式不对"） */
private fun readExifRaw(ctx: Context, uri: Uri): String? {
    try {
        ctx.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
            val exif = ExifInterface(pfd.fileDescriptor)
            val raw = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)
                ?: exif.getAttribute(ExifInterface.TAG_DATETIME_DIGITIZED)
                ?: exif.getAttribute(ExifInterface.TAG_DATETIME)
            if (!raw.isNullOrBlank()) return raw
        }
    } catch (e: Exception) {
        // 读不到就是没有
    }
    return null
}

/** 从 ExifInterface 里取拍摄时间，三个字段依次尝试 */
private fun parseExifDate(exif: ExifInterface): Long? {
    val raw = exif.getAttribute(ExifInterface.TAG_DATETIME_ORIGINAL)
        ?: exif.getAttribute(ExifInterface.TAG_DATETIME_DIGITIZED)
        ?: exif.getAttribute(ExifInterface.TAG_DATETIME)
    if (raw.isNullOrBlank()) return null
    for (pattern in EXIF_DATE_PATTERNS) {
        val parsed = try {
            SimpleDateFormat(pattern, Locale.US).parse(raw)
        } catch (e: Exception) {
            null
        }
        if (parsed != null) return parsed.time
    }
    return null
}

/**
 * 计算一张照片「最可信」的拍摄时间。**显示和「补时间」都走这一个函数**，
 * 保证两边永远一致——之前补时间单独用 DATE_TAKEN/DATE_ADDED，会把入库时间写进 EXIF。
 *
 * 优先级：DATE_TAKEN（可信时）→ EXIF → 文件名时间戳 → DATE_ADDED（入库时间）
 */
/** 拍摄日期缓存（按 uri），避免每次进相册都重新读 EXIF —— 之前「每次进都白屏好久」的主因 */
private val dateCache = java.util.concurrent.ConcurrentHashMap<String, Long>()

/** 补时间/重新扫描之后清掉，避免读到旧值 */
fun clearDateCache() {
    dateCache.clear()
}

private fun computeBestDateMillis(
    ctx: Context,
    uri: Uri,
    displayName: String,
    dbTaken: Long,
    dbAddedSeconds: Long,
    dbModifiedSeconds: Long
): Long {
    val key = uri.toString()
    dateCache[key]?.let { return it }
    val result = computeBestDateMillisUncached(
        ctx, uri, displayName, dbTaken, dbAddedSeconds, dbModifiedSeconds
    )
    dateCache[key] = result
    return result
}

private fun computeBestDateMillisUncached(
    ctx: Context,
    uri: Uri,
    displayName: String,
    dbTaken: Long,
    dbAddedSeconds: Long,
    dbModifiedSeconds: Long
): Long {
    val addedMs = dbAddedSeconds * 1000L
    val modifiedMs = dbModifiedSeconds * 1000L
    val takenOk = isPlausibleDate(dbTaken)
    val addedOk = isPlausibleDate(addedMs)
    val modifiedOk = isPlausibleDate(modifiedMs)

    // 1) EXIF 最接近真实拍摄时间（系统相册用的就是这个）
    readExifDateMillis(ctx, uri)?.let { exif ->
        if (isPlausibleDate(exif) && !(addedOk && abs(exif - addedMs) < 60_000L)) {
            return exif
        }
    }
    // 2) 数据库拍摄时间（可信时）
    val trustedTaken = takenOk && !(addedOk && abs(dbTaken - addedMs) < 60_000L)
    if (trustedTaken) return dbTaken
    // 3) 文件名时间戳
    dateFromFileName(displayName)?.let { return it }
    // 4) 文件修改时间：同步时通常保留原文件的 mtime
    if (modifiedOk) return modifiedMs
    // 5) 入库时间（最后兜底）
    return if (takenOk) dbTaken else if (addedOk) addedMs else 0L
}

/**
 * 从文件名里猜拍摄时间。
 *
 * 微信导出的图（`mmexport<13位毫秒时间戳>.jpg`）EXIF 被剥干净了、DATE_TAKEN 也是 0，
 * 文件名里的时间戳是这类图**唯一**的日期来源。相机/截图文件名同样带日期，一起兜住。
 */
private fun dateFromFileName(name: String): Long? {
    val n = name.lowercase(Locale.US)

    // 微信导出：mmexport<13 位毫秒>
    Regex("mmexport(\\d{13})").find(n)?.groupValues?.get(1)?.toLongOrNull()?.let {
        if (isPlausibleDate(it)) return it
    }
    // 微信导出：mmexport<10 位秒>
    Regex("mmexport(\\d{10})").find(n)?.groupValues?.get(1)?.toLongOrNull()?.let {
        val ms = it * 1000L
        if (isPlausibleDate(ms)) return ms
    }
    // 微信拍照：wx_camera_<13 位毫秒>
    Regex("wx_camera_(\\d{13})").find(n)?.groupValues?.get(1)?.toLongOrNull()?.let {
        if (isPlausibleDate(it)) return it
    }
    // 结构化日期：20260502_233952 / 20260502-233952
    Regex("(\\d{4})(\\d{2})(\\d{2})[_-](\\d{2})(\\d{2})(\\d{2})").find(n)?.let { m ->
        val y = m.groupValues[1].toIntOrNull()
        val mo = m.groupValues[2].toIntOrNull()
        val d = m.groupValues[3].toIntOrNull()
        val h = m.groupValues[4].toIntOrNull()
        val mi = m.groupValues[5].toIntOrNull()
        val sec = m.groupValues[6].toIntOrNull()
        if (y != null && mo != null && d != null && h != null && mi != null && sec != null) {
            val cal = Calendar.getInstance()
            cal.clear()
            cal.set(y, mo - 1, d, h, mi, sec)
            val ms = cal.timeInMillis
            if (isPlausibleDate(ms)) return ms
        }
    }
    return null
}

/**
 * 让 MediaStore 重新扫描这个相册的文件。
 *
 * 修复场景：之前直接改写文件（补拍摄时间那个功能）导致数据库和文件不一致，
 * 系统相册就不允许再调整日期了。重新扫描会让 MediaStore 按文件当前内容重建索引。
 */
fun rescanAlbum(ctx: Context, bucketId: Long): Int {
    val paths = mutableListOf<String>()
    try {
        ctx.contentResolver.query(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            arrayOf(MediaStore.MediaColumns.DATA),
            "${MediaStore.Images.Media.BUCKET_ID}=?",
            arrayOf(bucketId.toString()),
            null
        )?.use { c ->
            while (c.moveToNext()) {
                c.getString(0)?.let { if (it.isNotEmpty()) paths.add(it) }
            }
        }
    } catch (e: Exception) {
        return 0
    }
    if (paths.isEmpty()) return 0
    MediaScannerConnection.scanFile(ctx, paths.toTypedArray(), null, null)
    return paths.size
}

// ── 动态照片（Motion Photo / O Live Photo） ──
//
// OPPO/一加 的动态照片是「单个 JPEG + 内嵌一段 MP4」：
// JPEG 的 XMP 里写 MotionPhoto 标记和视频长度，MP4 直接拼在 JPEG 数据后面（ftyp box）。
// 系统相册对它做了专门处理；MediaStore 只把它当一张静图，所以要自己解析。

object MotionPhotoHelper {

    /** 快速判断：读文件头部，看 XMP 里有没有动态照片标记 */
    fun isMotionPhoto(ctx: Context, uri: Uri): Boolean {
        val head = readHead(ctx, uri, 64 * 1024) ?: return false
        // 用单字节字符集把字节当 ASCII/ISO 看，找标记串
        val text = String(head, Charsets.ISO_8859_1)
        return text.contains("MotionPhoto") || text.contains("OLivePhoto") ||
            text.contains("OpCamera")
    }

    /** 把 JPEG 里内嵌的 MP4 提取成临时文件；不是动态图或失败返回 null */
    fun extractVideo(ctx: Context, uri: Uri, dir: File): File? {
        val bytes = ctx.contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: return null
        val offset = findMp4Start(bytes) ?: return null
        val length = parseVideoLength(bytes)
            ?.let { minOf(it, bytes.size.toLong() - offset) }
            ?: (bytes.size - offset)
        if (length <= 0) return null
        val out = File(dir, "motion-${System.nanoTime()}.mp4")
        return try {
            out.writeBytes(bytes.copyOfRange(offset.toInt(), (offset + length).toInt()))
            out
        } catch (e: Exception) {
            null
        }
    }

    private fun readHead(ctx: Context, uri: Uri, max: Int): ByteArray? =
        ctx.contentResolver.openInputStream(uri)?.use { input ->
            val buf = ByteArray(max)
            val n = input.read(buf)
            if (n <= 0) null else buf.copyOf(n)
        }

    /** 从文件末尾往前找 MP4 的 ftyp box，返回 MP4 起始偏移（含 4 字节长度头） */
    private fun findMp4Start(bytes: ByteArray): Long? {
        var i = bytes.size - 8
        while (i >= 4) {
            if (bytes[i] == 0x66.toByte() && bytes[i + 1] == 0x74.toByte() &&
                bytes[i + 2] == 0x79.toByte() && bytes[i + 3] == 0x70.toByte()
            ) {
                return (i - 4).toLong()
            }
            i--
        }
        return null
    }

    /** 从 XMP 解析视频长度：优先标准 Container:Item，退回 OPPO 专有 OpCamera:VideoLength */
    private fun parseVideoLength(bytes: ByteArray): Long? {
        val xmp = extractXmp(bytes) ?: return null
        Regex("""Mime="video/mp4"[^>]*Length="(\d+)"""").find(xmp)
            ?.groupValues?.get(1)?.toLongOrNull()?.let { return it }
        Regex("""OpCamera:VideoLength="(\d+)"""").find(xmp)
            ?.let { return it.groupValues[1].toLongOrNull() }
        return null
    }

    /** 抽出 JPEG 里的 XMP APP1 段（"http://ns.adobe.com/xap/1.0/"） */
    private fun extractXmp(bytes: ByteArray): String? {
        val marker = "http://ns.adobe.com/xap/1.0/".toByteArray()
        val idx = indexOf(bytes, marker, 0) ?: return null
        val start = idx + marker.size + 1  // +1 跳过结尾 null
        val end = minOf(bytes.size, start + 64 * 1024)
        if (end <= start) return null
        return String(bytes, start, end - start, Charsets.ISO_8859_1)
    }

    private fun indexOf(haystack: ByteArray, needle: ByteArray, from: Int): Int? {
        if (needle.isEmpty()) return null
        outer@ for (i in from..haystack.size - needle.size) {
            for (j in needle.indices) {
                if (haystack[i + j] != needle[j]) continue@outer
            }
            return i
        }
        return null
    }
}

// ── 补拍摄时间 ──
//
// 场景：微信下载的图片，微信会把原始 EXIF 剥掉，文件里没有 DateTimeOriginal。
// 发到 iPhone 后接收端只能退回文件时间，显示成「发送时间」。
// 这里把相册数据库里的时间（优先 DATE_TAKEN，退回 DATE_ADDED）写进文件 EXIF，
// 之后再从微信/图片查看器发出去，时间就是对的。

private const val EXIF_TIME_PATTERN = "yyyy:MM:dd HH:mm:ss"

/** 一张图 + 它「应该有的」拍摄时间 */
private data class PhotoTime(val itemId: String, val uri: Uri, val dateMs: Long)

private data class FixDatesResult(val updated: Int, val skipped: Int, val failed: Int) {
    fun summary(): String = buildString {
        append("已补 $updated 张")
        if (skipped > 0) append("，跳过 $skipped 张（本来就有拍摄时间，或格式不支持）")
        if (failed > 0) append("，失败 $failed 张")
    }
}

/**
 * DATE_TAKEN 在部分厂商固件上给的是秒而不是毫秒，用数量级判断：
 * 1e11 毫秒 ≈ 1973 年，1e11 秒 ≈ 5138 年，中间一定是毫秒。
 */
private fun normalizeDateMs(raw: Long): Long {
    if (raw <= 0) return 0
    return if (raw < 100_000_000_000L) raw * 1000 else raw
}

/** 查相册里所有图片的 URI 和可用时间（优先 DATE_TAKEN，退回 DATE_ADDED） */
private fun queryPhotoTimes(ctx: Context, bucketId: Long): List<PhotoTime> {
    val projection = arrayOf(
        MediaStore.Images.Media._ID,
        MediaStore.Images.Media.DISPLAY_NAME,
        MediaStore.Images.Media.DATE_TAKEN,
        MediaStore.Images.Media.DATE_ADDED,
        MediaStore.MediaColumns.DATE_MODIFIED
    )
    val out = mutableListOf<PhotoTime>()
    ctx.contentResolver.query(
        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        projection,
        "${MediaStore.Images.Media.BUCKET_ID}=?",
        arrayOf(bucketId.toString()),
        null
    )?.use { c ->
        val idCol = c.getColumnIndexOrThrow(MediaStore.Images.Media._ID)
        val nameCol = c.getColumnIndex(MediaStore.Images.Media.DISPLAY_NAME)
        val takenCol = c.getColumnIndex(MediaStore.Images.Media.DATE_TAKEN)
        val addedCol = c.getColumnIndex(MediaStore.Images.Media.DATE_ADDED)
        val modCol = c.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
        while (c.moveToNext()) {
            val id = c.getLong(idCol)
            val name = if (nameCol >= 0) (c.getString(nameCol) ?: "unknown") else "unknown"
            val taken = if (takenCol >= 0) c.getLong(takenCol) else 0L
            val added = if (addedCol >= 0) c.getLong(addedCol) else 0L
            val modified = if (modCol >= 0) c.getLong(modCol) else 0L
            val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
            // 跟显示用同一套日期链，绝不把「入库时间」写进照片
            val ms = computeBestDateMillis(ctx, uri, name, taken, added, modified)
            if (ms <= 0) continue
            out += PhotoTime("i$id", uri, ms)
        }
    }
    return out
}

/**
 * 把时间写进图片 EXIF。
 *
 * 返回值：true = 写入成功，false = 本来就有拍摄时间（跳过），null = 失败或格式不支持。
 *
 * **只补缺失的，不覆盖已有的** —— 相机拍的照片 EXIF 里是真实拍摄时间，
 * 用相册时间覆盖反而会改坏。微信图片的问题正是「没有」，所以这个策略刚好命中。
 */

/** 批量补时间，顺带把相册数据库里的 DATE_TAKEN 也刷新，否则系统相册仍显示旧时间 */
private suspend fun fixDatesBatch(
    ctx: Context,
    photos: List<PhotoTime>,
    onProgress: (Int) -> Unit
): FixDatesResult = withContext(Dispatchers.IO) {
    var updated = 0
    var skipped = 0
    var failed = 0
    photos.forEachIndexed { index, photo ->
        // **只改 MediaStore 里的日期记录，不动文件本身。**
        // 之前用 ExifInterface.saveAttributes() 直接重写文件，会让文件和数据库不一致，
        // 系统相册就认为"这张图被别的 App 改过"，于是不让调日期了。
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DATE_TAKEN, photo.dateMs)
        }
        val rows = runCatching {
            ctx.contentResolver.update(photo.uri, values, null, null)
        }.getOrNull()
        if (rows != null && rows > 0) updated++ else failed++
        onProgress(index + 1)
    }
    FixDatesResult(updated, skipped, failed)
}

// ── Data ──
/** 读相册需要的权限。Android 13+ 是 READ_MEDIA_*，更早是 READ_EXTERNAL_STORAGE */
fun mediaPermissions(): Array<String> =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
    } else {
        arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
    }

/** 至少拿到一个读权限就认为可以读（用户可能只给图片不给视频） */
fun hasMediaPermission(ctx: Context): Boolean =
    mediaPermissions().any {
        ContextCompat.checkSelfPermission(ctx, it) == PackageManager.PERMISSION_GRANTED
    }

fun loadAlbums(ctx: android.content.Context): List<Album> {
    // 按「相册名」聚合：同一个「相机」在图片表和视频表里是两个不同的 bucket_id，
    // 之前把它们当成两个相册，结果出现两个同名「相机」，其中一个里根本没有视频。
    class Acc {
        var name = ""
        var imageBucketId: Long? = null
        var videoBucketId: Long? = null
        var imageCount = 0
        var videoCount = 0
        var coverUri: Uri? = null
        var coverDate = Long.MIN_VALUE
        var coverIsVideo = false
    }

    val buckets = LinkedHashMap<String, Acc>()
    // 全局最新的一张，用来当「所有照片」的封面
    var globalCoverUri: Uri? = null
    var globalCoverDate = Long.MIN_VALUE

    fun collect(collection: Uri, bucketCol: String, nameCol: String, isVideo: Boolean) {
        try {
            ctx.contentResolver.query(
                collection,
                arrayOf(
                    bucketCol,
                    nameCol,
                    MediaStore.MediaColumns._ID,
                    MediaStore.MediaColumns.DATE_ADDED
                ),
                null, null,
                "${MediaStore.MediaColumns.DATE_ADDED} DESC"
            )?.use { c ->
                while (c.moveToNext()) {
                    val bucketId = c.getLong(0)
                    val name = (c.getString(1) ?: "").ifBlank { "未命名" }
                    val mediaId = c.getLong(2)
                    val date = c.getLong(3) * 1000L
                    val acc = buckets.getOrPut(name) { Acc().also { it.name = name } }
                    if (isVideo) {
                        acc.videoBucketId = bucketId
                        acc.videoCount++
                    } else {
                        acc.imageBucketId = bucketId
                        acc.imageCount++
                    }
                    // 封面取整个相册里最新的一条（图片视频一起比）
                    if (acc.coverUri == null || date > acc.coverDate) {
                        acc.coverDate = date
                        acc.coverUri = ContentUris.withAppendedId(collection, mediaId)
                        acc.coverIsVideo = isVideo
                    }
                    if (globalCoverUri == null || date > globalCoverDate) {
                        globalCoverDate = date
                        globalCoverUri = ContentUris.withAppendedId(collection, mediaId)
                    }
                }
            }
        } catch (e: Exception) {
            // 没权限 / 表不存在：跳过这一类
        }
    }

    collect(
        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        MediaStore.Images.Media.BUCKET_ID,
        MediaStore.Images.Media.BUCKET_DISPLAY_NAME,
        false
    )
    collect(
        MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        MediaStore.Video.Media.BUCKET_ID,
        MediaStore.Video.Media.BUCKET_DISPLAY_NAME,
        true
    )

    val totalCount = buckets.values.sumOf { it.imageCount + it.videoCount }

    return buildList {
        // 「所有照片」放最前面，跟系统相册一致
        add(
            Album(
                id = -1L,
                name = "所有照片",
                count = totalCount,
                coverUri = globalCoverUri,
                isAll = true
            )
        )
        addAll(buckets.values.map { acc ->
        Album(
            id = acc.imageBucketId ?: acc.videoBucketId ?: 0L,
            name = acc.name,
            count = acc.imageCount + acc.videoCount,
            coverUri = acc.coverUri,
            imageBucketId = acc.imageBucketId,
            videoBucketId = acc.videoBucketId,
            coverIsVideo = acc.coverIsVideo
        )
    }.sortedByDescending { it.count })
    }
}

fun loadMedia(ctx: android.content.Context, album: Album, descending: Boolean = true): List<MediaItem> {
    val items = mutableListOf<MediaItem>()

    fun collect(collection: Uri, bucketCol: String, bucketId: Long?, isVideo: Boolean) {
        try {
            val projection = if (isVideo) {
                arrayOf(
                    MediaStore.MediaColumns._ID,
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.DATE_ADDED,
                    MediaStore.MediaColumns.DATE_MODIFIED
                )
            } else {
                arrayOf(
                    MediaStore.MediaColumns._ID,
                    MediaStore.MediaColumns.DISPLAY_NAME,
                    MediaStore.MediaColumns.DATE_ADDED,
                    MediaStore.Images.Media.DATE_TAKEN,
                    MediaStore.MediaColumns.DATE_MODIFIED
                )
            }
            // bucketId 为 null = 「所有照片」，不带过滤条件
            ctx.contentResolver.query(
                collection,
                projection,
                if (bucketId != null) "$bucketCol=?" else null,
                if (bucketId != null) arrayOf(bucketId.toString()) else null,
                null
            )?.use { c ->
                while (c.moveToNext()) {
                    val rawId = c.getLong(0)
                    val itemUri = ContentUris.withAppendedId(collection, rawId)
                    val displayName = c.getString(1) ?: "unknown"
                    // 拍摄日期。优先级：DATE_TAKEN → 文件 EXIF → DATE_ADDED。
                    //
                    // 之前只做了 DATE_TAKEN → DATE_ADDED：一旦 MediaStore 没收录拍摄时间
                    // （从微信/浏览器保存的图很常见），就会退回「入库时间」，
                    // 于是 5 月 2 号拍的照片跑到入库那天（比如 7 月 17）下面，顺序也乱。
                    // EXIF 才是 iOS creationDate 的来源，加在中间一层。
                    val dbTaken = if (isVideo) 0L else c.getLong(3)
                    val dbAddedSeconds = c.getLong(2)
                    val modIdx = c.getColumnIndex(MediaStore.MediaColumns.DATE_MODIFIED)
                    val dbModifiedSeconds = if (modIdx >= 0) c.getLong(modIdx) else 0L
                    val dateMillis = computeBestDateMillis(
                        ctx, itemUri, displayName, dbTaken, dbAddedSeconds, dbModifiedSeconds
                    )
                    items.add(
                        MediaItem(
                            // 图片和视频的 _ID 会重号，必须带类型前缀
                            id = (if (isVideo) "v" else "i") + rawId,
                            uri = itemUri,
                            name = displayName,
                            isVideo = isVideo,
                            albumId = bucketId ?: 0L,
                            dateMillis = dateMillis,
                            // 加载时**不**检测动态照片：每张都要读 64KB 文件头，
                            // 上百张就卡成白屏。改成在查看器里打开时再懒检测（见 PhotoPage）。
                            isMotionPhoto = false,
                            dbTaken = dbTaken,
                            dbAdded = dbAddedSeconds,
                            dbModified = dbModifiedSeconds
                        )
                    )
                }
            }
        } catch (e: Exception) {
            // 没权限就跳过
        }
    }

    if (album.isAll) {
        collect(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, MediaStore.Images.Media.BUCKET_ID, null, false)
        collect(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, MediaStore.Video.Media.BUCKET_ID, null, true)
    } else {
        album.imageBucketId?.let {
            collect(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, MediaStore.Images.Media.BUCKET_ID, it, false)
        }
        album.videoBucketId?.let {
            collect(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, MediaStore.Video.Media.BUCKET_ID, it, true)
        }
    }

    items.sortBy { it.dateMillis }
    if (descending) items.reverse()
    return items
}
