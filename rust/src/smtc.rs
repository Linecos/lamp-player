//! Windows 系统媒体控制（SMTC）。
//!
//! 作用：让键盘媒体键、耳机线控、任务栏缩略图按钮、Windows 音量浮层都能
//! 看到并控制本应用正在播放的曲目。
//!
//! 实现方式是借用一个**静音的** [`MediaPlayer`] 拿到它的
//! `SystemMediaTransportControls`：真正的音频仍由 BASS 输出，所以先把
//! `CommandManager` 关掉，避免 Windows 去驱动这个空播放器。
//!
//! WinRT 要求在已初始化 COM 的线程上激活，而 `frb` 的调用落到线程池，
//! 因此 [`init`] 会先按 MTA 初始化 COM（重复调用无害）。

use anyhow::{anyhow, Result};
use std::sync::{Mutex, OnceLock};
use windows::core::HSTRING;
use windows::Foundation::TimeSpan;
use windows::Foundation::TypedEventHandler;
use windows::Media::Playback::MediaPlayer;
use windows::Media::{
    AutoRepeatModeChangeRequestedEventArgs, MediaPlaybackAutoRepeatMode, MediaPlaybackStatus,
    MediaPlaybackType, PlaybackPositionChangeRequestedEventArgs,
    ShuffleEnabledChangeRequestedEventArgs, SystemMediaTransportControls,
    SystemMediaTransportControlsButton, SystemMediaTransportControlsButtonPressedEventArgs,
    SystemMediaTransportControlsTimelineProperties,
};
use windows::Storage::Streams::{
    DataWriter, InMemoryRandomAccessStream, RandomAccessStreamReference,
};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

/// 系统发来的控制命令
///
/// 带 `f64` 之后不再是 `Eq`：只比较相等性就够了。
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Command {
    Play,
    Pause,
    Next,
    Previous,
    Stop,
    /// 系统浮层里拖了进度条：跳到这个秒数
    SeekTo(f64),
    /// 系统浮层里点了「循环」（None / 列表 / 单曲，三档）
    Repeat(RepeatMode),
    /// 系统浮层里点了「随机」
    Shuffle(bool),
}

/// 循环模式，与 SMTC 的 `MediaPlaybackAutoRepeatMode` 一一对应
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RepeatMode {
    Off,
    List,
    Track,
}

impl RepeatMode {
    fn to_auto(self) -> MediaPlaybackAutoRepeatMode {
        match self {
            RepeatMode::Off => MediaPlaybackAutoRepeatMode::None,
            RepeatMode::List => MediaPlaybackAutoRepeatMode::List,
            RepeatMode::Track => MediaPlaybackAutoRepeatMode::Track,
        }
    }

    fn from_auto(mode: MediaPlaybackAutoRepeatMode) -> Self {
        if mode == MediaPlaybackAutoRepeatMode::Track {
            RepeatMode::Track
        } else if mode == MediaPlaybackAutoRepeatMode::List {
            RepeatMode::List
        } else {
            RepeatMode::Off
        }
    }
}

/// 播放状态（只区分 SMTC 关心的三种）
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlayState {
    Playing,
    Paused,
    Stopped,
}

struct Session {
    /// 仅用于持有 SMTC 的宿主；不要让它播放任何媒体
    _player: MediaPlayer,
    smtc: SystemMediaTransportControls,
}

/// `None` 表示尚未初始化；初始化失败也会留在 `None`，下次调用重试
static SESSION: OnceLock<Mutex<Option<Session>>> = OnceLock::new();

/// 1×1 全透明 PNG：没有封面的曲目用它顶掉上一首的缩略图
const BLANK_PNG: &[u8] = &[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
    0x42, 0x60, 0x82,
];

fn session() -> &'static Mutex<Option<Session>> {
    SESSION.get_or_init(|| Mutex::new(None))
}

thread_local! {
    /// 当前线程是否已经进过 MTA。FRB 把 Future 派到线程池，初始化和后续
    /// `media_set_track` / `media_set_state` 往往落在不同线程上，只在 init
    /// 那一次 CoInitializeEx，后续 WinRT 调用会随机失败。
    static COM_READY: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// 每条入口先保证本线程已进 MTA；S_FALSE（已初始化过）也算成功
fn ensure_com() -> Result<()> {
    COM_READY.with(|ready| {
        if ready.get() {
            return Ok(());
        }
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }
            .ok()
            .map_err(|error| anyhow!("COM 初始化失败: {error}"))?;
        ready.set(true);
        Ok(())
    })
}

