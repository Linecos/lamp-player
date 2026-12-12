//! 歌词：同目录同名 `.lrc` 与音频内嵌标签两条来源，顺序由调用方指定
//! （默认旁载优先，见 [`load`]）。
//!
//! 只做「拿到文本并解析时间轴」，不联网、不猜歌词。没有时间戳的纯文本歌词
//! 放在 `plain` 里，界面原样滚动显示。
//!
//! 逐字歌词有两种常见写法，都按「行内时间标签」处理：
//!
//! ```text
//! [00:05.691]大[00:06.365]人[00:06.582]は        ← 方括号内联（网易云/QQ 导出的主流格式）
//! [00:05.691]<00:06.365>大<00:06.582>人        ← 尖括号（增强 LRC）
//! ```
//!
//! 同一起始时间的多行会被合并成一行歌词：带逐字标签的那行是正文，其余行
//! （罗马音、翻译）收进 `translation`。这是国内音乐软件导出「原文 + 音译 +
//! 翻译」三行歌词的标准结构。

use anyhow::Result;
use lofty::config::{ParseOptions, WriteOptions};
use lofty::file::{AudioFile, TaggedFileExt};
use lofty::prelude::ItemKey;
use lofty::probe::Probe;
use std::path::{Path, PathBuf};

/// 一个逐字片段（时间标签之间的文本）
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LyricWord {
    /// 起始时间（毫秒）
    pub time_ms: i64,
    pub text: String,
}

/// 一行带时间戳的歌词
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LyricLine {
    /// 起始时间（毫秒）
    pub time_ms: i64,
    /// 结束时间（毫秒）：下一行的起点，末行按最后一个字推算
    pub end_ms: i64,
    pub text: String,
    /// 逐字时间轴；不足两个片段时为空（整行按行级时间轴处理）
    pub words: Vec<LyricWord>,
    /// 同一时间戳的其余行（罗马音 / 翻译），`\n` 分隔，按文件顺序
    pub translation: String,
}

/// 一次歌词读取的结果
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Lyrics {
    /// 按时间升序；没有时间戳时为空
    pub lines: Vec<LyricLine>,
    /// 无时间轴的纯文本（内嵌歌词常见）；有时间轴时通常为空
    pub plain: String,
    /// 来源：`sidecar` / `embedded` / `none`
    pub source: String,
}

impl Lyrics {
    fn empty() -> Self {
        Self {
            lines: Vec::new(),
            plain: String::new(),
            source: "none".to_string(),
        }
    }

    pub fn is_empty(&self) -> bool {
        self.lines.is_empty() && self.plain.trim().is_empty()
    }
}

/// 读取歌词：默认音频旁的 `.lrc` 优先、其次内嵌；`embedded_first` 反过来让
/// 内嵌先试（设置里的「歌词来源优先级」）。
pub fn load(audio: &Path, embedded_first: bool) -> Result<Lyrics> {
    if embedded_first {
        if let Some(lyrics) = load_embedded(audio) {
            return Ok(lyrics);
        }
        if let Some(lyrics) = load_sidecar(audio) {
            return Ok(lyrics);
        }
    } else {
        if let Some(lyrics) = load_sidecar(audio) {
            return Ok(lyrics);
        }
        if let Some(lyrics) = load_embedded(audio) {
            return Ok(lyrics);
        }
    }
    Ok(Lyrics::empty())
}

/// 旁载歌词；文件不存在或解析不出内容时 `None`
fn load_sidecar(audio: &Path) -> Option<Lyrics> {
    let text = read_sidecar(audio)?;
    let mut lyrics = parse_auto(&text);
    if lyrics.is_empty() {
        return None;
    }
    lyrics.source = "sidecar".to_string();
    Some(lyrics)
}

/// 内嵌歌词；标签读不到或 TTML 解析不出内容时 `None`
fn load_embedded(audio: &Path) -> Option<Lyrics> {
    // 解析失败（文件损坏/格式不支持）等同于没有歌词，不让调用方报错
    let text = read_embedded(audio).ok().flatten()?;
    let mut lyrics = parse_auto(&text);
    if lyrics.is_empty() {
        if crate::lyrics_ttml::looks_like_ttml(&text) {
            // TTML 没解析出东西时不能兜底成纯文本，否则整篇 XML 会被当歌词显示
            return None;
        }
        // 没有时间戳：交给界面当纯文本显示。
        lyrics.plain = text.trim().to_string();
    }
    lyrics.source = "embedded".to_string();
    Some(lyrics)
}

