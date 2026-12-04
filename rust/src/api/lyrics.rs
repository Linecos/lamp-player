//! 歌词读取：同目录 `.lrc` 与音频内嵌标签，顺序由 `embedded_first` 指定。另提供
//! 编辑用的原文读写与「整体平移时间戳」。

use crate::lyrics as core;
use anyhow::Result;
use std::path::Path;

/// 一个逐字片段（时间标签之间的文本）
pub struct LyricWord {
    /// 起始时间（毫秒）
    pub time_ms: i64,
    pub text: String,
}

/// 一行带时间戳的歌词
pub struct LyricLine {
    /// 起始时间（毫秒）
    pub time_ms: i64,
    /// 结束时间（毫秒）
    pub end_ms: i64,
    pub text: String,
    /// 逐字时间轴；为空表示整行按行级时间轴处理
    pub words: Vec<LyricWord>,
    /// 同一时间戳的其余行（罗马音 / 翻译），`\n` 分隔
    pub translation: String,
}

/// 一次歌词读取的结果
pub struct TrackLyrics {
    /// 按时间升序；没有时间戳时为空
    pub lines: Vec<LyricLine>,
    /// 无时间轴的纯文本（内嵌歌词常见）
    pub plain: String,
    /// 来源：`sidecar` / `embedded` / `none`
    pub source: String,
}

/// 读取曲目歌词。
///
/// `embedded_first` 决定两条来源的先后：默认 `false` 是旁载 `.lrc` 优先、其次
/// 内嵌标签；`true` 反过来（设置里的「歌词来源优先级」）。
///
/// 没有歌词是正常情况（返回空结构，`source` 为 `none`），不报错；
/// 只有路径本身不可读时才返回错误。
pub fn lyrics_load(path: String, embedded_first: bool) -> Result<TrackLyrics> {
    let lyrics = core::load(Path::new(&path), embedded_first)?;
    Ok(TrackLyrics {
        lines: lyrics
            .lines
            .into_iter()
            .map(|line| LyricLine {
                time_ms: line.time_ms,
                end_ms: line.end_ms,
                text: line.text,
                words: line
                    .words
                    .into_iter()
                    .map(|word| LyricWord {
                        time_ms: word.time_ms,
                        text: word.text,
                    })
                    .collect(),
                translation: line.translation,
            })
            .collect(),
        plain: lyrics.plain,
        source: lyrics.source,
    })
}

/// 编辑用的歌词原文。
pub struct RawLyrics {
    /// 原文（LRC / TTML 原样，没有歌词时为空字符串）
    pub text: String,
    /// 来源：`sidecar`（同名 `.lrc` / `.ttml`）/ `embedded`（音频标签）/ `none`
    pub source: String,
}

/// 读取歌词原文。没有歌词返回空结构，不报错。
pub fn lyrics_read_raw(path: String, target: Option<String>) -> Result<RawLyrics> {
    let found = match target.as_deref() {
        Some(side) => core::raw_text_from(Path::new(&path), side),
        None => core::raw_text(Path::new(&path)),
    };
    match found {
        Some((text, source)) => Ok(RawLyrics {
            text,
            source: source.to_string(),
        }),
        None => Ok(RawLyrics {
            text: String::new(),
            source: "none".to_string(),
        }),
    }
}

/// 整体平移歌词时间戳（单位毫秒，负数提前 / 正数延后），返回新文本。
///
/// 纯文本变换，不碰文件——界面先调它把新文本显示出来，用户确认后再
/// [`lyrics_save_raw`] 落盘，这样「快进多少」是看得见的。
pub fn lyrics_shift_raw(text: String, delta_ms: i64) -> String {
    core::shift_timestamps(&text, delta_ms)
}

/// 保存歌词原文，返回写入的路径。
///
/// `target` 决定落到哪儿：
/// - `sidecar`（默认）：同名 `.lrc`（UTF-8），不动音频文件
/// - `embedded`：写进音频文件自己的标签（`Lyrics`，退回 `UnsyncLyrics`）
///
/// 默认写旁载是有原因的：改内嵌标签要重写整个音频文件，风险与代价都大得多。
/// 但有些用户就是想让歌词跟着文件走（换机器、丢 `.lrc` 都还在），所以给一个
/// 显式开关，由界面上的分段按钮决定，不替用户做选择。
pub fn lyrics_save_raw(path: String, text: String, target: String) -> Result<String> {
    let audio = Path::new(&path);
    let written = if target == "embedded" {
        let written = core::write_embedded(audio, &text)?;
        // 读取侧是「旁载优先」（见 `core::raw_text`）。已经有同名 `.lrc` 时
        // 顺手把同一份文本刷进去，否则旧的 `.lrc` 会把刚落进标签的新歌词盖住，
        // 用户看到的还是改之前那份，像没保存成功。
        // 没有 `.lrc` 就不建：选了「写进标签」却凭空多出一个旁载文件更怪。
        let sidecar = audio.with_extension("lrc");
        if sidecar.is_file() {
            std::fs::write(&sidecar, &text).map_err(|error| {
                anyhow::anyhow!("更新同名 .lrc 失败（{}）: {error}", sidecar.display())
            })?;
        }
        written
    } else {
        core::write_sidecar(audio, &text)?
    };
    Ok(written.to_string_lossy().into_owned())
}