fn lock() -> std::sync::MutexGuard<'static, Option<Session>> {
    session()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 初始化 SMTC；幂等，失败可重试。
///
/// 系统不支持（精简版 Windows、被策略禁用）时返回错误，调用方忽略即可，
/// 不影响播放本身。
pub fn init() -> Result<()> {
    ensure_com()?;
    if lock().is_some() {
        return Ok(());
    }

    let player = MediaPlayer::new().map_err(|error| anyhow!("创建 MediaPlayer 失败: {error}"))?;
    player
        .CommandManager()
        .map_err(|error| anyhow!("读取 CommandManager 失败: {error}"))?
        .SetIsEnabled(false)
        .map_err(|error| anyhow!("关闭 CommandManager 失败: {error}"))?;
    let smtc = player
        .SystemMediaTransportControls()
        .map_err(|error| anyhow!("读取 SMTC 失败: {error}"))?;

    smtc.SetIsEnabled(true)
        .map_err(|error| anyhow!("启用 SMTC 失败: {error}"))?;
    for (name, result) in [
        ("上一首", smtc.SetIsPreviousEnabled(true)),
        ("播放", smtc.SetIsPlayEnabled(true)),
        ("暂停", smtc.SetIsPauseEnabled(true)),
        ("下一首", smtc.SetIsNextEnabled(true)),
    ] {
        if let Err(error) = result {
            // 个别按钮不可用不影响其余功能
            eprintln!("SMTC: 启用{name}按钮失败: {error}");
        }
    }
    // 循环 / 随机没有「IsXxxEnabled」开关：Windows 认的是这两个属性——
    // 会话里报过一次之后，浮层才会把循环、随机按钮点亮（不设永远是灰的）。
    // 这里先报「不支持循环、不随机」的初值，真实状态由 `set_play_mode` 覆盖。
    if let Err(error) = smtc.SetAutoRepeatMode(MediaPlaybackAutoRepeatMode::None) {
        eprintln!("SMTC: 初始化循环模式失败: {error}");
    }
    if let Err(error) = smtc.SetShuffleEnabled(false) {
        eprintln!("SMTC: 初始化随机状态失败: {error}");
    }

    *lock() = Some(Session {
        _player: player,
        smtc,
    });
    Ok(())
}

/// 更新曲目信息；`cover` 为内嵌封面（原始图片字节），没有就沿用系统占位图
pub fn set_track(title: &str, artist: &str, album: &str, cover: Option<&[u8]>) -> Result<()> {
    ensure_com()?;
    // 没有封面时也要把缩略图顶掉：只更新标题 / 艺术家而不动图，
    // Windows 浮层会继续显示上一首的封面，配着新标题看就像放错了歌。
    // 用 1×1 透明 PNG 占位，比留着旧图或干脆不设都干净。
    //
    // 这步要 WriteAsync / FlushAsync 的 .get()，是阻塞 IO，必须在拿全局锁之前做：
    // 拿锁做的话，media_set_state / media_clear 会被一起堵住。
    let reference = match cover {
        Some(bytes) => stream_reference(bytes).ok(),
        None => None,
    }
    .or_else(|| stream_reference(BLANK_PNG).ok());

    let guard = lock();
    let session = guard.as_ref().ok_or_else(|| anyhow!("SMTC 未初始化"))?;

    let updater = session
        .smtc
        .DisplayUpdater()
        .map_err(|error| anyhow!("读取 DisplayUpdater 失败: {error}"))?;
    updater
        .SetType(MediaPlaybackType::Music)
        .map_err(|error| anyhow!("设置媒体类型失败: {error}"))?;

    let properties = updater
        .MusicProperties()
        .map_err(|error| anyhow!("读取 MusicProperties 失败: {error}"))?;
    properties
        .SetTitle(&HSTRING::from(title))
        .map_err(|error| anyhow!("设置标题失败: {error}"))?;
    properties
        .SetArtist(&HSTRING::from(artist))
        .map_err(|error| anyhow!("设置艺术家失败: {error}"))?;
    properties
        .SetAlbumTitle(&HSTRING::from(album))
        .map_err(|error| anyhow!("设置专辑失败: {error}"))?;

    // 没有封面时也要把缩略图顶掉（见函数开头的说明）：占位流已在锁外备好
    if let Some(reference) = reference {
        // 缩略图是装饰性的，失败不该让整次元数据提交失败
        let _ = updater.SetThumbnail(&reference);
    }
    updater
        .Update()
        .map_err(|error| anyhow!("提交元数据失败: {error}"))?;
    let _ = session.smtc.SetIsEnabled(true);
    Ok(())
}