/// 同目录同名歌词的候选扩展名：读取优先级从高到低。
const SIDECAR_EXTENSIONS: [&str; 4] = ["lrc", "LRC", "ttml", "TTML"];

/// 已存在的同名旁载歌词，顺序与 [`read_sidecar`] 一致。
///
/// 「内嵌保存后刷新旁载」也走这里：只认 `.lrc` 的话，旁载其实是 `.ttml`
/// 时旧文件仍会盖住刚写进标签的新歌词。
pub(crate) fn existing_sidecar(audio: &Path) -> Option<PathBuf> {
    SIDECAR_EXTENSIONS
        .iter()
        .map(|extension| audio.with_extension(extension))
        .find(|path| path.is_file())
}

/// 同目录同名歌词：`.lrc` 优先，其次 `.ttml`；两种都大小写不敏感地试。
fn read_sidecar(audio: &Path) -> Option<String> {
    for extension in SIDECAR_EXTENSIONS {
        let path = audio.with_extension(extension);
        if let Ok(text) = std::fs::read(&path) {
            return Some(decode_text(&text));
        }
    }
    None
}

/// LRC 常见 UTF-8；带 BOM 的 UTF-8 / UTF-16 与 GBK / GB18030 也顺手处理。
///
/// 中文 Windows 上「记事本 → 另存为 ANSI」得到的 `.lrc` 是 GBK。以前直接
/// `from_utf8_lossy` 会把整篇歌词变成替换字符，这里先严格校验 UTF-8，失败再按
/// GB18030 解码（GBK 是其子集，能覆盖绝大多数老歌词文件）。
fn decode_text(bytes: &[u8]) -> String {
    if bytes.starts_with(&[0xFF, 0xFE]) || bytes.starts_with(&[0xFE, 0xFF]) {
        let little_endian = bytes[0] == 0xFF;
        let data = &bytes[2..];
        let units: Vec<u16> = data
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| {
                if little_endian {
                    u16::from_le_bytes(*pair)
                } else {
                    u16::from_be_bytes(*pair)
                }
            })
            .collect();
        return String::from_utf16_lossy(&units);
    }

    let bytes = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    match std::str::from_utf8(bytes) {
        Ok(text) => text.to_string(),
        Err(_) => {
            let (text, _, _) = encoding_rs::GB18030.decode(bytes);
            text.into_owned()
        }
    }
}

fn read_embedded(audio: &Path) -> Result<Option<String>> {
    let tagged = Probe::open(audio)?.options(ParseOptions::new()).read()?;
    let Some(tag) = tagged.primary_tag().or_else(|| tagged.first_tag()) else {
        return Ok(None);
    };
    // 同步歌词优先，其次无时间轴歌词
    let text = tag
        .get_string(ItemKey::Lyrics)
        .or_else(|| tag.get_string(ItemKey::UnsyncLyrics))
        .map(str::to_string);
    Ok(text)
}

/// 按内容挑解析器：TTML 是 XML，其余一律按 LRC 处理。
///
/// 旁载与内嵌两条路都可能遇到 TTML（Apple Music 导出的歌词就是 TTML），
/// 所以统一在这里分派，而不是按扩展名猜。
fn parse_auto(text: &str) -> Lyrics {
    if crate::lyrics_ttml::looks_like_ttml(text) {
        return crate::lyrics_ttml::parse(text);
    }
    parse(text)
}

