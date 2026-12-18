import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app/app_version.dart';
import '../../app/session_store.dart';
import '../../app/update_check.dart';
import '../../common/common.dart';
import '../../rust/api/player.dart' as rust;
import '../../theme/app_theme.dart';
import '../player/equalizer.dart';
import '../player/equalizer_dialog.dart';
import '../player/lyric_source.dart';
import '../player/shortcuts.dart';

import 'theme_controller.dart';
import 'about_dialog.dart';
import 'font_picker_dialog.dart';
import 'lyric_source_dialog.dart';
import 'widgets/settings_rows.dart';
import '../../theme/tokens.dart';

/// 设置页骨架。
///
/// 「外观 → 主题」可切换并持久化；曲库目录与扫描结果在「音乐库」分区里。
class SettingsView extends StatelessWidget {
  const SettingsView({
    super.key,
    this.exclusive = false,
    this.exclusiveActive = false,
    this.switchingOutput = false,
    this.onExclusiveChanged,
    this.closeToTray = true,
    this.onCloseToTrayChanged,
    this.eqEnabled = false,
    this.eqGains = const <double>[],
    this.eqPresetName,
    this.eqCustomPresets = const <EqualizerPreset>[],
    this.onEqualizerChanged,
    this.onEqPresetsChanged,
    this.devices = const <rust.PlayerDevice>[],
    this.lyricFont = '',
    this.onLyricFontChanged,
    this.lyricFontSize = 22,
    this.onLyricFontSizeChanged,
    this.lyricFontWeight = 400,
    this.onLyricFontWeightChanged,
    this.desktopLyricFontSize = 27,
    this.onDesktopLyricFontSizeChanged,
    this.desktopLyricFontWeight = 700,
    this.onDesktopLyricFontWeightChanged,
    this.desktopLyricTwoLines = false,
    this.onDesktopLyricTwoLinesChanged,
    this.desktopLyricTranslation = false,
    this.onDesktopLyricTranslationChanged,
    this.lyricBlur = true,
    this.onLyricBlurChanged,
    this.lyricSpring = true,
    this.onLyricSpringChanged,
    this.lyricSourceOrder = lyricSourceOrderDefault,
    this.onLyricSourceOrderChanged,
    this.outputDevice = -1,
    this.onOutputDeviceChanged,
    this.replayGain = false,
    this.onReplayGainChanged,
    this.replayGainReference = replayGainDefaultReference,
    this.onReplayGainReferenceChanged,
    this.replayGainTruePeak = false,
    this.onReplayGainTruePeakChanged,
    this.crossfadeEnabled = false,
    this.crossfadeSeconds = 2,
    this.onCrossfadeEnabledChanged,
    this.onCrossfadeChanged,
    this.volumeFade = true,
    this.onVolumeFadeChanged,
    this.onShowShortcuts,
    this.shortcuts = kDefaultShortcuts,
    this.flowBackground = true,
    this.onFlowBackgroundChanged,
    this.onInterfaceFontChanged,
    this.circularCovers = false,
    this.onCircularCoversChanged,
    this.autoUpdateCheck = false,
    this.onAutoUpdateCheckChanged,
    this.updateCheckPeriod = UpdateCheckPeriod.daily,
    this.onUpdateCheckPeriodChanged,
    this.checkingUpdate = false,
    this.updateStatus,
    this.updateAvailable = false,
    this.onCheckUpdate,
    this.bottomPadding = 16,
    this.query = '',
    this.matcher,
    this.onClearSearch,
  });

  /// 是否请求 WASAPI 独占输出（用户偏好）
  final bool exclusive;

  /// 引擎当前是否真的在独占（设备不支持时会是 false）
  final bool exclusiveActive;

  /// 正在切换输出，期间禁用开关
  final bool switchingOutput;

  /// 切换独占开关；为空表示当前不可操作
  final ValueChanged<bool>? onExclusiveChanged;

  /// 关闭窗口时是否留在托盘（默认开启）
  final bool closeToTray;

  /// 切换「关闭到托盘」；为空表示当前不可操作（测试或未注入 AppLifecycle）
  final ValueChanged<bool>? onCloseToTrayChanged;

  /// 均衡器开关与各段增益（dB）
  final bool eqEnabled;
  final List<double> eqGains;

  /// 当前套用的预设名；null 表示手动调的自定义曲线
  final String? eqPresetName;

  /// 用户自存的预设（内置 5 套不在此列）
  final List<EqualizerPreset> eqCustomPresets;

  /// 均衡器变化：`(enabled, gains, presetName)`；为空表示当前不可操作
  final void Function(bool enabled, List<double> gains, String? presetName)?
  onEqualizerChanged;

  /// 自存预设变化
  final ValueChanged<List<EqualizerPreset>>? onEqPresetsChanged;

  /// 可选的输出设备；第一项由设置页自己补「系统默认」
  final List<rust.PlayerDevice> devices;

  /// 当前选中的输出设备索引（`-1` = 系统默认）
  final int outputDevice;

  /// 切换输出设备；为空表示当前不可操作
  final ValueChanged<int>? onOutputDeviceChanged;

  /// 是否按标签的 ReplayGain 统一响度
  final bool replayGain;

  /// 歌词字体族名；空串 = 跟随界面字体。只作用于歌词正文，不动界面字体
  final String lyricFont;

  /// 换歌词字体；为空表示不可操作
  final ValueChanged<String>? onLyricFontChanged;

  /// 主界面歌词字号（18–34）与字重（100–900）
  final int lyricFontSize;
  final ValueChanged<int>? onLyricFontSizeChanged;
  final int lyricFontWeight;
  final ValueChanged<int>? onLyricFontWeightChanged;

  /// 桌面歌词字号（16–56）与字重（100–900）
  final int desktopLyricFontSize;
  final ValueChanged<int>? onDesktopLyricFontSizeChanged;
  final int desktopLyricFontWeight;
  final ValueChanged<int>? onDesktopLyricFontWeightChanged;

  /// 桌面歌词是否分两行（第二行放下一句 / 译文）
  final bool desktopLyricTwoLines;

  /// 切换桌面歌词双行；为空表示不可操作
  final ValueChanged<bool>? onDesktopLyricTwoLinesChanged;

  /// 桌面歌词第二行是否放译文（关着时放下一句）；只在双行打开时可用
  final bool desktopLyricTranslation;

  /// 切换桌面歌词译文；为空表示不可操作
  final ValueChanged<bool>? onDesktopLyricTranslationChanged;

  /// 歌词远处的行是否糊开（默认开）；关掉只剩透明度层次
  final bool lyricBlur;

  /// 切换歌词模糊；为空表示不可操作
  final ValueChanged<bool>? onLyricBlurChanged;

  /// 换行时整列是否弹簧地跟到新行（默认开）；关掉直接切到新行
  final bool lyricSpring;

  /// 切换歌词弹性滚动；为空表示不可操作
  final ValueChanged<bool>? onLyricSpringChanged;

  /// 歌词来源优先级：排在前面的先用（默认旁载优先）
  final List<LyricSource> lyricSourceOrder;

  /// 拖完顺序回调；为空表示不可操作
  final ValueChanged<List<LyricSource>>? onLyricSourceOrderChanged;

  /// 界面字体换过之后的通知（值本身在 [ThemeController] 里）：曲库页据此把
  /// 新字体重推给桌面歌词窗口，歌词选「跟随界面字体」时那边才跟着变
  final VoidCallback? onInterfaceFontChanged;

  /// 切换 ReplayGain；为空表示当前不可操作
  final ValueChanged<bool>? onReplayGainChanged;

  /// ReplayGain 的参考响度（LUFS）：-23 / -18 / -14
  final double replayGainReference;

  /// 改参考响度；为空表示当前不可操作
  final ValueChanged<double>? onReplayGainReferenceChanged;

  /// ReplayGain 的峰值类型：false = 采样峰值，true = 真峰值
  final bool replayGainTruePeak;

  /// 改峰值类型；为空表示当前不可操作
  final ValueChanged<bool>? onReplayGainTruePeakChanged;

  /// 换曲淡入淡出是否开启（时长为 0 即关闭）
  final bool crossfadeEnabled;

  /// 淡变时长（秒）；关闭时带的是上次的时长，仅供下拉显示
  final double crossfadeSeconds;

  /// 开关淡变；为空表示当前不可操作
  final ValueChanged<bool>? onCrossfadeEnabledChanged;

  /// 调整淡变时长；为空表示当前不可操作
  final ValueChanged<double>? onCrossfadeChanged;

  /// 音量过渡：暂停 / 停止淡出，起播与定位后淡入
  final bool volumeFade;

  /// 切换音量过渡；为空表示当前不可操作
  final ValueChanged<bool>? onVolumeFadeChanged;

  /// 打开「快捷键一览」；不传时这一行禁用（测试 / 精简场景）
  final VoidCallback? onShowShortcuts;

  /// 当前键位表：仅用于一览展示，实际绑定由 `LibraryPage.shortcuts` 决定
  final List<ShortcutBinding> shortcuts;