/// 把图片字节包成 WinRT 的随机访问流
fn stream_reference(bytes: &[u8]) -> Result<RandomAccessStreamReference> {
    let writer = DataWriter::new()?;
    writer.WriteBytes(bytes)?;
    let buffer = writer.DetachBuffer()?;

    let stream = InMemoryRandomAccessStream::new()?;
    stream.WriteAsync(&buffer)?.get()?;
    stream.FlushAsync()?.get()?;
    Ok(RandomAccessStreamReference::CreateFromStream(&stream)?)
}

/// 同步播放状态；播完/停止后 Windows 会把浮层收起来
pub fn set_state(state: PlayState) -> Result<()> {
    ensure_com()?;
    let guard = lock();
    let session = guard.as_ref().ok_or_else(|| anyhow!("SMTC 未初始化"))?;
    let status = match state {
        PlayState::Playing => MediaPlaybackStatus::Playing,
        PlayState::Paused => MediaPlaybackStatus::Paused,
        PlayState::Stopped => MediaPlaybackStatus::Stopped,
    };
    session
        .smtc
        .SetPlaybackStatus(status)
        .map_err(|error| anyhow!("设置播放状态失败: {error}"))?;
    Ok(())
}

/// 清空曲目信息并停用 SMTC（退出前调用）
pub fn clear() -> Result<()> {
    ensure_com()?;
    let guard = lock();
    let Some(session) = guard.as_ref() else {
        return Ok(());
    };
    if let Ok(updater) = session.smtc.DisplayUpdater() {
        let _ = updater.ClearAll();
        let _ = updater.Update();
    }
    let _ = session.smtc.SetIsEnabled(false);
    Ok(())
}

/// 同步循环 / 随机状态到系统浮层。
///
/// 不只影响显示：Windows 的循环、随机按钮在会话上报过这两个属性之后才是可点的，
/// 点了之后走 `AutoRepeatModeChangeRequested` / `ShuffleEnabledChangeRequested`。
pub fn set_play_mode(repeat: RepeatMode, shuffle: bool) -> Result<()> {
    ensure_com()?;
    let guard = lock();
    let session = guard.as_ref().ok_or_else(|| anyhow!("SMTC 未初始化"))?;
    session
        .smtc
        .SetAutoRepeatMode(repeat.to_auto())
        .map_err(|error| anyhow!("设置循环模式失败: {error}"))?;
    session
        .smtc
        .SetShuffleEnabled(shuffle)
        .map_err(|error| anyhow!("设置随机状态失败: {error}"))?;
    Ok(())
}

/// 把当前进度同步给系统浮层。
///
/// Windows 的媒体浮层靠这组属性画进度条、也让浮层能拖动 seek：只报
/// `Position` 而不报 `EndTime` 时，浮层不显示进度条。`Position` 由系统按
/// `PlaybackRate` 自己往前推，所以调用方每秒报一次就够，不必跟 250ms 的
/// 进度轮询同频。
///
/// `duration_secs <= 0`（时长未知）时把起止都按 0 报：浮层会收起进度条，
/// 但保留曲目信息，不会显示一条拉到头的假进度。
pub fn set_timeline(position_secs: f64, duration_secs: f64) -> Result<()> {
    ensure_com()?;
    let guard = lock();
    let session = guard.as_ref().ok_or_else(|| anyhow!("SMTC 未初始化"))?;

    let duration = sanitize_seconds(duration_secs);
    let end = time_span(duration);
    let start = time_span(0.0);
    let position = time_span(sanitize_seconds(position_secs).min(duration));

    let props = SystemMediaTransportControlsTimelineProperties::new()
        .map_err(|error| anyhow!("创建时间轴属性失败: {error}"))?;
    props
        .SetStartTime(start)
        .map_err(|error| anyhow!("设置起始时间失败: {error}"))?;
    props
        .SetEndTime(end)
        .map_err(|error| anyhow!("设置总时长失败: {error}"))?;
    props
        .SetPosition(position)
        .map_err(|error| anyhow!("设置播放位置失败: {error}"))?;
    props
        .SetMinSeekTime(start)
        .map_err(|error| anyhow!("设置可拖动起点失败: {error}"))?;
    props
        .SetMaxSeekTime(end)
        .map_err(|error| anyhow!("设置可拖动终点失败: {error}"))?;

    session
        .smtc
        .UpdateTimelineProperties(&props)
        .map_err(|error| anyhow!("提交时间轴失败: {error}"))?;
    // 正常速度播放；变速播放本应用没有，报 1.0 让浮层按真实时间推进
    let _ = session.smtc.SetPlaybackRate(1.0);
    Ok(())
}

