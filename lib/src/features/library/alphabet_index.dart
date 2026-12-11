import 'dart:math' as math;

import '../../common/text/pinyin_key.dart';

/// 「分不出首字母」的桶：数字、符号、日文假名、空名都归到这里。
const String alphabetOtherBucket = '#';

/// 名称落在哪个字母桶。
///
/// - 拉丁字母开头取首字母大写（`maroon` → `M`）；
/// - 汉字取**拼音**首字母（`周杰伦` → `zhou` → `Z`，`林俊杰` → `L`）；
/// - 数字 / 符号 / 假名等分不出首字母的进 [alphabetOtherBucket]。
///
/// 只转第一个字，不整串转拼音：这里一个字母就决定分组，多转的部分纯浪费。
String alphabetBucketOf(String name) {
  final String text = name.trim();
  if (text.isEmpty) {
    return alphabetOtherBucket;
  }
  final int rune = text.runes.first;
  if (_isLatinLetter(rune)) {
    return String.fromCharCode(rune).toUpperCase();
  }
  if (isCjkRune(rune)) {
    final String key = buildPinyinKey(String.fromCharCode(rune));
    final String full = key.split('|').first;
    if (full.isNotEmpty && _isLatinLetter(full.runes.first)) {
      return String.fromCharCode(full.runes.first).toUpperCase();
    }
  }
  return alphabetOtherBucket;
}

/// 一个字母桶（`A`…`Z` / `#`）
class AlphabetBucket<T> {
  AlphabetBucket(this.letter);

  final String letter;
  final List<T> items = <T>[];

  int get length => items.length;
}

/// 按首字母分组，组内按拼音 / 字母序排好，返回顺序是 `A`…`Z` 再接 `#`。
///
/// 组内排序用拼音全拼，所以同一桶里的中文是按读音排的（张 zhang 在周 zhou
/// 之前），而不是按码位——码位序在汉字上完全是乱的。
///
/// 名称只取一次、排序键只算一次，排序本身不再做任何字符串转换。
List<AlphabetBucket<T>> groupByAlphabet<T>(
  Iterable<T> items,
  String Function(T item) labelOf,
) {
  final List<_AlphabetEntry<T>> entries = <_AlphabetEntry<T>>[];
  int index = 0;
  for (final T item in items) {
    final String label = labelOf(item);
    entries.add(
      _AlphabetEntry<T>(
        item: item,
        letter: alphabetBucketOf(label),
        sortKey: _sortKeyOf(label),
        index: index,
      ),
    );
    index += 1;
  }
  entries.sort((_AlphabetEntry<T> a, _AlphabetEntry<T> b) {
    final int byBucket = a.rank.compareTo(b.rank);
    if (byBucket != 0) {
      return byBucket;
    }
    final int byKey = a.sortKey.compareTo(b.sortKey);
    if (byKey != 0) {
      return byKey;
    }
    // 同键时保留入参顺序，避免同一批数据两次分组排出不同结果
    return a.index.compareTo(b.index);
  });

  final List<AlphabetBucket<T>> buckets = <AlphabetBucket<T>>[];
  for (final _AlphabetEntry<T> entry in entries) {
    if (buckets.isEmpty || buckets.last.letter != entry.letter) {
      buckets.add(AlphabetBucket<T>(entry.letter));
    }
    buckets.last.items.add(entry.item);
  }
  return buckets;
}

class _AlphabetEntry<T> {
  _AlphabetEntry({
    required this.item,
    required this.letter,
    required this.sortKey,
    required this.index,
  });

  final T item;
  final String letter;
  final String sortKey;
  final int index;

  int get rank => _bucketRank(letter);
}

int _bucketRank(String letter) {
  if (letter.length == 1) {
    final int code = letter.codeUnitAt(0);
    if (code >= 0x41 && code <= 0x5A) {
      return code - 0x41;
    }
  }
  return 26;
}

String _sortKeyOf(String label) =>
    '${buildPinyinKey(label).split('|').first}\u0000${label.toLowerCase()}';

bool _isLatinLetter(int rune) =>
    (rune >= 0x41 && rune <= 0x5A) || (rune >= 0x61 && rune <= 0x7A);

/// 字母分段的网格几何：算每段从哪开始，供字母导航跳转用。
///
/// 和 [AlphabetGridView] 的布局共用一套算式：列数 = 可用宽度能放下几列
/// （向上取整，与 delegate 的取值规则一致），列宽把剩余空间均分，
/// 行高 = 列宽 + [tileExtraHeight]。
///
/// 行高跟着列宽走，是因为卡片内容本身只随宽度变高：封面就是一个按宽度撑满的
/// 正方形，底下只有固定几行字。写死一个高度的话，列宽一变（开关侧栏、加减
/// 列数）卡片就会在底下空出一截或挤到封面。跳转要落得准，就不能靠「估」，
/// 两侧任何一边改了布局参数，都要把这里一起改 —— 测试里有「点了字母，该段
/// 标题就在顶上」的断言兜底。
class AlphabetGridMetrics {
  const AlphabetGridMetrics({
    required this.viewportWidth,
    required this.tileWidth,
    required this.tileExtraHeight,
    required this.crossAxisSpacing,
    required this.mainAxisSpacing,
    required this.headerExtent,
    required this.topPadding,
    this.columns,
  });

  /// 强制列数：侧栏动画期间终态列数已经定了，中途宽度还没到位，按宽度重新
  /// 取整会算回旧列数（卡片宽度就会在第一帧跳一下）
  final int? columns;

  /// 网格可用的横向宽度（已扣掉字母导航预留的那一条）
  final double viewportWidth;

  /// 卡片宽度上限：列数按它算，实际列宽把剩余空间均分，可能比它略窄
  final double tileWidth;

  /// 卡片高度比列宽多出的那一截（封面以外：上下内边距、行距、两行字）
  final double tileExtraHeight;

  final double crossAxisSpacing;
  final double mainAxisSpacing;

  /// 每段标题占的高度（含标题上下的空隙）
  final double headerExtent;

  /// 第一段标题之前的内边距
  final double topPadding;

  int get crossAxisCount =>
      columns ??
      math.max(1, (viewportWidth / (tileWidth + crossAxisSpacing)).ceil());

  double get childCrossAxisExtent =>
      (viewportWidth - crossAxisSpacing * (crossAxisCount - 1)) /
      crossAxisCount;

  double get childMainAxisExtent => childCrossAxisExtent + tileExtraHeight;

  /// 一段网格自身的高度（行数按列数折算，行间距只算在行与行之间）
  double gridExtent(int count) {
    if (count <= 0) {
      return 0;
    }
    final int rows = (count / crossAxisCount).ceil();
    return rows * childMainAxisExtent + (rows - 1) * mainAxisSpacing;
  }

  /// 每段标题的滚动偏移（按 [counts] 逐段累加）。
  ///
  /// 布局时算一次存起来，滚动通知只查表。以前是每个滚动事件都对每一段重新
  /// 从头累加一遍（O(段数²)），滚一下白算几百次。
  List<double> sectionOffsets(Iterable<int> counts) {
    final List<double> offsets = <double>[];
    double offset = topPadding;
    for (final int count in counts) {
      offsets.add(offset);
      offset += headerExtent + gridExtent(count);
    }
    return offsets;
  }
}
