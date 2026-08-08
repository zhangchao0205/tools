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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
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
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import coil.compose.AsyncImage
import coil.request.ImageRequest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.abs

// ── Data ──
data class Album(val id: Long, val name: String, val count: Int, val coverUri: Uri?)
data class MediaItem(val id: Long, val uri: Uri, val name: String, val isVideo: Boolean, val albumId: Long = 0)

// ── Main ──
class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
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
        colorScheme = darkColorScheme(
            background = Color(0xFF0D0D0D),
            surface = Color(0xFF1A1A1A),
            primary = Color(0xFF8B5CF6),
            onBackground = Color.White,
            onSurface = Color.White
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
    var selectedIds by remember { mutableStateOf<Set<Long>>(emptySet()) }
    var duration by remember { mutableIntStateOf(3) }
    var randomMode by remember { mutableStateOf(false) }
    var fadeTransition by remember { mutableStateOf(true) }
    var zoomEffect by remember { mutableStateOf(false) }

    val ctx = LocalContext.current

    LaunchedEffect(Unit) {
        withContext(Dispatchers.IO) { albums = loadAlbums(ctx) }
    }

    when (screen) {
        Screen.ALBUMS -> AlbumScreen(
            albums = albums,
            onAlbumClick = { album ->
                selectedAlbum = album
                screen = Screen.GRID
            },
            onRefresh = {
                kotlinx.coroutines.MainScope().launch {
                    withContext(Dispatchers.IO) { albums = loadAlbums(ctx) }
                }
            }
        )

        Screen.GRID -> {
            LaunchedEffect(selectedAlbum) {
                val album = selectedAlbum ?: return@LaunchedEffect
                withContext(Dispatchers.IO) { mediaItems = loadMedia(ctx, album) }
                selectedIds = mediaItems.map { it.id }.toSet()
            }
            GridScreen(
                albumName = selectedAlbum?.name ?: "照片",
                items = mediaItems,
                selected = selectedIds,
                onToggle = { id ->
                    selectedIds = if (selectedIds.contains(id)) selectedIds - id else selectedIds + id
                },
                onBack = { screen = Screen.ALBUMS },
                onSelectAll = { selectedIds = mediaItems.map { it.id }.toSet() },
                onDeselectAll = { selectedIds = emptySet() },
                onPlay = { screen = Screen.SETTINGS }
            )
        }

        Screen.SETTINGS -> SettingsScreen(
            duration = duration,
            onDurationChange = { duration = it },
            randomMode = randomMode,
            onRandomChange = { randomMode = it },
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
            fadeTransition = fadeTransition,
            zoomEffect = zoomEffect,
            onExit = { screen = Screen.GRID }
        )
    }
}

// ── Album Screen ──
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AlbumScreen(albums: List<Album>, onAlbumClick: (Album) -> Unit, onRefresh: () -> Unit) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("幻灯片播放器", fontWeight = FontWeight.Bold) },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color(0xFF0D0D0D), titleContentColor = Color.White)
            )
        },
        containerColor = Color(0xFF0D0D0D)
    ) { padding ->
        if (albums.isEmpty()) {
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("📂", fontSize = 48.sp)
                    Spacer(Modifier.height(8.dp))
                    Text("正在加载相册...", color = Color.Gray)
                }
            }
        } else {
            LazyVerticalGrid(
                columns = GridCells.Fixed(2),
                modifier = Modifier.fillMaxSize().padding(padding).padding(6.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                items(albums) { album ->
                    AlbumCard(album = album, onClick = { onAlbumClick(album) })
                }
            }
        }
    }
}