  /// 正在播放页是否启用封面流光背景
  final bool flowBackground;
  final ValueChanged<bool>? onFlowBackgroundChanged;

  /// 封面是否显示成圆形
  final bool circularCovers;
  final ValueChanged<bool>? onCircularCoversChanged;

  /// 启动时是否自动检查新版本
  final bool autoUpdateCheck;
  final ValueChanged<bool>? onAutoUpdateCheckChanged;

  /// 自动检查的频率（每次启动 / 每天 / 每周 / 每月）
  final UpdateCheckPeriod updateCheckPeriod;
  final ValueChanged<UpdateCheckPeriod>? onUpdateCheckPeriodChanged;

  /// 正在检查更新（按钮转圈并禁用）
  final bool checkingUpdate;

  /// 上一次手动检查的结果短句；为空时显示当前版本
  final String? updateStatus;

  /// 已经确认有新版本可用：在「检查更新」行的图标上挂一枚「新」徽标，
  /// 用户不必滚到这行才知道该点哪儿
  final bool updateAvailable;

  /// 手动检查更新；为空表示不可操作（测试或未注入）
  final VoidCallback? onCheckUpdate;

  /// 列表底部留白。设置页被底部播放岛压住时由外部传入岛占用的高度，
  /// 否则最后一栏（关于）会滚不进可视区。
  final double bottomPadding;

  /// 常驻搜索框的关键词：非空时只留命中的设置行
  final String query;

  /// 自定义匹配（曲库页传拼音匹配进来）；为空时按大小写无关的子串判断
  final bool Function(String text, String query)? matcher;

  /// 清空搜索；为空表示不提供「清除搜索」入口
  final VoidCallback? onClearSearch;

  @override
  Widget build(BuildContext context) {
    final String query = this.query.trim();
    final List<Widget> children = _sectionOf(_sections(context), query);

    if (children.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: '没有匹配的设置项',
        message: '试试「主题」「输出设备」「均衡器」这类词，或清除搜索看全部设置。',
        action: onClearSearch == null
            ? null
            : TextButton(onPressed: onClearSearch, child: const Text('清除搜索')),
      );
    }