/// 解析歌词：行级时间轴 + 行内逐字标签 + 同时间戳多行合并。
pub fn parse(text: &str) -> Lyrics {
    let offset = parse_offset(text);
    let mut raw_lines: Vec<RawLine> = Vec::new();
    let mut plain_lines: Vec<String> = Vec::new();

    for raw in text.lines() {
        let raw = raw.trim();
        if raw.is_empty() {
            continue;
        }
        let (stamps, rest) = leading_stamps(raw);
        if stamps.is_empty() {
            // 没有时间戳：可能是纯文本歌词，也可能是 `[ar:xxx]` 之类的元数据。
            // 元数据行在 leading_stamps 里会被剥掉，这里只剩真正的文本行。
            if !rest.is_empty() {
                plain_lines.push(rest.to_string());
            }
            continue;
        }
        for stamp in stamps {
            // 与 `shift_timestamps` 对齐：offset 把时间推成负数时夹到 0
            let start = (stamp + offset).max(0);
            let (line_text, words) = split_words(rest, start, offset);
            raw_lines.push(RawLine {
                time_ms: start,
                text: line_text,
                words,
            });
        }
    }

    let lines = group_lines(raw_lines);

    Lyrics {
        plain: if lines.is_empty() {
            plain_lines.join("\n")
        } else {
            String::new()
        },
        lines,
        source: "none".to_string(),
    }
}

/// 一行尚未分组的原始歌词
pub(crate) struct RawLine {
    pub(crate) time_ms: i64,
    pub(crate) text: String,
    pub(crate) words: Vec<LyricWord>,
}

/// 剥掉行首连续的时间标签，返回（时间戳列表，剩余文本）
fn leading_stamps(raw: &str) -> (Vec<i64>, &str) {
    let mut stamps = Vec::new();
    let mut rest = raw;
    while let Some(stripped) = rest.strip_prefix('[') {
        let Some(end) = stripped.find(']') else {
            break;
        };
        let inner = &stripped[..end];
        match parse_timestamp(inner) {
            Some(ms) => {
                stamps.push(ms);
                rest = &stripped[end + 1..];
            }
            // `[ar:xxx]` / `[ti:xxx]` 这类元数据：整行丢弃
            None => {
                if is_metadata_tag(inner) {
                    rest = "";
                }
                break;
            }
        }
    }
    (stamps, rest)
}

/// `ar:歌手` / `offset:-500` 这类非时间标签
fn is_metadata_tag(inner: &str) -> bool {
    match inner.split_once(':') {
        Some((key, _)) => !key.is_empty() && key.chars().all(|c| c.is_ascii_alphabetic()),
        None => false,
    }
}

/// `[offset:+500]` → 毫秒偏移
fn parse_offset(text: &str) -> i64 {
    for raw in text.lines() {
        let raw = raw.trim();
        let Some(inner) = raw.strip_prefix('[').and_then(|s| s.strip_suffix(']')) else {
            continue;
        };
        let Some((key, value)) = inner.split_once(':') else {
            continue;
        };
        if key.eq_ignore_ascii_case("offset") {
            return value.trim().parse().unwrap_or(0);
        }
    }
    0
}

/// 把行内时间标签拆成逐字片段。
///
/// `content` 已经去掉了行首的行级时间戳；第一个片段沿用行起始时间。
/// `line_start` 是**已经加过 `offset`** 的行首时间，而行内标签里的是文件里的
/// 绝对时间，必须同样叠加 `offset` 才能和行首落在同一条时间轴上。
/// 返回（去掉标签后的纯文本，逐字片段）。
fn split_words(content: &str, line_start: i64, offset: i64) -> (String, Vec<LyricWord>) {
    let mut text = String::new();
    let mut words: Vec<LyricWord> = Vec::new();
    let mut pending = line_start;
    let mut rest = content;

    loop {
        let Some((idx, ch)) = rest.char_indices().find(|(_, c)| *c == '[' || *c == '<') else {
            push_word(&mut words, &mut text, pending, rest);
            break;
        };
        let (before, after) = rest.split_at(idx);
        if !before.is_empty() {
            push_word(&mut words, &mut text, pending, before);
        }
        let close = if ch == '[' { ']' } else { '>' };
        let inner_start = ch.len_utf8();
        let Some(end) = after[inner_start..].find(close) else {
            // 没有闭合：当普通文本
            push_word(&mut words, &mut text, pending, after);
            break;
        };
        let inner = &after[inner_start..inner_start + end];
        let consumed = inner_start + end + close.len_utf8();
        match parse_timestamp(inner) {
            Some(ms) => {
                // 行内标签同样是文件里的绝对时间：和行首一样叠加 offset，
                // 否则 `[offset:]` 只平移了行级轴，逐字高亮整体错位
                pending = (ms + offset).max(0);
                rest = &after[consumed..];
            }
            None => {
                // 非时间标签（`[ar:xx]`）：原样保留在文本里
                let keep = &after[..consumed];
                push_word(&mut words, &mut text, pending, keep);
                rest = &after[consumed..];
            }
        }
    }

    // 只有一个片段说明没有真正的逐字时间轴，按行级处理
    if words.len() < 2 {
        words.clear();
    }
    (text.trim().to_string(), words)
}