/// 秒 → WinRT 的 100ns 时间片；负数与 NaN 都按 0 处理
fn sanitize_seconds(seconds: f64) -> f64 {
    if seconds.is_finite() && seconds > 0.0 {
        seconds
    } else {
        0.0
    }
}

fn time_span(seconds: f64) -> TimeSpan {
    TimeSpan {
        Duration: (seconds * 10_000_000.0).round() as i64,
    }
}

/// 订阅系统按钮事件。
///
/// 只注册一次：重复订阅会让每个媒体键触发多次。回调在 WinRT 线程上执行，
/// 实现方（`api::media`）负责把它送进 ff i 流。
pub fn listen<F, G>(on_command: F, on_seek: G) -> Result<()>
where
    F: Fn(Command) + Send + Sync + 'static,
    G: Fn(f64) + Send + Sync + 'static,
{
    ensure_com()?;
    let guard = lock();
    let session = guard.as_ref().ok_or_else(|| anyhow!("SMTC 未初始化"))?;
    // 三个事件处理器共用同一个回调：`Fn` 不是 `Copy`，各闭包要各持一份 Arc
    let on_command = std::sync::Arc::new(on_command);

    let on_button = std::sync::Arc::clone(&on_command);
    session
        .smtc
        .ButtonPressed(&TypedEventHandler::<
            SystemMediaTransportControls,
            SystemMediaTransportControlsButtonPressedEventArgs,
        >::new(move |_, args| {
            let Some(args) = args.as_ref() else {
                return Ok(());
            };
            let command = match args.Button() {
                Ok(SystemMediaTransportControlsButton::Play) => Command::Play,
                Ok(SystemMediaTransportControlsButton::Pause) => Command::Pause,
                Ok(SystemMediaTransportControlsButton::Next) => Command::Next,
                Ok(SystemMediaTransportControlsButton::Previous) => Command::Previous,
                Ok(SystemMediaTransportControlsButton::Stop) => Command::Stop,
                // 快进/快退/录音等按钮本应用不处理
                _ => return Ok(()),
            };
            on_button(command);
            Ok(())
        }))
        .map_err(|error| anyhow!("注册按钮事件失败: {error}"))?;

    // 循环 / 随机是「属性变更请求」，不走 ButtonPressed：用户点浮层里的循环、
    // 随机按钮时，Windows 只发这两个事件，由应用自己改状态再回报给 SMTC。
    let on_repeat = std::sync::Arc::clone(&on_command);
    session
        .smtc
        .AutoRepeatModeChangeRequested(&TypedEventHandler::<
            SystemMediaTransportControls,
            AutoRepeatModeChangeRequestedEventArgs,
        >::new(move |_, args| {
            let Some(args) = args.as_ref() else {
                return Ok(());
            };
            if let Ok(mode) = args.RequestedAutoRepeatMode() {
                on_repeat(Command::Repeat(RepeatMode::from_auto(mode)));
            }
            Ok(())
        }))
        .map_err(|error| anyhow!("注册循环模式事件失败: {error}"))?;

    let on_shuffle = std::sync::Arc::clone(&on_command);
    session
        .smtc
        .ShuffleEnabledChangeRequested(&TypedEventHandler::<
            SystemMediaTransportControls,
            ShuffleEnabledChangeRequestedEventArgs,
        >::new(move |_, args| {
            let Some(args) = args.as_ref() else {
                return Ok(());
            };
            if let Ok(enabled) = args.RequestedShuffleEnabled() {
                on_shuffle(Command::Shuffle(enabled));
            }
            Ok(())
        }))
        .map_err(|error| anyhow!("注册随机事件失败: {error}"))?;

    // 浮层里拖动进度条：只发「请求位置」，应用自己 seek 完再把新位置报回去。
    // 报过时间轴（`set_timeline`）之后这条事件才会触发。
    let on_seek = std::sync::Arc::new(on_seek);
    session
        .smtc
        .PlaybackPositionChangeRequested(&TypedEventHandler::<
            SystemMediaTransportControls,
            PlaybackPositionChangeRequestedEventArgs,
        >::new(move |_, args| {
            let Some(args) = args.as_ref() else {
                return Ok(());
            };
            if let Ok(position) = args.RequestedPlaybackPosition() {
                on_seek(position.Duration as f64 / 10_000_000.0);
            }
            Ok(())
        }))
        .map_err(|error| anyhow!("注册拖动进度事件失败: {error}"))?;
    Ok(())
}
