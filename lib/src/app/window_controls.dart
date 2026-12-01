import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:window_manager/window_manager.dart';

/// 窗口控制能力。
///
/// 页面与标题栏只依赖这个接口，真实实现走 `window_manager`，
/// `test/` 下注入假实现，因此 widget 测试不需要桌面窗口插件。
abstract interface class WindowControls {
  /// 最小化窗口
  Future<void> minimize();

  /// 最大化 / 还原，返回操作后的最大化状态
  Future<bool> toggleMaximize();

  /// 当前是否最大化；平台不支持时抛错，由调用方兜底
  Future<bool> isMaximized();

  /// 关闭窗口（等价于点右上角 ×）
  Future<void> close();

  /// 开始拖动窗口（按住标题栏时调用）
  Future<void> startDragging();

  /// 改窗口标题。
  ///
  /// 任务栏悬停卡片的抬头就是窗口标题，所以这里换成正在播放的曲目；
  /// 没有曲目时换回应用名。
  Future<void> setTitle(String title);

  /// 最大化状态的变化流（含 `Win+↑`、拖到屏幕顶边等系统操作）。
  ///
  /// 点自己的按钮走 [toggleMaximize] 的返回值；这个流只负责把「外部改变了
  /// 状态」告知界面，否则图标会和真实状态不一致。
  Stream<bool> get maximizeChanges;
}

/// 基于 `window_manager` 的实现。
///
/// 非 Windows 平台或插件未初始化时会抛错，调用方都做了兜底，
/// 因此失败只会让按钮没反应，不会崩。
class WindowManagerControls implements WindowControls {
  const WindowManagerControls();

  /// 应用内只有一个窗口，桥接器挂一次即可，所以用静态成员配合 const 构造
  static final StreamController<bool> _maximizeChanges =
      StreamController<bool>.broadcast();
  static bool _bridged = false;

  @override
  Stream<bool> get maximizeChanges {
    if (!_bridged) {
      _bridged = true;
      windowManager.addListener(const _MaximizeBridge());
    }
    return _maximizeChanges.stream;
  }

  @override
  Future<void> minimize() => windowManager.minimize();

  @override
  Future<bool> toggleMaximize() async {
    if (await windowManager.isMaximized()) {
      await windowManager.unmaximize();
      return false;
    }
    await windowManager.maximize();
    return true;
  }

  @override
  Future<bool> isMaximized() => windowManager.isMaximized();

  @override
  Future<void> close() => windowManager.close();

  @override
  Future<void> startDragging() => windowManager.startDragging();

  @override
  Future<void> setTitle(String title) async {
    try {
      await windowManager.setTitle(title);
    } catch (error) {
      // 测试宿主 / 插件没接上：标题保持原样即可，不影响播放
      debugPrint('窗口标题同步失败：$error');
    }
  }
}

/// 把 `window_manager` 的窗口事件翻译成最大化状态流。
class _MaximizeBridge with WindowListener {
  const _MaximizeBridge();

  void _emit(bool maximized) {
    if (!WindowManagerControls._maximizeChanges.isClosed) {
      WindowManagerControls._maximizeChanges.add(maximized);
    }
  }

  @override
  void onWindowMaximize() => _emit(true);

  @override
  void onWindowUnmaximize() => _emit(false);

  @override
  void onWindowRestore() => _emit(false);
}