fn push_word(words: &mut Vec<LyricWord>, text: &mut String, time_ms: i64, segment: &str) {
    text.push_str(segment);
    if segment.trim().is_empty() {
        return;
    }
    words.push(LyricWord {
        time_ms,
        text: segment.to_string(),
    });
}

/// 把同一起始时间的行合并：带逐字标签的当正文，其余当译文。
pub(crate) fn group_lines(mut raw: Vec<RawLine>) -> Vec<LyricLine> {
    if raw.is_empty() {
        return Vec::new();
    }
    // sort_by_key 是稳定排序：同一时间戳保持文件里的原始顺序
    raw.sort_by_key(|line| line.time_ms);

    let mut groups: Vec<Vec<RawLine>> = Vec::new();
    for line in raw {
        match groups.last_mut() {
            Some(group) if group[0].time_ms == line.time_ms => group.push(line),
            _ => groups.push(vec![line]),
        }
    }

    let starts: Vec<i64> = groups.iter().map(|group| group[0].time_ms).collect();
    let mut lines = Vec::with_capacity(groups.len());

    for (index, group) in groups.into_iter().enumerate() {
        let mut main = 0usize;
        for (i, line) in group.iter().enumerate() {
            if line.words.len() > group[main].words.len() {
                main = i;
            }
        }
        // 都没有逐字时间轴时，取最长的一行当正文（通常是原文，译文更短）
        if group[main].words.is_empty() {
            for (i, line) in group.iter().enumerate() {
                if line.text.chars().count() > group[main].text.chars().count() {
                    main = i;
                }
            }
        }

        let chosen = &group[main];
        let mut extras: Vec<String> = Vec::new();
        for (i, line) in group.iter().enumerate() {
            if i == main {
                continue;
            }
            let text = line.text.trim();
            if text.is_empty() || text == chosen.text.trim() || extras.iter().any(|e| e == text) {
                continue;
            }
            extras.push(text.to_string());
        }

        let end_ms = match starts.get(index + 1) {
            Some(next) => *next,
            None => chosen
                .words
                .last()
                .map(|word| word.time_ms + 1_000)
                .unwrap_or(chosen.time_ms + 5_000),
        };

        lines.push(LyricLine {
            time_ms: chosen.time_ms,
            end_ms: end_ms.max(chosen.time_ms),
            text: chosen.text.trim().to_string(),
            words: chosen.words.clone(),
            translation: extras.join("\n"),
        });
    }

    lines
}

/// `mm:ss.xx` / `mm:ss:xx` / `mm:ss` → 毫秒；不是时间戳时返回 `None`
fn parse_timestamp(raw: &str) -> Option<i64> {
    let raw = raw.trim();
    let (minutes, rest) = raw.split_once(':')?;
    let minutes: i64 = minutes.trim().parse().ok()?;

    // 秒与小数部分可能用 '.' 或 ':' 分隔
    let (seconds, fraction) = match rest.split_once('.') {
        Some((sec, frac)) => (sec, Some(frac)),
        None => match rest.split_once(':') {
            Some((sec, frac)) => (sec, Some(frac)),
            None => (rest, None),
        },
    };
    let seconds: i64 = seconds.trim().parse().ok()?;
    if seconds >= 60 && fraction.is_none() {
        // 没有小数时允许 `[mm:ss]`，秒数仍应 < 60；超出视为非法
        return None;
    }
    let millis = match fraction {
        Some(frac) => {
            let digits: String = frac.chars().take(3).collect();
            let value: i64 = digits.parse().ok()?;
            match digits.len() {
                0 => 0,
                1 => value * 100,
                2 => value * 10,
                _ => value,
            }
        }
        None => 0,
    };
    Some(minutes * 60_000 + seconds * 1000 + millis)
}