    return SmoothScroll(
      builder: (BuildContext context, ScrollController controller) => ListView(
        controller: controller,
        // 右侧不留滚动条槽：桌面滚动条本来就浮在视口右缘，留空只会让整页
        // 左边 16、右边 28，看着偏。让它压在卡片边上就行
        padding: EdgeInsets.only(top: Spacing.xxs, bottom: bottomPadding),
        children: children,
      ),
    );
  }

  /// 一组设置 = 分区标题 + 卡片；整组都没命中就一起收起来
  List<Widget> _sectionOf(List<(String, List<Widget>)> sections, String query) {
    final List<Widget> children = <Widget>[];
    for (final (String label, List<Widget> rows) in sections) {
      final List<Widget> kept = _filterRows(rows, query);
      if (kept.isEmpty) {
        continue;
      }
      children.add(SettingsSectionLabel(label));
      children.add(SettingsCard(children: kept));
    }
    return children;
  }

  /// 五个分区：常规 / 外观 / 歌词 / 桌面歌词 / 关于
  List<(String, List<Widget>)> _sections(BuildContext context) {
    return <(String, List<Widget>)>[
      (
        '常规',
        <Widget>[
          ..._outputRows(),
          ..._transitionRows(),
          ..._loudnessRows(context),
          ..._systemRows(),
        ],
      ),
      ('外观', <Widget>[..._themeRows(), ..._interfaceRows()]),
      ('歌词', _lyricRows()),
      ('桌面歌词', _desktopLyricRows()),
      ('关于', _aboutRows(context)),
    ];
  }

  /// 常规 · 输出
  List<Widget> _outputRows() {
    return <Widget>[
      _ChoiceRow<int>(
        icon: Icons.speaker_outlined,
        title: '输出设备',
        subtitle: exclusiveActive ? '独占时固定用系统默认' : '切换后曲目会重新打开',
        value: outputDevice,
        choices: <(int, String)>[
          (-1, '系统默认'),
          for (final rust.PlayerDevice device in devices)
            (device.index, device.name),
        ],
        onChanged: onOutputDeviceChanged,
        choiceKey: const ValueKey<String>('settings-output-device'),
      ),
      _SwitchRow(
        icon: Icons.surround_sound,
        title: '独占输出（WASAPI）',
        switchKey: const ValueKey<String>('settings-exclusive-switch'),
        subtitle: exclusive
            ? (exclusiveActive ? '正在独占' : '不支持或被占用，仍走共享')
            : '独占设备，绕过系统混音',
        value: exclusive,
        busy: switchingOutput,
        onChanged: onExclusiveChanged,
      ),
    ];
  }

  /// 常规 · 切歌与过渡
  List<Widget> _transitionRows() {
    return <Widget>[
      _SwitchRow(
        icon: Icons.compare_arrows,
        title: '换曲淡入淡出',
        switchKey: const ValueKey<String>('settings-crossfade-switch'),
        subtitle: exclusiveActive ? '只做新曲淡入' : '新旧曲重叠',
        value: crossfadeEnabled,
        onChanged: onCrossfadeEnabledChanged,
      ),
      _SliderRow(
        icon: Icons.timer_outlined,
        title: '淡变时长',
        subtitle: crossfadeEnabled ? null : '打开开关后生效',
        value: crossfadeSeconds,
        min: 0.2,
        max: 8,
        unit: ' 秒',
        step: 0.1,
        onChanged: crossfadeEnabled ? onCrossfadeChanged : null,
        sliderKey: const ValueKey<String>('settings-crossfade'),
      ),
      _SwitchRow(
        icon: Icons.volume_down_outlined,
        title: '音量过渡',
        switchKey: const ValueKey<String>('settings-volume-fade-switch'),
        subtitle: '起播淡入，暂停淡出',
        value: volumeFade,
        onChanged: onVolumeFadeChanged,
      ),
    ];
  }

  /// 常规 · 响度与均衡
  List<Widget> _loudnessRows(BuildContext context) {
    return <Widget>[
      _SwitchRow(
        icon: Icons.balance,
        title: 'ReplayGain 响度归一',
        switchKey: const ValueKey<String>('settings-replay-gain-switch'),
        subtitle: '统一各曲响度',
        value: replayGain,
        onChanged: onReplayGainChanged,
      ),
      _ChoiceRow<double>(
        icon: Icons.equalizer_outlined,
        title: '回放增益参考响度',
        subtitle: replayGain ? '目标电平，越小越保守' : '打开上方开关后生效',
        value: replayGainReference,
        choices: <(double, String)>[
          for (final double lufs in replayGainReferences)
            (lufs, '${lufs.toInt()} LUFS'),
        ],
        onChanged: replayGain ? onReplayGainReferenceChanged : null,
        choiceKey: const ValueKey<String>('settings-replay-gain-reference'),
      ),
      _ChoiceRow<bool>(
        icon: Icons.waves,
        title: '回放增益峰值类型',
        subtitle: replayGain ? '峰值限幅用哪种峰值；标签只写增益' : '打开上方开关后生效',
        value: replayGainTruePeak,
        choices: const <(bool, String)>[(false, '采样峰值'), (true, '真实峰值')],
        onChanged: replayGain ? onReplayGainTruePeakChanged : null,
        choiceKey: const ValueKey<String>('settings-replay-gain-peak'),
      ),
      SettingsActionRow(
        icon: Icons.equalizer,
        title: '均衡器',
        subtitle: eqEnabled
            ? '已开启 · ${eqPresetName ?? '自定义曲线'}'
            : '10 段均衡，可存多套',
        onTap: onEqualizerChanged == null
            ? null
            : () => _openEqualizer(context),
      ),
    ];
  }

  /// 常规 · 系统
  List<Widget> _systemRows() {
    return <Widget>[
      SettingsActionRow(
        icon: Icons.keyboard_outlined,
        title: '快捷键',
        subtitle: '点一行再按组合键改键',
        onTap: onShowShortcuts,
      ),
      _SwitchRow(
        icon: Icons.minimize,
        title: '关闭窗口时留在托盘',
        switchKey: const ValueKey<String>('settings-close-to-tray-switch'),
        subtitle: '点 × 只隐藏窗口',
        value: closeToTray,
        onChanged: onCloseToTrayChanged,
      ),
    ];
  }

  /// 外观 · 主题
  List<Widget> _themeRows() {
    return <Widget>[
      const _ThemeRow(),
      const _DynamicThemeRow(),
      const _AccentColorRow(),
    ];
  }

  /// 外观 · 界面
  List<Widget> _interfaceRows() {
    return <Widget>[
      _InterfaceFontRow(onChanged: onInterfaceFontChanged),
      // 两行字体挨着：界面字体与歌词字体是一对，分开放会让人来回找
      _LyricFontRow(value: lyricFont, onChanged: onLyricFontChanged),
      _SwitchRow(
        icon: Icons.auto_awesome,
        title: '动态流光背景',
        switchKey: const ValueKey<String>('settings-flow-background-switch'),
        subtitle: '随封面颜色缓慢流动',
        value: flowBackground,
        onChanged: onFlowBackgroundChanged,
      ),
      _SwitchRow(
        icon: Icons.circle_outlined,
        title: '圆形封面',
        switchKey: const ValueKey<String>('settings-circular-cover-switch'),
        subtitle: '播放岛与正在播放页用正圆',
        value: circularCovers,
        onChanged: onCircularCoversChanged,
      ),
    ];
  }

  /// 歌词：来源、模糊与滚动效果
  List<Widget> _lyricRows() {
    return <Widget>[
      _SliderRow(
        icon: Icons.format_size,
        title: '字号',
        sliderKey: const ValueKey<String>('settings-lyric-font-size'),
        value: lyricFontSize.toDouble(),
        min: PrefsSessionStore.lyricFontSizeMin.toDouble(),
        max: PrefsSessionStore.lyricFontSizeMax.toDouble(),
        step: 1,
        unit: ' px',
        subtitle: '当前唱到的那句再大 6 px',
        onChanged: onLyricFontSizeChanged == null
            ? null
            : (double value) => onLyricFontSizeChanged!(value.round()),
      ),
      _SliderRow(
        icon: Icons.format_bold,
        title: '字重',
        sliderKey: const ValueKey<String>('settings-lyric-font-weight'),
        value: lyricFontWeight.toDouble(),
        min: PrefsSessionStore.lyricFontWeightMin.toDouble(),
        max: PrefsSessionStore.lyricFontWeightMax.toDouble(),
        step: 100,
        subtitle: '当前唱到的那句再重一档',
        onChanged: onLyricFontWeightChanged == null
            ? null
            : (double value) => onLyricFontWeightChanged!(value.round()),
      ),
      _LyricSourceOrderRow(
        order: lyricSourceOrder,
        onChanged: onLyricSourceOrderChanged,
      ),
      _SwitchRow(
        icon: Icons.blur_on_rounded,
        title: '歌词模糊',
        switchKey: const ValueKey<String>('settings-lyric-blur-switch'),
        subtitle: '远处的行按距离糊开；关掉只按距离变淡',
        value: lyricBlur,
        onChanged: onLyricBlurChanged,
      ),
      _SwitchRow(
        icon: Icons.waves_rounded,
        title: '歌词弹性滚动',
        switchKey: const ValueKey<String>('settings-lyric-spring-switch'),
        subtitle: '唱到下一句时整列弹簧地跟过去；关掉直接切到新行',
        value: lyricSpring,
        onChanged: onLyricSpringChanged,
      ),
    ];
  }

  /// 桌面歌词：字号、字重、几行、第二行放什么
  List<Widget> _desktopLyricRows() {
    return <Widget>[
      _SliderRow(
        icon: Icons.format_size,
        title: '字号',
        sliderKey: const ValueKey<String>('settings-desktop-lyric-font-size'),
        value: desktopLyricFontSize.toDouble(),
        min: PrefsSessionStore.desktopLyricFontSizeMin.toDouble(),
        max: PrefsSessionStore.desktopLyricFontSizeMax.toDouble(),
        step: PrefsSessionStore.desktopLyricFontSizeStep.toDouble(),
        unit: ' px',
        subtitle: '窗口上的 A- / A+ 与这里同一份设置',
        onChanged: onDesktopLyricFontSizeChanged == null
            ? null
            : (double value) => onDesktopLyricFontSizeChanged!(value.round()),
      ),
      _SliderRow(
        icon: Icons.format_bold,
        title: '字重',
        sliderKey: const ValueKey<String>('settings-desktop-lyric-font-weight'),
        value: desktopLyricFontWeight.toDouble(),
        min: PrefsSessionStore.lyricFontWeightMin.toDouble(),
        max: PrefsSessionStore.lyricFontWeightMax.toDouble(),
        step: 100,
        subtitle: '窗口只有常规 / 粗体两档，600 及以上取粗体',
        onChanged: onDesktopLyricFontWeightChanged == null
            ? null
            : (double value) => onDesktopLyricFontWeightChanged!(value.round()),
      ),
      _SwitchRow(
        icon: Icons.subject_rounded,
        title: '桌面歌词双行',
        switchKey: const ValueKey<String>('settings-desktop-lyric-two-lines'),
        subtitle: '主行下方再显示一行下一句；窗口会随之变高',
        value: desktopLyricTwoLines,
        onChanged: onDesktopLyricTwoLinesChanged,
      ),
      _SwitchRow(
        icon: Icons.translate_rounded,
        title: '桌面歌词显示译文',
        switchKey: const ValueKey<String>('settings-desktop-lyric-translation'),
        subtitle: desktopLyricTwoLines
            ? '第二行放本句译文；这句没有译文时显示下一句'
            : '打开上方双行显示后生效',
        value: desktopLyricTranslation,
        onChanged: desktopLyricTwoLines
            ? onDesktopLyricTranslationChanged
            : null,
      ),
    ];
  }

  /// 关于：版本与更新
  List<Widget> _aboutRows(BuildContext context) {
    return <Widget>[
      SettingsInfoRow(
        icon: Icons.info_outline,
        title: 'Lamp Player',
        subtitle: 'Flutter + Rust + BASS',
        value: appVersion,
        onTap: () => unawaited(showAppAboutDialog(context)),
      ),
      SettingsActionRow(
        icon: Icons.system_update_alt,
        title: '检查更新',
        // 发现新版本时图标上挂一枚圆点：副标题被行高限制，长版本号未必看得见
        badge: updateAvailable,
        subtitle: checkingUpdate
            ? '正在检查…'
            : (updateStatus ?? '当前 v$appVersion'),
        trailing: checkingUpdate
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
        onTap: checkingUpdate ? null : onCheckUpdate,
      ),
      _SwitchRow(
        icon: Icons.update,
        title: '自动检查更新',
        switchKey: const ValueKey<String>('settings-auto-update-switch'),
        subtitle: '启动时按下面的频率检查，发现新版本才提示',
        value: autoUpdateCheck,
        onChanged: onAutoUpdateCheckChanged,
      ),
      _ChoiceRow<UpdateCheckPeriod>(
        icon: Icons.schedule,
        title: '自动检查频率',
        subtitle: autoUpdateCheck ? null : '打开上方开关后生效',
        value: updateCheckPeriod,
        choices: <(UpdateCheckPeriod, String)>[
          for (final UpdateCheckPeriod period in UpdateCheckPeriod.values)
            (period, period.label),
        ],
        onChanged: autoUpdateCheck ? onUpdateCheckPeriodChanged : null,
        choiceKey: const ValueKey<String>('settings-update-period'),
      ),
    ];
  }

  /// 搜索时只留命中的行；没命中的行（含状态类小组件）一起收起来
  List<Widget> _filterRows(List<Widget> rows, String query) {
    if (query.isEmpty) {
      return rows;
    }
    final List<Widget> kept = <Widget>[];
    for (final Widget row in rows) {
      if (row is! SettingsSearchable) {
        continue;
      }
      final SettingsSearchable searchable = row as SettingsSearchable;
      if (_hit(searchable.searchText, query)) {
        kept.add(row);
      }
    }
    return kept;
  }

  bool _hit(String text, String query) {
    final bool Function(String text, String query)? custom = matcher;
    if (custom != null) {
      return custom(text, query);
    }
    return text.toLowerCase().contains(query.toLowerCase());
  }

  /// 均衡器：与正在播放页同一个弹窗（以前这里是 push 一整页，风格不统一）
  Future<void> _openEqualizer(BuildContext context) {
    return showEqualizerDialog(
      context,
      enabled: eqEnabled,
      gains: eqGains,
      presetName: eqPresetName,
      customPresets: eqCustomPresets,
      onChanged: onEqualizerChanged,
      onCustomPresetsChanged: onEqPresetsChanged,
    );
  }
}

