/*
 * motty-ohos · 沉浸式窗口（系统原生三键）
 *
 * 与 NextDB 相同的方案：隐藏系统标题栏，但保留系统自绘三键
 * （setWindowTitleButtonVisible(true,true,true) + setDecorButtonStyle），
 * 原生就有 hover/圆角/深浅色，风格与系统一致。
 *
 * 尺寸/对齐：
 *   - Motty 顶栏 TitlebarHeight = 36px、图标 16px；
 *   - setWindowDecorHeight 合法范围是 [37,112] vp，取最小值 37 → 三键中心 18.5，
 *     与 Motty 图标中心 18 仅差 0.5px，基本对齐；
 *   - buttonIconSize 设 16 与 Motty 图标同大小；
 *   - 三键宽度经 getTitleButtonRect 得到，作为 TitlebarInsets.trailing 让 Motty 图标左移避让。
 *
 * 拖动/双击最大化：setWindowTitleMoveEnabled(false) 让出顶部事件，由补丁 0003
 * （工具栏空白处）+ 页面 action 轮询桥接 mottyHost.startMove/toggleMaximize。
 */

import { window, promptAction } from '@kit.ArkUI';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { pickAndPersistFolder } from './foldergrant';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-WIN';

/** 装饰区高度：合法最小 37（范围 37–112），靠近 Motty 的 36。 */
const DECOR_HEIGHT_PX = 37;
/** 与 Motty 图标一致：Viva ui.Icon 默认 16px。 */
const BUTTON_ICON_SIZE = 16;

export const RESERVE_KEY: string = 'mottyTitlebarReserve';

export function isDesktopWindow(): boolean {
  return deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet';
}

export class WindowCtl {
  private static win: window.Window | null = null;
  private static ctx: common.UIAbilityContext | null = null;
  private static inited: boolean = false;
  private static lastReserve: number = -1;
  private static listener: ((reserve: number) => void) | null = null;
  private static themeListener: ((dark: boolean) => void) | null = null;
  private static maxListener: ((max: boolean) => void) | null = null;
  private static geomListener: (() => void) | null = null;
  private static themeDark: boolean = false;
  private static decorApplied: boolean = false;
  private static lastDecorDark: boolean = false;
  private static maximized: boolean = false;
  private static rectW: number = 0;
  private static rectH: number = 0;
  private static rectTop: number = 0;
  private static rectRight: number = 0;