/* ------------------------------------------------------------ 编辑（写） */

/// 读歌词「原文」：旁载优先，其次内嵌。编辑窗要的是能原样编辑的文本
/// （含 `[ti:]`、逐字标签这些结构），不是 [`load`] 那种解析过的行。
///
/// 顺序**不跟随** [`load`] 的 `embedded_first`：编辑窗要显示「这次改的是哪个
/// 文件」，跟着播放顺序漂会让同一首歌的编辑目标随设置变。
///
/// 返回（文本，来源 `sidecar` / `embedded`）；两边都没有时 `None`。
pub fn raw_text(audio: &Path) -> Option<(String, &'static str)> {
    if let Some(text) = read_sidecar(audio) {
        if !text.trim().is_empty() {
            return Some((text, "sidecar"));
        }
    }
    match read_embedded(audio) {
        Ok(Some(text)) if !text.trim().is_empty() => Some((text, "embedded")),
        _ => None,
    }
}

pub fn raw_text_from(audio: &Path, target: &str) -> Option<(String, &'static str)> {
    if target == "embedded" {
        return match read_embedded(audio) {
            Ok(Some(text)) if !text.trim().is_empty() => Some((text, "embedded")),
            _ => None,
        };
    }
    read_sidecar(audio)
        .filter(|text| !text.trim().is_empty())
        .map(|text| (text, "sidecar"))
}

pub fn write_sidecar(audio: &Path, text: &str) -> Result<PathBuf> {
    let path = audio.with_extension("lrc");
    std::fs::write(&path, text)
        .map_err(|error| anyhow::anyhow!("写入歌词失败（{}）: {error}", path.display()))?;
    Ok(path)
}

pub fn write_embedded(audio: &Path, text: &str) -> Result<PathBuf> {
    let mut tagged = lofty::read_from_path(audio)
        .map_err(|error| anyhow::anyhow!("解析元数据失败（{}）: {error}", audio.display()))?;
    if tagged.primary_tag_mut().is_none() {
        let tag_type = tagged.primary_tag_type();
        tagged.insert_tag(lofty::tag::Tag::new(tag_type));
    }
    let tag = tagged
        .primary_tag_mut()
        .ok_or_else(|| anyhow::anyhow!("无法为该格式创建标签"))?;
    let written = tag.insert_text(ItemKey::Lyrics, text.to_string());
    if !written {
        tag.insert_text(ItemKey::UnsyncLyrics, text.to_string());
    }
    if tag.get_string(ItemKey::Lyrics).is_none() && tag.get_string(ItemKey::UnsyncLyrics).is_none()
    {
        anyhow::bail!("该文件格式不支持写入内嵌歌词");
    }
    tagged
        .save_to_path(audio, WriteOptions::default())
        .map_err(|error| anyhow::anyhow!("写入内嵌歌词失败（{}）: {error}", audio.display()))?;
    Ok(audio.to_path_buf())
}