@Composable
fun AlbumCard(album: Album, onClick: () -> Unit) {
    Card(
        modifier = Modifier.aspectRatio(0.85f).clickable { onClick() },
        shape = RoundedCornerShape(10.dp),
        colors = CardDefaults.cardColors(containerColor = Color(0xFF1A1A1A))
    ) {
        Box(Modifier.fillMaxSize()) {
            // Cover image grid effect
            if (album.coverUri != null) {
                AsyncImage(
                    model = ImageRequest.Builder(LocalContext.current).data(album.coverUri).crossfade(true).build(),
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            } else {
                Box(Modifier.fillMaxSize().background(Color(0xFF2A2A2A)), contentAlignment = Alignment.Center) {
                    Text("📷", fontSize = 32.sp)
                }
            }
            // Bottom gradient + text
            Box(
                Modifier.fillMaxWidth().align(Alignment.BottomCenter)
                    .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.8f))))
                    .padding(10.dp)
            ) {
                Column {
                    Text(
                        album.name, color = Color.White, fontWeight = FontWeight.Medium,
                        fontSize = 14.sp, maxLines = 1, overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        "${album.count} 项", color = Color.Gray,
                        fontSize = 12.sp
                    )
                }
            }
        }
    }
}

// ── Grid Screen ──
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GridScreen(
    albumName: String,
    items: List<MediaItem>,
    selected: Set<Long>,
    onToggle: (Long) -> Unit,
    onBack: () -> Unit,
    onSelectAll: () -> Unit,
    onDeselectAll: () -> Unit,
    onPlay: () -> Unit
) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(albumName, color = Color.White) },
                navigationIcon = { TextButton(onClick = onBack) { Text("<", color = Color.White, fontSize = 18.sp) } },
                actions = {
                    TextButton(onClick = onSelectAll) { Text("全选", color = Color.White, fontSize = 13.sp) }
                    TextButton(onClick = onDeselectAll) { Text("取消", color = Color.White, fontSize = 13.sp) }
                },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color(0xFF0D0D0D))
            )
        },
        bottomBar = {
            Surface(color = Color(0xFF1A1A1A)) {
                Row(
                    Modifier.fillMaxWidth().padding(12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("已选 ${selected.size} 项", color = Color.Gray, fontSize = 13.sp)
                    Spacer(Modifier.weight(1f))
                    Button(
                        onClick = onPlay, enabled = selected.isNotEmpty(),
                        colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF8B5CF6)),
                        shape = RoundedCornerShape(8.dp)
                    ) {
                        Text("幻灯片 ▶", color = Color.White, fontWeight = FontWeight.Bold)
                    }
                }
            }
        },
        containerColor = Color(0xFF0D0D0D)
    ) { padding ->
        LazyVerticalGrid(
            columns = GridCells.Fixed(3),
            modifier = Modifier.fillMaxSize().padding(padding).padding(2.dp),
            horizontalArrangement = Arrangement.spacedBy(2.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp)
        ) {
            items(items, key = { it.id }) { item ->
                Box(
                    Modifier.aspectRatio(1f).clip(RoundedCornerShape(2.dp)).clickable { onToggle(item.id) }
                        .border(
                            width = if (selected.contains(item.id)) 3.dp else 0.dp,
                            color = if (selected.contains(item.id)) Color(0xFF8B5CF6) else Color.Transparent,
                            shape = RoundedCornerShape(2.dp)
                        )
                ) {
                    AsyncImage(
                        model = ImageRequest.Builder(LocalContext.current).data(item.uri).crossfade(true)
                            .size(200).build(),
                        contentDescription = null, contentScale = ContentScale.Crop,
                        modifier = Modifier.fillMaxSize()
                    )
                    if (item.isVideo) {
                        Surface(
                            Modifier.align(Alignment.BottomEnd).padding(3.dp),
                            shape = CircleShape, color = Color.Black.copy(alpha = 0.6f)
                        ) {
                            Text("▶", color = Color.White, fontSize = 9.sp, modifier = Modifier.padding(2.dp))
                        }
                    }
                    if (selected.contains(item.id)) {
                        Surface(
                            Modifier.align(Alignment.TopLeft).padding(3.dp),
                            shape = CircleShape, color = Color(0xFF8B5CF6)
                        ) {
                            Text("✓", color = Color.White, fontSize = 12.sp, modifier = Modifier.padding(2.dp))
                        }
                    }
                }
            }
        }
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
                title = { Text("幻灯片", color = Color.White) },
                navigationIcon = { TextButton(onClick = onBack) { Text("<", color = Color.White, fontSize = 18.sp) } },
                colors = TopAppBarDefaults.topAppBarColors(containerColor = Color(0xFF0D0D0D))
            )
        },
        containerColor = Color(0xFF0D0D0D)
    ) { padding ->
        Column(Modifier.fillMaxSize().padding(padding)) {
            // Transition
            SettingsRow("过渡动画", "渐隐", onClick = {})
            HorizontalDivider(color = Color(0xFF2A2A2A))
            // Duration
            SettingsRow("播放间隔", "${duration}秒") {
                val new = if (duration >= 10) 1 else duration + 1
                onDurationChange(new)
            }
            HorizontalDivider(color = Color(0xFF2A2A2A))
            // Random
            SettingsToggle("随机播放", randomMode, onRandomChange)
            HorizontalDivider(color = Color(0xFF2A2A2A))
            // Zoom effect
            SettingsToggle("逐渐放大效果", zoomEffect, onZoomChange)
            HorizontalDivider(color = Color(0xFF2A2A2A))

            Spacer(Modifier.weight(1f))
            // Start button
            Button(
                onClick = onStart,
                modifier = Modifier.fillMaxWidth().padding(16.dp),
                colors = ButtonDefaults.buttonColors(containerColor = Color(0xFF8B5CF6)),
                shape = RoundedCornerShape(8.dp)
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
        Text(label, color = Color.White, fontSize = 15.sp)
        Spacer(Modifier.weight(1f))
        Text(value, color = Color.Gray, fontSize = 14.sp)
        Text(" >", color = Color.Gray, fontSize = 14.sp)
    }
}

@Composable
fun SettingsToggle(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, color = Color.White, fontSize = 15.sp)
        Spacer(Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onChange, colors = SwitchDefaults.colors(checkedTrackColor = Color(0xFF8B5CF6)))
    }
}