/// 一行「标题 + 下拉选择」，用于输出设备、淡变时长这类多选一设置。
class _ChoiceRow<T> extends StatefulWidget implements SettingsSearchable {
  const _ChoiceRow({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.choices,
    required this.onChanged,
    this.choiceKey,
    this.itemStyle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final T value;
  final List<(T, String)> choices;
  final ValueChanged<T>? onChanged;
  final Key? choiceKey;

  /// 给每个选项单独指定文字样式。字体选择器用它把选项本身画成对应字体：
  /// 菜单里光看「细体 / 粗体」几个字，是分不出差别的。
  final TextStyle? Function(T value)? itemStyle;

  @override
  String get searchText => '$title ${subtitle ?? ''}';

  @override
  State<_ChoiceRow<T>> createState() => _ChoiceRowState<T>();
}

class _ChoiceRowState<T> extends State<_ChoiceRow<T>> {
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    // 当前值可能已经不在列表里（设备被拔掉）：退到第一项，别让 Dropdown 断言失败
    final bool known = widget.choices.any(
      ((T, String) item) => item.$1 == widget.value,
    );
    final T current = known ? widget.value : widget.choices.first.$1;

    // 与 _SwitchRow / _InfoRow 保持同一套版式：40×40 圆形底 + 16 间距，
    // 否则这一行的图标既不圆、左边缘也对不齐旁边的行。
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.xs,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              shape: BoxShape.circle,
            ),
            child: Icon(widget.icon, size: 20, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(widget.title, style: theme.textTheme.bodyLarge),
                if (widget.subtitle != null) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    widget.subtitle!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          // 设备名可能很长（"扬声器 (Realtek High Definition Audio)"）：
          // 限宽 + 省略号让它在胶囊里截断，而不是把这一行撑破
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220),
            // 取值从下拉框换成「胶囊 + 菜单」：胶囊本身就是一个按钮，
            // 点开是同一套 MenuItemButton，当前项右端打勾
            child: MenuAnchor(
              // 胶囊在行右端：菜单从胶囊左缘往右展开（跨轴宽度天然接近胶囊宽），
              // 右缘就落在胶囊右缘附近；若按 bottomEnd 贴胶囊右下角右开，
              // 面板宽于胶囊必然溢出、被推去顶窗口右边
              style: const MenuStyle(
                alignment: AlignmentDirectional.bottomStart,
              ),
              alignmentOffset: const Offset(0, Spacing.xxs),
              menuChildren: <Widget>[
                for (final (T value, String label) item in widget.choices)
                  MenuItemButton(
                    trailingIcon: item.$1 == current
                        ? Icon(Icons.check, size: 18, color: scheme.primary)
                        : null,
                    onPressed: widget.onChanged == null
                        ? null
                        : () => widget.onChanged!(item.$1),
                    child: Text(
                      item.$2,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style:
                          (widget.itemStyle?.call(item.$1) ??
                                  theme.textTheme.bodyMedium)
                              ?.copyWith(
                                color: item.$1 == current
                                    ? scheme.primary
                                    : null,
                              ),
                    ),
                  ),
              ],
              builder:
                  (
                    BuildContext context,
                    MenuController controller,
                    Widget? child,
                  ) => Material(
                    // 弹窗底本身就是 surfaceContainerHigh，胶囊要用高一档 + 描边，
                    // 否则和底同色看不见轮廓（和同弹窗里的未选中色卡同一套）
                    color: scheme.surfaceContainerHighest,
                    shape: StadiumBorder(
                      side: BorderSide(color: scheme.outlineVariant),
                    ),
                    clipBehavior: Clip.antiAlias,
                    // 选择框自带一层底：与左侧图标同色，文字才不会看着浮在卡片上
                    child: InkWell(
                      key: widget.choiceKey,
                      onTap: widget.onChanged == null
                          ? null
                          : () => controller.isOpen
                                ? controller.close()
                                : controller.open(),
                      child: Padding(
                        // 上下各 8：胶囊和左侧 40 的图标圈差不多高
                        padding: const EdgeInsets.fromLTRB(
                          Spacing.md,
                          Spacing.xs,
                          Spacing.sm,
                          Spacing.xs,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                widget.choices
                                    .firstWhere(
                                      ((T, String) item) => item.$1 == current,
                                    )
                                    .$2,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                // 字体行用它自己的字体显示当前值，选前就能看出差别
                                style:
                                    (widget.itemStyle?.call(current) ??
                                            theme.textTheme.bodyMedium)
                                        ?.copyWith(
                                          color: widget.onChanged == null
                                              ? scheme.onSurface.withValues(
                                                  alpha: 0.38,
                                                )
                                              : scheme.onSurface,
                                        ),
                              ),
                            ),
                            const SizedBox(width: Spacing.xxs),
                            Icon(
                              Icons.arrow_drop_down,
                              size: 20,
                              color: widget.onChanged == null
                                  ? scheme.onSurfaceVariant.withValues(
                                      alpha: 0.38,
                                    )
                                  : scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一行「标题 + − 滑块 + + 值」：用于淡变时长、字号、字重这类按格取值。
///
/// 滑块不画刻度点、两侧各一颗 − / +，松手吸附到格点（见 [step]）：量程里格子
/// 一多，刻度点连成一排碎点，反而看不出当前值在哪儿。
///
/// 拖动只改本地预览、松手才回调：若每次 onChanged 都写会话并下发引擎，
/// 整页会跟着重建，手感发涩（与取色弹窗里的滑杆同一套做法）。
class _SliderRow extends StatefulWidget implements SettingsSearchable {
  const _SliderRow({
    required this.icon,
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.subtitle,
    this.unit = '',
    this.sliderKey,
    this.step = 1,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final double value;
  final double min;
  final double max;
  final String unit;
  final ValueChanged<double>? onChanged;
  final Key? sliderKey;

  /// 步进值：滑块两侧各一颗 − / + 一次走一格，拖动松手也吸附到格点上。
  ///
  /// 滑块本身**不画刻度点**：字号、字重这类量程有十几格，画出来就是一排碎点，
  /// 反而看不清当前值；步进靠拖动吸附 + 两侧按钮，跟参考项目一样。
  final double step;

  @override
  String get searchText => '$title ${subtitle ?? ''}';

  @override
  State<_SliderRow> createState() => _SliderRowState();
}

class _SliderRowState extends State<_SliderRow> {
  late final ValueNotifier<double> _preview = ValueNotifier<double>(
    widget.value,
  );

  @override
  void didUpdateWidget(covariant _SliderRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 外部改了值（会话恢复、开关切换）时跟上，拖动中不打断
    if (widget.value != oldWidget.value) {
      _preview.value = widget.value;
    }
  }

  @override
  void dispose() {
    _preview.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool enabled = widget.onChanged != null;

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.xs,
        vertical: Spacing.xs,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHigh,
              shape: BoxShape.circle,
            ),
            child: Icon(widget.icon, size: 20, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(widget.title, style: theme.textTheme.bodyLarge),
                if (widget.subtitle != null) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    widget.subtitle!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          _stepButton(Icons.remove, -1),
          const SizedBox(width: 2),
          SizedBox(
            width: 160,
            child: ValueListenableBuilder<double>(
              valueListenable: _preview,
              builder: (BuildContext context, double value, Widget? child) =>
                  // 语义边界，见 slider_semantics_scope.dart（缺了会在 Windows 上
                  // 冻结无障碍树，之后任意 pop 崩在引擎里）
                  SliderSemanticsScope(
                    child: Slider(
                      key: widget.sliderKey,
                      value: value.clamp(widget.min, widget.max),
                      min: widget.min,
                      max: widget.max,
                      label: _format(value),
                      onChanged: enabled ? _onDrag : null,
                      onChangeEnd: enabled ? _onRelease : null,
                    ),
                  ),
            ),
          ),
          const SizedBox(width: 2),
          _stepButton(Icons.add, 1),
          SizedBox(
            width: 48,
            child: ValueListenableBuilder<double>(
              valueListenable: _preview,
              builder: (BuildContext context, double value, Widget? child) =>
                  Text(
                    _format(value),
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodyMedium,
                  ),
            ),
          ),
        ],
      ),
    );
  }

  void _onDrag(double next) {
    _preview.value = next;
  }

  /// − / + 一格：直接提交，不必等拖动松手
  Widget _stepButton(IconData icon, int direction) {
    final bool enabled = widget.onChanged != null;
    return IconButton(
      onPressed: enabled ? () => _onStep(direction) : null,
      icon: Icon(icon, size: 18),
      visualDensity: VisualDensity.compact,
      tooltip: direction < 0 ? '减小' : '增大',
    );
  }

  void _onStep(int direction) {
    final double next = _snap(
      (_preview.value + direction * widget.step).clamp(widget.min, widget.max),
    );
    if (next == _preview.value) {
      return;
    }
    _preview.value = next;
    widget.onChanged!(next);
  }

  void _onRelease(double next) {
    // 松手吸附到格点（以 min 为基准）：预览先对齐，外部值再跟进，避免回跳两次
    final double snapped = _snap(next);
    _preview.value = snapped;
    widget.onChanged!(snapped);
  }

  /// 步长小于 1 时显示小数（淡变时长 0.1 秒一格）；整数格点不拖个「.0」尾巴
  String _format(double value) {
    final int decimals = _decimals;
    final String text = (decimals > 0 && value == value.roundToDouble())
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(decimals);
    return '$text${widget.unit}';
  }

  int get _decimals {
    final double step = widget.step;
    if (step >= 1) {
      return 0;
    }
    return step >= 0.1 ? 1 : 2;
  }

  /// 吸附到 step 的整数倍（以 0 为基准：桌面歌词字号是 16 起、步 3，默认 27
  /// 就落在 27 上；按 min 对齐会把它挤到 28 / 25），再夹回量程
  double _snap(double raw) {
    final double step = widget.step;
    final double snapped = ((raw / step).roundToDouble() * step).clamp(
      widget.min,
      widget.max,
    );
    // 0.1 这类步长转二进制会带出 1.9000000000000001，按显示精度收一次
    return _decimals == 0
        ? snapped.roundToDouble()
        : double.parse(snapped.toStringAsFixed(_decimals));
  }
}

/// 可点击的操作行，样式与只读信息行保持一致。
/// 带开关的设置行
class _SwitchRow extends StatelessWidget implements SettingsSearchable {
  const _SwitchRow({
    this.icon,
    this.iconBuilder,
    required this.title,
    this.subtitle,
    required this.value,
    this.busy = false,
    this.onChanged,
    this.switchKey,
  });

  /// 内置字形；与 [iconBuilder] 二选一
  final IconData? icon;

  /// 自绘图标：内置集里没有的字形走这条，颜色由行自己给
  final Widget Function(Color color)? iconBuilder;

  final String title;
  final String? subtitle;
  final bool value;
  final bool busy;
  final ValueChanged<bool>? onChanged;

  /// 给 Switch 本身挂 key：设置页里不止一个开关，测试按 key 定位
  final Key? switchKey;

  @override
  String get searchText => '$title ${subtitle ?? ''}';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return InkWell(
      borderRadius: BorderRadius.circular(Radii.lg),
      hoverColor: scheme.surfaceContainerHigh,
      onTap: onChanged == null || busy ? null : () => onChanged!(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.xs,
          vertical: Spacing.xs,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                shape: BoxShape.circle,
              ),
              child:
                  iconBuilder?.call(scheme.onSurfaceVariant) ??
                  Icon(icon, size: 20, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(width: Spacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(title, style: theme.textTheme.bodyLarge),
                  if (subtitle != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: Spacing.sm),
            if (busy)
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Switch(key: switchKey, value: value, onChanged: onChanged),
          ],
        ),
      ),
    );
  }
}

/// 主题选择行：有 [ThemeScope] 时可点击切换，没有时退化为只读展示。
///
/// 不带小标题：卡片里只有这一行是「整组选择」，加个「主题」反而多一层缩进；
/// 搜索仍能通过 [searchText] 命中「主题」。
///
/// 用 MD3 原生 `SegmentedButton`。之前手拼过一版（Container 描边 + 每段
/// ColoredBox），问题是选中底色画在描边之上，会把选中段自己的外框和分隔线
/// 盖掉，看起来像浮在控件上的一块灰块；原生组件由 ButtonStyle 统一处理
/// 描边、分隔线与选中填充的层叠，也自带 MD3 的勾选图标与状态色。
class _ThemeRow extends StatelessWidget implements SettingsSearchable {
  const _ThemeRow();

  /// 三段顺序固定：跟随系统 / 浅色 / 深色
  static const List<ButtonSegment<ThemeMode>> _segments =
      <ButtonSegment<ThemeMode>>[
        ButtonSegment<ThemeMode>(value: ThemeMode.system, label: Text('跟随系统')),
        ButtonSegment<ThemeMode>(value: ThemeMode.light, label: Text('浅色')),
        ButtonSegment<ThemeMode>(value: ThemeMode.dark, label: Text('深色')),
      ];

  @override
  String get searchText => '主题 浅色 深色 跟随系统 外观 深色模式';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ThemeController? controller = ThemeScope.maybeOf(context);
    final ThemeMode mode = controller?.mode ?? ThemeMode.system;

    return Padding(
      // 横向与行的图标列对齐（卡片内边距 8 + 这里 8 = 32，和图标左边缘同一条线）；
      // 纵向上下各 10，取掉小标题后条带不会贴到卡片顶部的圆弧上
      padding: const EdgeInsets.fromLTRB(
        Spacing.xs,
        Spacing.sm,
        Spacing.xs,
        Spacing.sm,
      ),
      child: SegmentedButton<ThemeMode>(
        key: const ValueKey<String>('theme-segments'),
        segments: _segments,
        selected: <ThemeMode>{mode},
        // 没有控制器时整组禁用（MD3 会自动降成禁用态配色）
        onSelectionChanged: controller == null
            ? null
            : (Set<ThemeMode> picked) =>
                  unawaited(controller.setMode(picked.first)),
        // 非 null 时按可用宽度展开：三段自动等分，默认是挤在内容宽度里
        expandedInsets: EdgeInsets.zero,
        style: SegmentedButton.styleFrom(
          // 默认最小高度 40，比这一列其它行矮一截
          minimumSize: const Size(0, 48),
          // 圆角取高度的一半：MD3 的分段按钮本来就是胶囊形，用 16 的方角
          // 塞在圆角 32 的卡片里会显得像被切过
          shape: const StadiumBorder(),
          textStyle: theme.textTheme.bodyMedium,
        ),
      ),
    );
  }
}

/// 「界面字体」：整棵界面用的字体族，默认是主题里写死的微软雅黑 Light。
///
/// 与「歌词字体」是两件事：这一项改的是全局主题字体（歌词选「跟随界面字体」
/// 时也跟着变），歌词那一项只覆盖歌词。
class _InterfaceFontRow extends StatelessWidget implements SettingsSearchable {
  const _InterfaceFontRow({this.onChanged});

  /// 字体换过之后的通知（值本身存在 [ThemeController] 里）
  final VoidCallback? onChanged;

  @override
  String get searchText => '界面字体 字体 外观 中文';

  @override
  Widget build(BuildContext context) {
    final ThemeController? controller = ThemeScope.maybeOf(context);
    final String family = controller?.fontFamily ?? '';
    return FontSettingRow(
      icon: Icons.font_download_outlined,
      title: '界面字体',
      // 字体出处统一放「关于」弹窗，这一行只讲影响范围
      subtitle: '整个界面生效，歌词单独设置',
      value: family,
      defaultLabel: kDefaultInterfaceFontLabel,
      pillKey: const ValueKey<String>('settings-interface-font'),
      onChanged: controller == null
          ? null
          : (String picked) {
              // setFontFamily 先更新字段再 await 写盘，这里读到的已是新值
              unawaited(controller.setFontFamily(picked));
              onChanged?.call();
            },
    );
  }
}

/// 「歌词字体」：只覆盖歌词（主界面与桌面歌词），不跟随界面字体时生效。
class _LyricFontRow extends StatelessWidget implements SettingsSearchable {
  const _LyricFontRow({required this.value, this.onChanged});

  final String value;
  final ValueChanged<String>? onChanged;

  @override
  String get searchText => '歌词字体 字体 外观 桌面歌词 中文';

  @override
  Widget build(BuildContext context) {
    return FontSettingRow(
      icon: Icons.text_fields,
      title: '歌词字体',
      // 字体出处统一放「关于」弹窗，这一行只讲影响范围
      subtitle: '只影响歌词，界面字体不变',
      value: value,
      defaultLabel: kLyricFontChoices.first.$2,
      pillKey: const ValueKey<String>('settings-lyric-font'),
      onChanged: onChanged,
    );
  }
}

/// 「歌词来源优先级」：一首歌两处都有歌词时先用哪个，点开弹窗拖动排序。
class _LyricSourceOrderRow extends StatelessWidget
    implements SettingsSearchable {
  const _LyricSourceOrderRow({required this.order, this.onChanged});

  final List<LyricSource> order;
  final ValueChanged<List<LyricSource>>? onChanged;

  @override
  String get searchText => '歌词来源优先级 旁载 内嵌 LRC 标签 排序 外观';

  @override
  Widget build(BuildContext context) {
    final ValueChanged<List<LyricSource>>? changed = onChanged;
    final bool sidecarFirst =
        order.isEmpty || order.first == LyricSource.sidecar;
    return SettingsActionRow(
      icon: Icons.swap_vert_rounded,
      title: '歌词来源优先级',
      subtitle: sidecarFirst ? '先用同名旁载歌词，没有才用内嵌' : '先用内嵌标签，没有才用同名旁载',
      onTap: changed == null
          ? null
          : () => unawaited(
              showLyricSourceOrderDialog(
                context,
                order: order,
                onChanged: changed,
              ),
            ),
    );
  }
}

/// 「动态主题色」开关：强调色跟随正在播放的封面主色，优先于手动强调色。
///
/// 放在配色弹窗**外面**单独一行：它是个总开关，和「选哪个颜色」是两件事，
/// 塞进气泡卡格里既容易被当成一张色卡，也表达不出「优先级最高」。
class _DynamicThemeRow extends StatelessWidget implements SettingsSearchable {
  const _DynamicThemeRow();

  @override
  String get searchText => '动态主题色 跟随封面 强调色 外观';

  @override
  Widget build(BuildContext context) {
    final ThemeController? controller = ThemeScope.maybeOf(context);
    final bool on = controller?.followsCover ?? false;
    return _SwitchRow(
      // mdi:brush-variant：内置集没有这个形状，字形来自项目自带字体
      iconBuilder: (Color color) =>
          Icon(LampIcons.brushVariant, size: 20, color: color),
      title: '动态主题色',
      switchKey: const ValueKey<String>('settings-dynamic-theme-switch'),
      subtitle: on ? '已开启 · 优先于手动强调色' : '跟随当前播放封面的主色',
      value: on,
      onChanged: controller == null
          ? null
          : (bool value) => unawaited(controller.setFollowCover(value)),
    );
  }
}

class _AccentColorRow extends StatelessWidget implements SettingsSearchable {
  const _AccentColorRow();

  @override
  String get searchText => '强调色 配色 调色板 风格 高对比 外观';

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ThemeController? controller = ThemeScope.maybeOf(context);
    final Color? seed = controller?.seedColor;
    final Color effective = controller?.effectiveSeed ?? AppTheme.defaultSeed;

    final String subtitle;
    if (controller?.followsCover ?? false) {
      subtitle = '已由动态主题色接管';
    } else if (seed != null) {
      subtitle = '自定义颜色';
    } else if (controller?.systemAccent != null) {
      subtitle = '跟随系统强调色，随 Windows 个性化变化';
    } else {
      subtitle = '读取不到系统强调色，暂用默认';
    }

    return InkWell(
      borderRadius: BorderRadius.circular(Radii.lg),
      onTap: controller == null ? null : () => _pick(context, controller),
      hoverColor: scheme.surfaceContainerHigh,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.xs,
          vertical: Spacing.sm,
        ),
        child: Row(
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.palette_outlined,
                size: 20,
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: Spacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('强调色', style: theme.textTheme.bodyLarge),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: Spacing.sm),
            // 当前生效色的小圆点，一眼看出现在用的哪个色
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: effective,
                shape: BoxShape.circle,
                border: Border.all(color: scheme.outlineVariant, width: 1),
              ),
            ),
            if (controller != null)
              Icon(Icons.chevron_right, size: 20, color: scheme.outline),
          ],
        ),
      ),
    );
  }

  /// 配色选择弹窗：调色板风格下拉 + 四色调圆形色卡网格。
  ///
  /// 所有选择即时生效（写回 [ThemeController]），弹窗保持打开供继续预览，
  /// 点「完成」关闭。风格切换时色卡预览跟着变——预览与主题用同一个
  /// [AppTheme.schemeOf]，所见即所得。
  static void _pick(BuildContext context, ThemeController controller) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (BuildContext dialogContext) {
          // 读取 scope 注册依赖：控制器变化（选色 / 切风格）时弹窗内容跟着刷新
          final ThemeController current = ThemeScope.of(dialogContext);
          final ColorScheme scheme = Theme.of(dialogContext).colorScheme;
          return AlertDialog(
            titlePadding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.md,
              Spacing.sm,
              Spacing.xs,
            ),
            title: Row(
              children: <Widget>[
                const Expanded(child: Text('配色')),
                // 与输出设备 / 输出队列等弹窗一致：右上角给一个关闭按钮
                IconButton(
                  key: const ValueKey<String>('palette-close'),
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  icon: const Icon(Icons.close, size: 20),
                ),
              ],
            ),
            contentPadding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.sm,
              Spacing.lg,
              0,
            ),
            content: SizedBox(
              width: 480,
              child: SmoothSingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Text(
                          '调色板风格',
                          // 一律用弹窗自己的 context：`context` 是设置页里那一行的，
                          // 设置分区一旦因换主题（快照版本 +1）整体重建，那一行的
                          // Element 就没了，这里再查祖先会抛
                          // 「Looking up a deactivated widget's ancestor is unsafe」
                          style: Theme.of(dialogContext).textTheme.bodyMedium,
                        ),
                        const SizedBox(width: Spacing.sm),
                        Expanded(
                          // 外面是 `DropdownButton` 自己的焦点 / 悬停水波纹：
                          // `borderRadius` 同时管菜单圆角和按钮的 InkWell，半径
                          // 传到 20 之后，点开那一下的灰底会在文字后面糊成一块
                          // 圆角胶囊，下面还露着一截下划线，像阴影画坏了。
                          // 这里去掉下划线、把按钮收进同形胶囊里，让水波纹正好
                          // 铺满胶囊——既保留 DropdownButton，又是正常的选中态。
                          child: Material(
                            color: scheme.surfaceContainerHighest,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(Radii.sm),
                              side: BorderSide(color: scheme.outlineVariant),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: DropdownButtonHideUnderline(
                              child: DropdownButton<DynamicSchemeVariant>(
                                key: const ValueKey<String>('variant-dropdown'),
                                isExpanded: true,
                                value: current.schemeVariant,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: Spacing.md,
                                ),
                                iconSize: 20,
                                iconEnabledColor: scheme.onSurfaceVariant,
                                // 菜单画成曲目右键菜单那样（`popupMenuTheme`）：
                                // surfaceContainerHigh 底 + Radii.sm 圆角 + 同一档
                                // 抬升阴影。默认的 canvas 底 + 直角跟别的浮层不是一套
                                dropdownColor: scheme.surfaceContainerHigh,
                                borderRadius: BorderRadius.circular(Radii.sm),
                                elevation: 3,
                                items: <DropdownMenuItem<DynamicSchemeVariant>>[
                                  for (final (
                                        DynamicSchemeVariant variant,
                                        String label,
                                      )
                                      in AppTheme.variantOptions)
                                    DropdownMenuItem<DynamicSchemeVariant>(
                                      value: variant,
                                      child: Text(label),
                                    ),
                                ],
                                onChanged: (DynamicSchemeVariant? variant) {
                                  if (variant != null) {
                                    unawaited(
                                      current.setSchemeVariant(variant),
                                    );
                                  }
                                },
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: Spacing.md),
                        Text(
                          '高对比',
                          style: Theme.of(dialogContext).textTheme.bodyMedium,
                        ),
                        Switch(
                          key: const ValueKey<String>(
                            'variant-high-contrast-switch',
                          ),
                          value: current.highContrast,
                          onChanged: (bool value) =>
                              unawaited(current.setHighContrast(value)),
                        ),
                      ],
                    ),
                    const SizedBox(height: Spacing.xs),
                    _tipLabel('强调色 · 首格跟随系统'),
                    const SizedBox(height: Spacing.xs),
                    GridView.count(
                      crossAxisCount: 4,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: 8,
                      crossAxisSpacing: 8,
                      childAspectRatio: 1.0,
                      children: <Widget>[
                        _SeedCard(
                          key: const ValueKey<String>('seed-card-system'),
                          selected: current.seedColor == null,
                          onTap: () => unawaited(current.setSeedColor(null)),
                          cardIcon: current.systemAccent == null
                              ? Icons.auto_awesome_motion_outlined
                              : Icons.auto_awesome_outlined,
                        ),
                        _SeedCard(
                          key: const ValueKey<String>('seed-card-custom'),
                          selected: _isCustomSeed(current),
                          onTap: () => _pickCustomColor(dialogContext, current),
                          cardIcon: Icons.edit,
                          iconSize: 30,
                        ),
                        for (final Color color in AppTheme.presetSeeds)
                          _SeedCard(
                            key: ValueKey<String>(
                              'seed-card-${color.toARGB32()}',
                            ),
                            selected: current.seedColor == color,
                            onTap: () => unawaited(current.setSeedColor(color)),
                            preview: AppTheme.schemeOf(
                              color,
                              Brightness.light,
                              current.schemeVariant,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: Spacing.sm),
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('完成'),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 当前种子色是否不属于任何预设色（= 用户自己用色轮调的）
  static bool _isCustomSeed(ThemeController controller) {
    final Color? seed = controller.seedColor;
    return seed != null && !AppTheme.presetSeeds.contains(seed);
  }

  /// 自定义取色弹窗：色轮 + 明度条，改动即时生效。
  static void _pickCustomColor(
    BuildContext dialogContext,
    ThemeController controller,
  ) {
    unawaited(
      showDialog<void>(
        context: dialogContext,
        builder: (BuildContext inner) {
          // readOf：这个路由本身不需要跟着换主题重建，里面的控件各自挂在
          // Theme 上；少一条依赖就少一次「树在拆时被叫醒」的机会
          final ThemeController current = ThemeScope.readOf(inner)!;
          return AlertDialog(
            key: const ValueKey<String>('custom-seed-dialog'),
            titlePadding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.md,
              Spacing.sm,
              Spacing.xs,
            ),
            title: Row(
              children: <Widget>[
                const Expanded(child: Text('自定义颜色')),
                IconButton(
                  key: const ValueKey<String>('custom-seed-close'),
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(inner).pop(),
                  icon: const Icon(Icons.close, size: 20),
                ),
              ],
            ),
            contentPadding: const EdgeInsets.fromLTRB(
              Spacing.lg,
              Spacing.sm,
              Spacing.lg,
              Spacing.lg,
            ),
            content: SizedBox(
              width: 320,
              child: _CustomSeedPicker(controller: current),
            ),
          );
        },
      ),
    );
  }

  static Widget _tipLabel(String text) {
    return Builder(
      builder: (BuildContext context) => Text(
        text,
        style: Theme.of(context).textTheme.labelLarge
            ?.copyWith(color: Theme.of(context).colorScheme.primary),
      ),
    );
  }
}

/// 色卡：圆角方形容器 + 四色调圆形预览 + 选中角标（右上角对勾圆）。
///
/// 底色与边框不能省：M3 弹窗背景就是 `surfaceContainerHigh`，
/// 未选中卡再用同色就完全隐形了。
class _SeedCard extends StatelessWidget {
  const _SeedCard({
    super.key,
    required this.selected,
    required this.onTap,
    this.preview,
    this.cardIcon,
    this.iconSize = 22,
  });

  final bool selected;
  final VoidCallback onTap;

  /// 非 null 时按它画四象限预览；null 时画单个图标格（跟随系统 / 自定义）。
  final ColorScheme? preview;
  final IconData? cardIcon;

  /// 图标格的图标大小；笔形比星形视觉更细，需要放大一点才不显小
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final BorderRadius radius = BorderRadius.circular(Radii.md);
    // 底色交给 Material，边框留给 Container：否则 InkWell 的水波纹会被盖住。
    return Material(
      color: selected
          ? scheme.secondaryContainer
          : scheme.surfaceContainerHighest,
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: radius,
        hoverColor: scheme.onSurface.withValues(alpha: 0.08),
        child: Container(
          padding: const EdgeInsets.all(Spacing.sm),
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(color: scheme.outlineVariant),
          ),
          // 选中描边用 foregroundDecoration：它不参与布局，边框从 1px 变 2px
          // 时里面的圆形预览不会缩 2px（Container 会把 decoration.padding
          // 叠加进内边距，写在 decoration 里就会）
          foregroundDecoration: selected
              ? BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(color: scheme.primary, width: 2),
                )
              : null,
          child: AspectRatio(
            aspectRatio: 1,
            // 选中角标往外骑了 2px，Stack 默认按方形边界裁——圆形的勾会被
            // 削出一个直角。这里不裁，交给外面 Material 的圆角去收（角标整个
            // 落在圆角矩形里，实际不会被切）
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                Positioned.fill(
                  child: preview != null
                      ? _ToneQuad(
                          colors: <Color>[
                            preview!.primary,
                            preview!.inversePrimary,
                            preview!.primaryContainer,
                            preview!.secondary,
                          ],
                        )
                      : DecoratedBox(
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerLowest,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            cardIcon ?? Icons.auto_awesome_outlined,
                            size: iconSize,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                ),
                if (selected)
                  Positioned(
                    top: -2,
                    right: -2,
                    child: Container(
                      key: const ValueKey<String>('seed-card-check'),
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: scheme.secondaryContainer,
                          width: 2,
                        ),
                      ),
                      child: Icon(
                        Icons.check,
                        size: 10,
                        color: scheme.onPrimary,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 四象限圆形：直接画四个矩形再按圆形裁剪。
///
/// 不要改回 `ClipOval` + 嵌套 `Row`/`Column` 的写法——实测那组结构
/// 在实机上整批不渲染（布局尺寸正常但画不出来），CustomPaint 无此问题。
class _ToneQuad extends StatelessWidget {
  const _ToneQuad({required this.colors});

  /// 左上 / 右上 / 左下 / 右下
  final List<Color> colors;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(painter: _ToneQuadPainter(colors));
  }
}

class _ToneQuadPainter extends CustomPainter {
  _ToneQuadPainter(this.colors);

  final List<Color> colors;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = Offset.zero & size;
    canvas.clipPath(Path()..addOval(rect));
    final double halfW = size.width / 2;
    final double halfH = size.height / 2;
    final Paint paint = Paint();
    canvas.drawRect(Offset.zero & Size(halfW, halfH), paint..color = colors[0]);
    canvas.drawRect(
      Offset(halfW, 0) & Size(halfW, halfH),
      paint..color = colors[1],
    );
    canvas.drawRect(
      Offset(0, halfH) & Size(halfW, halfH),
      paint..color = colors[2],
    );
    canvas.drawRect(
      Offset(halfW, halfH) & Size(halfW, halfH),
      paint..color = colors[3],
    );
  }

  @override
  bool shouldRepaint(_ToneQuadPainter oldDelegate) =>
      oldDelegate.colors != colors;
}

/// 自定义种子色：二维色域方块（横向饱和度、纵向明度）+ 上方一条色相滑杆。
///
/// 拖动即时生效（和预设色卡一致），不设「应用」按钮——弹窗里所有选择
/// 都是所见即所得，多一步确认反而打断预览。
class _CustomSeedPicker extends StatefulWidget {
  const _CustomSeedPicker({required this.controller});

  final ThemeController controller;

  @override
  State<_CustomSeedPicker> createState() => _CustomSeedPickerState();
}

class _CustomSeedPickerState extends State<_CustomSeedPicker> {
  /// 色域方块的高度：宽度跟着弹窗内容走（320），横向拉满才好点准饱和度
  static const double _fieldHeight = 148;

  /// 拖动时只更新这个通知器：方块、色块、滑杆各自重绘，不重建子树
  /// 起点取 [ThemeController.pickerSeed]：动态主题色开着时界面按封面上色，
  /// 但这一档存的是手选色，取色板要显示它（关掉开关生效的就是这个）
  late final ValueNotifier<HSVColor> _hsv = ValueNotifier<HSVColor>(
    HSVColor.fromColor(widget.controller.pickerSeed),
  );

  final TextEditingController _hex = TextEditingController();
  final FocusNode _hexFocus = FocusNode();

  /// 自己刚推给控制器的颜色；用来区分「外部改了种子色」
  Color? _pushed;

  /// 本地有还没提交的预览（拖动中 / 输入未完成）：此时控制器手上是旧值
  bool _dirty = false;

  /// 十六进制输入是否合法（空着不算错）
  bool _hexValid = true;

  @override
  void initState() {
    super.initState();
    _hex.text = _formatHex(_hsv.value.toColor());
    _hsv.addListener(_syncHexField);
    _hexFocus.addListener(_syncHexField);
  }

  @override
  void dispose() {
    // 拖到一半就关弹窗：把最后预览的颜色补提交，否则这次拖动白拖。
    //
    // 但**不能在 dispose 里同步推**：setSeedColor 会 notifyListeners，
    // 监听者是 ThemeScope 的 dependents（分区快照、弹窗 builder…）。此刻整棵树
    // 正在拆，被叫醒的那个 widget 可能已经失活，它再去查祖先就会抛
    // 「Looking up a deactivated widget's ancestor is unsafe」。
    // 挪到下一帧，等树稳下来再提交。
    if (_dirty) {
      final Color color = _hsv.value.toColor();
      final ThemeController controller = widget.controller;
      WidgetsBinding.instance.addPostFrameCallback((Duration _) {
        unawaited(controller.setSeedColor(color));
      });
    }
    _hsv.removeListener(_syncHexField);
    _hexFocus.removeListener(_syncHexField);
    _hsv.dispose();
    _hex.dispose();
    _hexFocus.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_CustomSeedPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 本地还有没提交的预览：控制器手上是旧值，别把光标弹回去
    if (_dirty) {
      return;
    }
    final Color current = widget.controller.pickerSeed;
    if (_pushed != current) {
      // 点了预设色卡或切回跟随系统：色轮光标跟着回到那个颜色。
      // 用 pickerSeed 而不是 effectiveSeed：跟着封面那一路换歌会换来新封面色，
      // 拿它当基准的话刚选好的颜色会被一把拉回去
      _hsv.value = HSVColor.fromColor(current);
      _pushed = null;
    }
  }

  /// 只改本地预览（拖动 / 输入过程中）：不碰主题，界面零重建
  ///
  /// 拖动中每次 `setSeedColor` 都会触发 MaterialApp 的 200ms 主题过渡动画，
  /// 连着推等于让动画永不结束、整棵树每帧插值重建 —— 这才是卡顿的来源
  /// （实测主题生成本身只要 1ms）
  void _preview(HSVColor hsv) {
    _hsv.value = hsv;
    _pushed = hsv.toColor();
    _dirty = true;
  }

  /// 提交：本地预览 + 推送主题色（松手 / 点按 / 输入完整 / 选默认时各一次）
  void _commit(HSVColor hsv) {
    _hsv.value = hsv;
    _pushed = hsv.toColor();
    _dirty = false;
    unawaited(widget.controller.setSeedColor(_pushed!));
  }

  /// 方块上的点 → 饱和度（横向）+ 明度（纵向，上亮下暗）
  ///
  /// 色相不在方块里，由上方那条滑杆决定，所以这里只改 S / V。
  HSVColor _fromField(Offset local, Size size) {
    if (size.width <= 0 || size.height <= 0) {
      return _hsv.value;
    }
    return _hsv.value
        .withSaturation((local.dx / size.width).clamp(0.0, 1.0))
        .withValue(1 - (local.dy / size.height).clamp(0.0, 1.0));
  }

  /// 输入框跟着色轮走；正在输入时不覆盖用户打的字
  void _syncHexField() {
    if (_hexFocus.hasFocus) {
      return;
    }
    final String text = _formatHex(_hsv.value.toColor());
    if (_hex.text != text) {
      _hex.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    }
  }

  void _onHexChanged(String raw) {
    final Color? color = _parseHex(raw);
    final bool valid = color != null || raw.trim().isEmpty;
    if (valid != _hexValid) {
      setState(() => _hexValid = valid);
    }
    if (color == null) {
      return;
    }
    final HSVColor hsv = HSVColor.fromColor(color);
    // 输全了才提交一次：逐字符推会连着触发主题过渡动画
    if (_isCompleteHex(raw)) {
      _commit(hsv);
    } else {
      _preview(hsv);
    }
  }

  static String _formatHex(Color color) => color
      .toARGB32()
      .toRadixString(16)
      .padLeft(8, '0')
      .substring(2)
      .toUpperCase();

  static bool _isCompleteHex(String raw) {
    final int length = raw.trim().replaceAll('#', '').length;
    return length == 3 || length == 6;
  }

  /// 接受 `#RGB` / `#RRGGBB`，`#` 可省；不合法返回 null
  static Color? _parseHex(String raw) {
    String text = raw.trim().replaceAll('#', '').toUpperCase();
    if (text.length == 3) {
      text = '${text[0]}${text[0]}${text[1]}${text[1]}${text[2]}${text[2]}';
    }
    if (!RegExp(r'^[0-9A-F]{6}$').hasMatch(text)) {
      return null;
    }
    return Color(0xFF000000 | int.parse(text, radix: 16));
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // AlertDialog 给的 content 约束是有界高度，Column 默认 mainAxisSize.max
    // 会把弹窗撑到满高、中间留一大片空白
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ValueListenableBuilder<HSVColor>(
          valueListenable: _hsv,
          builder: (BuildContext context, HSVColor hsv, Widget? _) =>
              _hueRow(context, hsv),
        ),
        const SizedBox(height: Spacing.sm),
        // 不要包 Center：Column 是 stretch，横向本来就是满宽；套一层 Center
        // 反而给了松约束，没有子节点的 CustomPaint 会把自己缩成 0×0
        SizedBox(
          height: _fieldHeight,
          width: double.infinity,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final Size size = Size(constraints.maxWidth, _fieldHeight);
              return GestureDetector(
                key: const ValueKey<String>('custom-seed-field'),
                behavior: HitTestBehavior.opaque,
                // 点一下立刻生效；拖动只更新本地预览，松手才提交主题
                onTapDown: (TapDownDetails details) =>
                    _commit(_fromField(details.localPosition, size)),
                onPanDown: (DragDownDetails details) =>
                    _preview(_fromField(details.localPosition, size)),
                onPanUpdate: (DragUpdateDetails details) =>
                    _preview(_fromField(details.localPosition, size)),
                onPanEnd: (DragEndDetails _) => _commit(_hsv.value),
                onPanCancel: () => _commit(_hsv.value),
                child: DecoratedBox(
                  // 最外一圈细描边：ClipRRect 的抗锯齿会在边缘和弹窗底色混
                  // 出 1px 亮线（浅色主题下尤其明显），描边压住它，顺便和
                  // 上面那条色相滑杆统一
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(Radii.sm),
                    border: Border.all(color: scheme.outlineVariant),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(Radii.sm),
                    child: CustomPaint(
                      painter: _FieldPainter(_hsv),
                      size: Size.infinite,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: Spacing.sm),
        ValueListenableBuilder<HSVColor>(
          valueListenable: _hsv,
          builder: (BuildContext context, HSVColor hsv, Widget? _) =>
              _hexRow(context, hsv),
        ),
      ],
    );
  }

  static OutlineInputBorder _hexBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(Radii.sm),
    borderSide: BorderSide(color: color),
  );

  /// 色相滑杆：彩虹条 + 滑块，色相只在这里改
  Widget _hueRow(BuildContext context, HSVColor hsv) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 32,
      child: Stack(
        alignment: Alignment.center,
        children: <Widget>[
          Container(
            height: 10,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(Radii.pill),
              // 与 HSV 的色相对齐：0° 红、60° 黄、120° 绿 … 360° 回红
              gradient: const LinearGradient(
                colors: <Color>[
                  Color(0xFFFF0000),
                  Color(0xFFFFFF00),
                  Color(0xFF00FF00),
                  Color(0xFF00FFFF),
                  Color(0xFF0000FF),
                  Color(0xFFFF00FF),
                  Color(0xFFFF0000),
                ],
                stops: <double>[0, 1 / 6, 2 / 6, 3 / 6, 4 / 6, 5 / 6, 1],
              ),
              border: Border.all(color: scheme.outlineVariant),
            ),
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              // 这条是叠在色带上的白圆点（轨道全透明），2024 规格会在
              // 右端画一个停靠点露出来，所以保留 2023 形态
              // ignore: deprecated_member_use
              year2023: true,
              trackHeight: 0,
              activeTrackColor: Colors.transparent,
              inactiveTrackColor: Colors.transparent,
              thumbColor: scheme.surface,
              thumbShape: const RoundSliderThumbShape(
                enabledThumbRadius: 8,
                elevation: 2,
              ),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: SliderSemanticsScope(
              child: Slider(
                key: const ValueKey<String>('custom-seed-hue'),
                value: hsv.hue.clamp(0.0, 360.0),
                max: 360,
                onChanged: (double value) => _preview(hsv.withHue(value)),
                onChangeEnd: (double value) => _commit(hsv.withHue(value)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 色块 + 十六进制输入 + 「恢复默认」
  Widget _hexRow(BuildContext context, HSVColor hsv) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Row(
      children: <Widget>[
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: hsv.toColor(),
            borderRadius: BorderRadius.circular(Radii.xs),
            border: Border.all(color: scheme.outlineVariant),
          ),
        ),
        const SizedBox(width: Spacing.sm),
        SizedBox(
          width: 118,
          child: TextField(
            key: const ValueKey<String>('custom-seed-hex'),
            controller: _hex,
            focusNode: _hexFocus,
            style: theme.textTheme.bodyMedium,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              isDense: true,
              // 用 prefixText 而不是前缀图标：图标有 22px 的固定占位，
              // 「#」会被顶到离边框老远，看着不平衡
              prefixText: '#',
              prefixStyle: theme.textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
              hintText: 'RRGGBB',
              contentPadding: const EdgeInsets.fromLTRB(
                10,
                Spacing.sm,
                10,
                Spacing.sm,
              ),
              // 颜色码不合法时只把边框染红：用 errorText 会多撑一行，
              // 弹窗高度跟着跳
              border: _hexBorder(_hexValid ? scheme.outline : scheme.error),
              enabledBorder: _hexBorder(
                _hexValid ? scheme.outline : scheme.error,
              ),
            ),
            onChanged: _onHexChanged,
            onSubmitted: (String value) {
              final Color? color = _parseHex(value);
              if (color != null) {
                _commit(HSVColor.fromColor(color));
              }
            },
          ),
        ),
        const Spacer(),
        // 及时生效的弹窗不需要「完成」；「默认」也不占一行文字，收成一枚图标
        IconButton(
          key: const ValueKey<String>('custom-seed-reset'),
          tooltip: '恢复默认色',
          onPressed: () => _commit(HSVColor.fromColor(AppTheme.defaultSeed)),
          icon: const Icon(Icons.restart_alt, size: 20),
          visualDensity: VisualDensity.compact,
        ),
      ],
    );
  }
}

/// 二维色域方块：横向饱和度、纵向明度，底色由当前色相决定；光标画在取值处。
///
/// 色相变了才重算三个渐变的着色器；在方块里拖动只改 S / V，着色器原样复用，
/// 每帧只有三次 `drawRect` 加一个光标。
class _FieldPainter extends CustomPainter {
  /// 直接听通知器重绘：拖动时不必重建子树
  _FieldPainter(this.hsv) : super(repaint: hsv);

  final ValueListenable<HSVColor> hsv;

  // 底色 / 白 / 黑三层只跟「色相 + 尺寸」有关，缓存起来
  static Paint? _base;
  static Paint? _white;
  static Paint? _black;
  static double? _shaderHue;
  static Size? _shaderSize;

  static void _syncShaders(double hue, Size size) {
    if (_shaderHue == hue && _shaderSize == size) {
      return;
    }
    final Rect rect = Offset.zero & size;
    _base = Paint()..color = HSVColor.fromAHSV(1, hue, 1, 1).toColor();
    // 饱和度：左白右透明，叠在底色上就是「越靠右越浓」
    _white = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: <Color>[Color(0xFFFFFFFF), Color(0x00FFFFFF)],
      ).createShader(rect);
    // 明度：上透明下黑，越往下越暗
    _black = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: <Color>[Color(0x00000000), Color(0xFF000000)],
      ).createShader(rect);
    _shaderHue = hue;
    _shaderSize = size;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final HSVColor color = hsv.value;
    _syncShaders(color.hue, size);
    final Rect rect = Offset.zero & size;
    canvas.drawRect(rect, _base!);
    canvas.drawRect(rect, _white!);
    canvas.drawRect(rect, _black!);

    // 光标：白圈 + 深色外圈，浅色 / 深色背景上都看得见
    final Offset dot = Offset(
      color.saturation.clamp(0.0, 1.0) * size.width,
      (1 - color.value.clamp(0.0, 1.0)) * size.height,
    );
    canvas.drawCircle(
      dot,
      8,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5,
    );
    canvas.drawCircle(
      dot,
      8,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(_FieldPainter oldDelegate) => oldDelegate.hsv != hsv;
}