/// 整体平移所有时间戳，单位毫秒。
///
/// 负数是提前（歌词更早出现），正数是延后；平移后不会小于 0（夹到 0）。
/// 方括号 `[mm:ss.xx]` 与尖括号 `<mm:ss.xx>` 一视同仁——逐字歌词里行内那些
/// 标签也是**绝对时间**（见 [`split_words`]），只改行首会让逐字轴错位。
/// `[ti:标题]` / `[offset:500]` 这类元数据、以及正文里的普通方括号不认识成
/// 时间，原样保留。
///
/// 小数位数按原样保留（`.5` → `.5`、`.50` → `.50`、`.500` → `.500`），
/// 免得整体平移把整份歌词的格式改得面目全非。
pub fn shift_timestamps(text: &str, delta_ms: i64) -> String {
    if delta_ms == 0 {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    // 逐段找 `[...]` 与 `<...>`：认识的当时间戳平移，不认识的（`[ti:标题]`
    // 这类元数据、正文里的普通方括号）原样抄过去
    while let Some(pos) = rest.find(['[', '<']) {
        out.push_str(&rest[..pos]);
        let open = rest.as_bytes()[pos] as char;
        let close = if open == '[' { ']' } else { '>' };
        let tail = &rest[pos + 1..];
        let Some(end) = tail.find(close) else {
            // 没有闭合：剩下的一律当正文
            out.push_str(&rest[pos..]);
            return out;
        };
        let inner = &tail[..end];
        if inner.contains('\n') {
            // 跨行的「括号」不可能是时间标签：多半是正文里漏了闭合，
            // 不能让它把下一行的时间戳吞掉，这里只把 `[` 当普通字符
            out.push(open);
            rest = tail;
            continue;
        }
        out.push(open);
        match shift_stamp(inner, delta_ms) {
            Some(shifted) => out.push_str(&shifted),
            None => out.push_str(inner),
        }
        out.push(close);
        rest = &tail[end + 1..];
    }
    out.push_str(rest);
    out
}

/// 平移单个时间戳内容（`01:02.34`），返回改写后的文本；不是时间戳返回 `None`。
fn shift_stamp(inner: &str, delta_ms: i64) -> Option<String> {
    let (stamp, digits) = parse_stamp_with_digits(inner)?;
    let shifted = (stamp + delta_ms).max(0);
    let minutes = shifted / 60_000;
    let seconds = (shifted / 1000) % 60;
    let millis = shifted % 1_000;
    let mut text = format!("{minutes:02}:{seconds:02}");
    match digits {
        0 => {}
        1 => text.push_str(&format!(".{}", millis / 100)),
        2 => text.push_str(&format!(".{:02}", millis / 10)),
        _ => text.push_str(&format!(".{millis:03}")),
    }
    Some(text)
}

/// `[mm:ss]` / `[mm:ss.x]` / `[mm:ss.xx]` / `[mm:ss.xxx]` →（毫秒，小数位数）
///
/// 与 [`parse_timestamp`] 的区别只是多带回小数位数，编辑时要原样还原格式。
fn parse_stamp_with_digits(inner: &str) -> Option<(i64, usize)> {
    let raw = inner.trim();
    if raw.is_empty() || is_metadata_tag(raw) {
        return None;
    }
    let (minutes, rest) = raw.split_once(':')?;
    if minutes.is_empty() || !minutes.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let minutes: i64 = minutes.parse().ok()?;
    let (seconds, fraction) = match rest.split_once('.') {
        Some((sec, frac)) => (sec, Some(frac)),
        None => (rest, None),
    };
    if seconds.is_empty() || !seconds.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let seconds: i64 = seconds.parse().ok()?;
    let digits = fraction.map_or(0, str::len);
    if digits > 3 || !fraction.is_none_or(|f| f.chars().all(|c| c.is_ascii_digit())) {
        return None;
    }
    let millis = match fraction {
        None => 0,
        Some(frac) => {
            let value: i64 = if frac.is_empty() {
                0
            } else {
                frac.parse().ok()?
            };
            match digits {
                0 => 0,
                1 => value * 100,
                2 => value * 10,
                _ => value,
            }
        }
    };
    Some((minutes * 60_000 + seconds * 1_000 + millis, digits))
}

#[cfg(test)]
mod tests {
    use super::{parse, parse_timestamp};

    #[test]
    fn parses_basic_timestamps() {
        assert_eq!(parse_timestamp("01:02.34"), Some(62_340));
        assert_eq!(parse_timestamp("00:05"), Some(5_000));
        assert_eq!(parse_timestamp("02:03:45"), Some(123_450));
        assert_eq!(parse_timestamp("ar:歌手"), None);
    }

    #[test]
    fn parses_multiple_stamps_and_metadata() {
        let text = "[ti:夜航]\n[ar:林间电台]\n[00:01.00]第一行\n\
                    [00:03.50][00:10.00]副歌\n[00:05.20]\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines.len(), 4);
        assert_eq!(lyrics.lines[0].time_ms, 1_000);
        assert_eq!(lyrics.lines[0].text, "第一行");
        assert_eq!(lyrics.lines[1].time_ms, 3_500);
        assert_eq!(lyrics.lines[2].time_ms, 5_200);
        assert_eq!(lyrics.lines[2].text, "", "间奏空行要保留成空文本");
        assert_eq!(lyrics.lines[3].time_ms, 10_000);
        assert!(lyrics.plain.is_empty());
    }

    #[test]
    fn parses_inline_word_timestamps() {
        let text = "[00:05.691]大[00:06.365]人[00:06.582]は[00:07.468]\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines.len(), 1);
        let line = &lyrics.lines[0];
        assert_eq!(line.text, "大人は");
        assert_eq!(line.words.len(), 3);
        assert_eq!(line.words[0].time_ms, 5_691);
        assert_eq!(line.words[0].text, "大");
        assert_eq!(line.words[1].time_ms, 6_365);
        assert_eq!(line.words[2].time_ms, 6_582);
        assert_eq!(line.end_ms, 7_582, "末行按最后一个字 +1s 收尾");
    }

    #[test]
    fn merges_translation_lines_with_same_timestamp() {
        // 原文（逐字）/ 罗马音 / 翻译三行同一时间戳，是日文歌词的常见结构
        let text = "[00:05.691]大[00:06.365]人[00:06.582]は\n\
                    [00:05.691]o to na wa\n\
                    [00:05.691]大人是啊\n\
                    [00:09.019]次[00:09.500]の[00:09.800]行\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines.len(), 2);
        assert_eq!(lyrics.lines[0].text, "大人は");
        assert_eq!(lyrics.lines[0].translation, "o to na wa\n大人是啊");
        assert_eq!(lyrics.lines[0].words.len(), 3);
        assert_eq!(lyrics.lines[0].end_ms, 9_019);
        assert_eq!(lyrics.lines[1].translation, "");
    }

    #[test]
    fn parses_angle_bracket_words() {
        let text = "[00:01.00]<00:01.00>Hel<00:01.50>lo\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines[0].text, "Hello");
        assert_eq!(lyrics.lines[0].words.len(), 2);
        assert_eq!(lyrics.lines[0].words[1].time_ms, 1_500);
    }

    #[test]
    fn applies_offset_tag() {
        let text = "[offset:-500]\n[00:02.00]第一行\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines[0].time_ms, 1_500);
    }

    /// `[offset:]` 是「整体」平移：行内逐字标签也要跟着走，
    /// 否则行首对上了、逐字高亮还慢半拍
    #[test]
    fn offset_also_shifts_inline_word_tags() {
        let text = "[offset:-500]\n[00:02.00]<00:02.00>Hel<00:02.50>lo\n";
        let lyrics = parse(text);
        let line = &lyrics.lines[0];
        assert_eq!(line.time_ms, 1_500);
        assert_eq!(line.words.len(), 2);
        assert_eq!(line.words[0].time_ms, 1_500, "首字应与行首对齐");
        assert_eq!(line.words[1].time_ms, 2_000, "行内标签同样叠加 offset");
    }

    /// 一行多个行级时间戳（重复合唱句）：每个片段的逐字轴以**自己的**行首为基准
    #[test]
    fn offset_shifts_each_line_stamp_before_word_tags() {
        let text = "[offset:-500]\n[00:05.00][00:09.00]<00:05.00>Hi<00:05.50>ya\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines.len(), 2);
        assert_eq!(lyrics.lines[0].time_ms, 4_500);
        assert_eq!(lyrics.lines[0].words[0].time_ms, 4_500);
        assert_eq!(lyrics.lines[1].time_ms, 8_500);
        assert_eq!(lyrics.lines[1].words[0].time_ms, 4_500);
    }

    /// offset 把时间推成负数时夹到 0，和 `shift_timestamps` 的 `max(0)` 一致
    #[test]
    fn offset_clamps_negative_timestamps() {
        let text = "[offset:-9000]\n[00:02.00]<00:02.00>Hi<00:02.50>ya\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines[0].time_ms, 0);
        assert_eq!(lyrics.lines[0].words[0].time_ms, 0);
    }

    #[test]
    fn single_word_is_not_treated_as_word_timing() {
        let text = "[00:01.00]整行歌词[00:02.00]\n";
        let lyrics = parse(text);
        assert_eq!(lyrics.lines[0].text, "整行歌词");
        assert!(lyrics.lines[0].words.is_empty());
    }

    #[test]
    fn falls_back_to_plain_text() {
        let lyrics = parse("第一段\n第二段\n");
        assert!(lyrics.lines.is_empty());
        assert_eq!(lyrics.plain, "第一段\n第二段");
    }

    #[test]
    fn decodes_utf16_sidecar() {
        // 带 BOM 的 UTF-16LE，Windows 记事本常见
        let mut bytes = vec![0xFF, 0xFE];
        for unit in "[00:01.00]你好".encode_utf16() {
            bytes.extend_from_slice(&unit.to_le_bytes());
        }
        let text = super::decode_text(&bytes);
        assert!(text.starts_with("[00:01.00]你好"));
    }

    #[test]
    fn decodes_gbk_sidecar() {
        // 中文 Windows「另存为 ANSI」得到的 GBK 歌词
        let (bytes, _, _) = encoding_rs::GBK.encode("[00:01.00]你好，世界");
        assert_eq!(super::decode_text(&bytes), "[00:01.00]你好，世界");
    }

    #[test]
    fn decodes_utf8_with_bom() {
        let mut bytes = vec![0xEF, 0xBB, 0xBF];
        bytes.extend_from_slice("[00:01.00]你好".as_bytes());
        assert_eq!(super::decode_text(&bytes), "[00:01.00]你好");
    }

    /* ------------------------------------------------------ 时间戳整体平移 */

    #[test]
    fn shifts_every_timestamp_by_delta() {
        // 延后 1.5 秒：01:02.34 → 01:03.84
        let text = "[00:01.00]第一行\n[01:02.34]第二行\n";
        assert_eq!(
            super::shift_timestamps(text, 1_500),
            "[00:02.50]第一行\n[01:03.84]第二行\n"
        );
    }

    #[test]
    fn shifts_backwards_and_clamps_at_zero() {
        // 提前 2 秒：前面的行会被夹到 00:00.00，后面的正常减
        let text = "[00:01.00]早\n[00:05.00]晚\n";
        assert_eq!(
            super::shift_timestamps(text, -2_000),
            "[00:00.00]早\n[00:03.00]晚\n"
        );
    }

    #[test]
    fn keeps_fraction_digit_count() {
        let text = "[00:01]无小数\n[00:02.5]一位\n[00:03.50]两位\n[00:04.500]三位\n";
        assert_eq!(
            super::shift_timestamps(text, 100),
            "[00:01]无小数\n[00:02.6]一位\n[00:03.60]两位\n[00:04.600]三位\n"
        );
    }

    #[test]
    fn shifts_inline_word_timestamps_too() {
        // 逐字歌词的行内标签是绝对时间：只改行首会让逐字轴错位
        let text = "[00:05.691]大[00:06.365]人\n[00:05.691]<00:06.500>大<00:07.000>人\n";
        assert_eq!(
            super::shift_timestamps(text, 1_000),
            "[00:06.691]大[00:07.365]人\n[00:06.691]<00:07.500>大<00:08.000>人\n"
        );
    }

    #[test]
    fn leaves_metadata_tags_alone() {
        let text = "[ti:标题 A:B]\n[ar:歌手]\n[offset:+500]\n[00:10.00]正文\n";
        assert_eq!(
            super::shift_timestamps(text, 1_000),
            "[ti:标题 A:B]\n[ar:歌手]\n[offset:+500]\n[00:11.00]正文\n"
        );
    }

    #[test]
    fn keeps_multi_timestamp_lines_and_crlf() {
        // 一行多个时间戳（副歌复用）+ CRLF：换行与 \r 都要原样留着
        let text = "[00:10.00][00:20.00]副歌\r\n[00:30.00]尾声\r\n";
        assert_eq!(
            super::shift_timestamps(text, 5_000),
            "[00:15.00][00:25.00]副歌\r\n[00:35.00]尾声\r\n"
        );
    }

    #[test]
    fn shift_is_identity_for_zero() {
        let text = "[00:01.00]一\n随便的 [方括号] 文本\n";
        assert_eq!(super::shift_timestamps(text, 0), text);
    }

    #[test]
    fn shift_survives_broken_brackets() {
        // 没有闭合的 `[` 与正文里的 `<3`：不 panic、不改写
        let text = "[00:01.00]未闭合 [ 的 [方括号\n[00:02.00]爱你 <3\n";
        assert_eq!(
            super::shift_timestamps(text, 1_000),
            "[00:02.00]未闭合 [ 的 [方括号\n[00:03.00]爱你 <3\n"
        );
    }
}