// ── Player ──
@Composable
fun SlideShowPlayer(
    items: List<MediaItem>,
    durationSeconds: Int,
    random: Boolean,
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

    LaunchedEffect(Unit) {
        order = (items.indices).toList()
        if (random) order = order.shuffled()
    }

    // Auto-hide UI
    LaunchedEffect(showUI, paused) {
        if (showUI && !paused) {
            delay(3000)
            showUI = false
        }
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

        // Overlay UI
        AnimatedVisibility(visible = showUI || paused, enter = fadeIn(), exit = fadeOut()) {
            Column(Modifier.fillMaxSize()) {
                // Top bar
                Row(
                    Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    TextButton(onClick = onExit) { Text("< 返回", color = Color.White, fontSize = 14.sp) }
                    Spacer(Modifier.weight(1f))
                    Text(
                        "${idx + 1} / ${order.size}",
                        color = Color.White, fontSize = 13.sp
                    )
                }
                Spacer(Modifier.weight(1f))
                // Bottom
                LinearProgressIndicator(
                    progress = { progress },
                    modifier = Modifier.fillMaxWidth().height(2.dp),
                    color = Color(0xFF8B5CF6), trackColor = Color.White.copy(alpha = 0.15f)
                )
            }
        }

        // Tap to toggle UI
        Box(Modifier.fillMaxSize().clickable { showUI = !showUI })

        // Pause indicator
        if (paused) {
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Text("⏸", color = Color.White.copy(alpha = 0.7f), fontSize = 48.sp)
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

    fun next() {
        if (idx + 1 >= order.size) { onExit(); return }
        idx++; progress = 0f
    }
}

// ── Video Player ──
@Composable
fun VideoPlayer(uri: Uri, onEnd: () -> Unit) {
    val ctx = LocalContext.current
    val player = remember { ExoPlayer.Builder(ctx).build() }
    DisposableEffect(uri) {
        player.setMediaItem(MediaItem.fromUri(uri))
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

// ── Data ──
fun loadAlbums(ctx: android.content.Context): List<Album> {
    val albums = mutableListOf<Album>()
    val seen = mutableSetOf<Long>()
    // Image buckets
    val imgUri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
    val imgProj = arrayOf(MediaStore.Images.Media.BUCKET_ID, MediaStore.Images.Media.BUCKET_DISPLAY_NAME)
    val imgCursor = ctx.contentResolver.query(imgUri, imgProj, null, null, null)
    imgCursor?.use { cursor ->
        while (cursor.moveToNext()) {
            val id = cursor.getLong(0)
            if (seen.contains(id)) continue; seen.add(id)
            val name = cursor.getString(1) ?: "未知"
            val countUri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
            val countCursor = ctx.contentResolver.query(countUri, arrayOf("count(*)"), "${MediaStore.Images.Media.BUCKET_ID}=?", arrayOf(id.toString()), null)
            var count = 0
            countCursor?.use { if (it.moveToFirst()) count = it.getInt(0) }
            // Cover
            val coverCursor = ctx.contentResolver.query(imgUri, arrayOf(MediaStore.Images.Media._ID), "${MediaStore.Images.Media.BUCKET_ID}=?", arrayOf(id.toString()), "${MediaStore.Images.Media.DATE_ADDED} DESC LIMIT 1")
            var coverUri: Uri? = null
            coverCursor?.use {
                if (it.moveToFirst()) {
                    coverUri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, it.getLong(0))
                }
            }
            albums.add(Album(id, name, count, coverUri))
        }
    }
    // Video buckets
    val vidUri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
    val vidProj = arrayOf(MediaStore.Video.Media.BUCKET_ID, MediaStore.Video.Media.BUCKET_DISPLAY_NAME)
    val vidCursor = ctx.contentResolver.query(vidUri, vidProj, null, null, null)
    vidCursor?.use { cursor ->
        while (cursor.moveToNext()) {
            val id = cursor.getLong(0)
            if (seen.contains(id)) continue; seen.add(id)
            val name = cursor.getString(1) ?: "视频"
            val countCursor = ctx.contentResolver.query(vidUri, arrayOf("count(*)"), "${MediaStore.Video.Media.BUCKET_ID}=?", arrayOf(id.toString()), null)
            var count = 0
            countCursor?.use { if (it.moveToFirst()) count = it.getInt(0) }
            var coverUri: Uri? = null
            val coverCursor = ctx.contentResolver.query(vidUri, arrayOf(MediaStore.Video.Media._ID), "${MediaStore.Video.Media.BUCKET_ID}=?", arrayOf(id.toString()), "${MediaStore.Video.Media.DATE_ADDED} DESC LIMIT 1")
            coverCursor?.use {
                if (it.moveToFirst()) {
                    coverUri = ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, it.getLong(0))
                }
            }
            albums.add(Album(id, name, count, coverUri))
        }
    }
    return albums.sortedByDescending { it.count }
}

fun loadMedia(ctx: android.content.Context, album: Album): List<MediaItem> {
    val items = mutableListOf<MediaItem>()
    val sel = "${MediaStore.Images.Media.BUCKET_ID}=?"
    val args = arrayOf(album.id.toString())
    val sort = "${MediaStore.MediaColumns.DATE_ADDED} DESC"

    // Images
    ctx.contentResolver.query(
        MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        arrayOf(MediaStore.Images.Media._ID, MediaStore.Images.Media.DISPLAY_NAME),
        sel, args, sort
    )?.use { cursor ->
        while (cursor.moveToNext()) {
            val id = cursor.getLong(0)
            val name = cursor.getString(1) ?: "unknown"
            val uri = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
            items.add(MediaItem(id, uri, name, false, album.id))
        }
    }

    // Videos
    ctx.contentResolver.query(
        MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        arrayOf(MediaStore.Video.Media._ID, MediaStore.Video.Media.DISPLAY_NAME),
        sel, args, sort
    )?.use { cursor ->
        while (cursor.moveToNext()) {
            val id = cursor.getLong(0)
            val name = cursor.getString(1) ?: "unknown"
            val uri = ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id)
            items.add(MediaItem(id, uri, name, true, album.id))
        }
    }

    return items
}