  static init(win: window.Window, context: common.UIAbilityContext): void {
    if (!isDesktopWindow() || WindowCtl.inited) {
      return;
    }
    WindowCtl.win = win;
    WindowCtl.ctx = context;
    WindowCtl.inited = true;

    const hideTitlebar = (): void => {
      try {
        win.setWindowDecorVisible(false);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setWindowDecorVisible failed: %{public}s', JSON.stringify(e));
      }
    };
    const showNativeButtons = (): void => {
      try {
        win.setWindowTitleButtonVisible(true, true, true);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setWindowTitleButtonVisible failed: %{public}s', JSON.stringify(e));
      }
    };

    // 顺序：先隐藏标题栏 → 设高度(37) → 保留原生三键 → 再确认隐藏标题栏。
    hideTitlebar();
    try {
      win.setWindowDecorHeight(DECOR_HEIGHT_PX);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setWindowDecorHeight(%{public}d) failed: %{public}s', DECOR_HEIGHT_PX, JSON.stringify(e));
    }
    showNativeButtons();

    WindowCtl.themeDark = context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    WindowCtl.applyDecorStyle(WindowCtl.themeDark);
    hideTitlebar();

    try {
      win.setWindowTitleMoveEnabled(false);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setWindowTitleMoveEnabled failed: %{public}s', JSON.stringify(e));
    }

    // 三键区宽度 → 预留（首帧可能 0x0，稍后补读并订阅变化）。
    const publishRect = (reason: string): void => {
      try {
        const rect = win.getTitleButtonRect();
        WindowCtl.rectW = rect.width;
        WindowCtl.rectH = rect.height;
        WindowCtl.rectTop = rect.top;
        WindowCtl.rectRight = rect.right;
        const w = rect.width > 0 ? rect.width : 0;
        const r = rect.right > 0 ? rect.right : 0;
        const reserve = Math.ceil(w + r + 4);
        if (reserve > 4 && reserve !== WindowCtl.lastReserve) {
          WindowCtl.lastReserve = reserve;
          AppStorage.setOrCreate(RESERVE_KEY, reserve);
          hilog.info(DOMAIN, TAG, 'reserve=%{public}d (%{public}s w=%{public}f right=%{public}f)', reserve, reason, rect.width, rect.right);
          if (WindowCtl.listener) {
            WindowCtl.listener(reserve);
          }
        }
      } catch (e) {
        // ignore
      }
    };
    publishRect('initial');
    const retries: number[] = [80, 200, 500, 1000, 2000];
    for (let i = 0; i < retries.length; i++) {
      setTimeout(() => publishRect(`retry+${retries[i]}ms`), retries[i]);
    }
    setTimeout(hideTitlebar, 250);
    setTimeout(hideTitlebar, 800);

    try {
      win.on('windowTitleButtonRectChange', (rect: window.TitleButtonRect) => {
        const w = rect.width > 0 ? rect.width : 0;
        const r = rect.right > 0 ? rect.right : 0;
        const reserve = Math.ceil(w + r + 4);
        WindowCtl.rectW = rect.width;
        WindowCtl.rectH = rect.height;
        WindowCtl.rectTop = rect.top;
        WindowCtl.rectRight = rect.right;
        if (reserve > 4 && reserve !== WindowCtl.lastReserve) {
          WindowCtl.lastReserve = reserve;
          AppStorage.setOrCreate(RESERVE_KEY, reserve);
          if (WindowCtl.listener) {
            WindowCtl.listener(reserve);
          }
        }
      });
      win.on('windowStatusChange', (status: window.WindowStatusType) => {
        WindowCtl.maximized = status === window.WindowStatusType.MAXIMIZE ||
          status === window.WindowStatusType.FULL_SCREEN;
        hilog.info(DOMAIN, TAG, 'window status=%{public}d maximized=%{public}s', status,
          WindowCtl.maximized ? 'true' : 'false');
        hideTitlebar();
        showNativeButtons();
        WindowCtl.applyDecorStyle(WindowCtl.themeDark);
        if (WindowCtl.maxListener) {
          WindowCtl.maxListener(WindowCtl.maximized);
        }
        if (WindowCtl.geomListener) {
          WindowCtl.geomListener();
        }
      });
      win.on('windowSizeChange', (size: window.Size) => {
        hilog.info(DOMAIN, TAG, 'window size %{public}d x %{public}d', size.width, size.height);
        if (WindowCtl.geomListener) {
          WindowCtl.geomListener();
        }
      });
    } catch (err) {
      const e = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'window listeners failed: %{public}s', e.message);
    }
  }

  private static applyDecorStyle(dark: boolean): void {
    const w = WindowCtl.win;
    if (!w) {
      return;
    }
    if (WindowCtl.decorApplied && WindowCtl.lastDecorDark === dark) {
      return;
    }
    WindowCtl.decorApplied = true;
    WindowCtl.lastDecorDark = dark;
    try {
      w.setDecorButtonStyle({
        colorMode: dark
          ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT,
        buttonIconSize: BUTTON_ICON_SIZE,
        buttonBackgroundSize: 28,
        spacingBetweenButtons: 12,
        closeButtonRightMargin: 20,
      });
      hilog.info(DOMAIN, TAG, 'decor style dark=%{public}s icon=%{public}d', dark ? 'true' : 'false', BUTTON_ICON_SIZE);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setDecorButtonStyle failed: %{public}s', JSON.stringify(e));
    }
  }

  static setThemeListener(cb: ((dark: boolean) => void) | null): void {
    WindowCtl.themeListener = cb;
  }

  static setMaximizeListener(cb: ((max: boolean) => void) | null): void {
    WindowCtl.maxListener = cb;
  }

  static setReserveListener(cb: ((reserve: number) => void) | null): void {
    WindowCtl.listener = cb;
  }

  static setGeometryListener(cb: (() => void) | null): void {
    WindowCtl.geomListener = cb;
  }

  /** 由 Motty 主题经页面推送：切换原生三键深/浅配色。 */
  static setThemeDark(dark: boolean): void {
    WindowCtl.themeDark = dark;
    WindowCtl.applyDecorStyle(dark);
    // 持久化主题，供下次启动的启动遮罩/系统启动窗配色对齐 Motty 实际主题。
    try {
      if (WindowCtl.ctx) {
        const p = `${WindowCtl.ctx.filesDir}/motty-theme`;
        const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, dark ? 'dark' : 'light');
        } finally {
          fs.closeSync(f);
        }
      }
    } catch (e) {
      // 持久化失败不影响运行
    }
    if (WindowCtl.themeListener) {
      WindowCtl.themeListener(dark);
    }
  }

  static isMaximized(): boolean {
    return WindowCtl.maximized;
  }

  /** 由 Motty 工具栏“授权目录”触发：选文件夹并持久授权（方案 A/B 共用）。 */
  static async pickFolder(): Promise<void> {
    const ctx = WindowCtl.ctx;
    if (!ctx) {
      return;
    }
    try {
      const path = await pickAndPersistFolder(ctx);
      const message = path.length > 0
        ? `已授权：${path}（关闭并重新打开本地终端即生效）`
        : '未选择文件夹';
      try {
        promptAction.showToast({ message: message, duration: 4000 });
      } catch (e) {
        // toast 失败无妨
      }
      hilog.info(DOMAIN, TAG, 'pickFolder result=%{public}s', path);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'pickFolder failed: %{public}s', JSON.stringify(e));
    }
  }

  static startMove(): void {
    const w = WindowCtl.win;
    if (!w) {
      return;
    }
    w.startMoving().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'startMoving failed: %{public}s', err.message);
    });
  }

  static toggleMaximize(): void {
    const w = WindowCtl.win;
    if (!w) {
      return;
    }
    if (WindowCtl.maximized) {
      w.recover().catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'recover failed: %{public}s', err.message);
      });
    } else {
      w.maximize(window.MaximizePresentation.EXIT_IMMERSIVE).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'maximize failed: %{public}s', err.message);
      });
    }
  }

  static minimize(): void {
    const w = WindowCtl.win;
    if (!w) {
      return;
    }
    w.minimize().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'minimize failed: %{public}s', err.message);
    });
  }

  static close(): void {
    const c = WindowCtl.ctx;
    if (!c) {
      return;
    }
    c.terminateSelf().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}s', err.message);
    });
  }

  static debugInfo(): string {
    return `res=${WindowCtl.lastReserve} max=${WindowCtl.maximized ? 1 : 0} dec=${WindowCtl.lastDecorDark ? 1 : 0}` +
      ` rect=${WindowCtl.rectW}x${WindowCtl.rectH}@${WindowCtl.rectTop},${WindowCtl.rectRight}`;
  }
}
