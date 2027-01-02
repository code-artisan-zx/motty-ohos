import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError, emitter, deviceInfo } from '@kit.BasicServicesKit';
import { NodeContent, window, display } from '@kit.ArkUI';
import { Want, bundleManager, abilityAccessCtrl, Permissions, common, autoStartupManager } from '@kit.AbilityKit';
import { picker, fileUri, fileShare } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { notificationManager } from '@kit.NotificationKit';
import { systemSoundManager } from '@kit.AudioKit';
import { image } from '@kit.ImageKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { HostBridge } from '../common/hostbridge';
import { rememberGrantedDir } from '../common/foldergrant';
import nativeShell from 'libvivashell.so';

const DOMAIN = 0xE0B1;
const TAG = 'VIVA-OHOS';

/** surface 事件回调：kind = 'created' | 'changed' | 'destroyed'。 */
type VivaSurfaceCallback = (kind: string, surfaceId: string, width: number, height: number) => void;

interface StatusBarWireSub {
  title: string;
  code: string;
  checked: boolean;
}

interface StatusBarWireTop {
  title: string;
  code: string;
  checked: boolean;
  subs: StatusBarWireSub[];
}

/**
 * XComponentController 的 surface 生命周期回调要靠「继承并重写方法」拿到
 * （ArkTS 不允许给对象方法重新赋值，arkts-no-method-reassignment）。
 */
class VivaSurfaceController extends XComponentController {
  private cb: VivaSurfaceCallback | null = null;

  setCallback(cb: VivaSurfaceCallback): void {
    this.cb = cb;
  }

  onSurfaceCreated(surfaceId: string): void {
    if (this.cb !== null) {
      this.cb('created', surfaceId, 0, 0);
    }
  }

  onSurfaceChanged(surfaceId: string, rect: SurfaceRect): void {
    if (this.cb !== null) {
      this.cb('changed', surfaceId, rect.surfaceWidth, rect.surfaceHeight);
    }
  }

  onSurfaceDestroyed(surfaceId: string): void {
    if (this.cb !== null) {
      this.cb('destroyed', surfaceId, 0, 0);
    }
  }
}

/**
 * viva-ohos spike 页面：
 * 一个占满全屏的 XComponent(SURFACE)，把 surfaceId 交给 NAPI 桥 → Go c-shared
 * （libvivaohos.so），Go 侧在 OHNativeWindow 上建 Vulkan surface 并持续清屏。
 *
 * 看得见的结果：整屏颜色随时间循环变化 = Go + Vulkan 在鸿蒙上正常出帧。
 */
@Entry
@Component
struct Index {
  @State private statusText: string = '等待 XComponent surface…';
  @State private detailText: string = '';
  @State private statsText: string = '';

  @State private editorActive: boolean = false;
  @State private editorValue: string = '';
  @State private editorX: number = 0;
  @State private editorY: number = 0;
  @State private editorW: number = 0;
  @State private editorH: number = 0;
  @State private editorFontSize: number = 16;
  @State private editorMultiline: boolean = false;
  @State private editorSecure: boolean = false;
  @State private editorColor: string = '#E6E6E6';
  @State private editorBgColor: string = '#000000';
  @State private editorHideNative: boolean = false;
  @State private editorSelStart: number = 0;
  @State private editorSelEnd: number = 0;

  private editorRev: number = 0;
  private a11yContent: NodeContent = new NodeContent();
  private mainWindow: window.Window | null = null;
  private windowMaximized: boolean = false;
  private statusBarIconWhite: image.PixelMap | null = null;
  private statusBarIconBlack: image.PixelMap | null = null;
  private statusBarIconClickCb: ((event: emitter.EventData) => void) | null = null;
  private statusBarMenuClickCb: ((event: emitter.EventData) => void) | null = null;
  private keepAwakeCount: number = 0;
  private soundPlayer: systemSoundManager.SystemSoundPlayer | null = null;
  private editorFocused: boolean = false;
  private editorTimer: number = -1;
  private editorController: TextInputController = new TextInputController();
  private editorAreaController: TextAreaController = new TextAreaController();

  private xController: VivaSurfaceController = new VivaSurfaceController();
  private runningSurface: string = '';
  private runningWidth: number = 0;
  private runningHeight: number = 0;
  private statsTimer: number = -1;

  aboutToAppear(): void {
    try {
      nativeShell.setScale(this.getUIContext().vp2px(1));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setScale 失败：%{public}s', String(e));
    }
    try {
      nativeShell.setA11yContent(this.a11yContent);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setA11yContent 失败：%{public}s', String(e));
    }
    try {
      nativeShell.setHostHandler((message: string): void => {
        this.onHostMessage(message);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setHostHandler 失败：%{public}s', String(e));
    }
    this.bindMainWindow();

    // 每 500ms 取一次 Go 侧计时汇总，显示在窗口上（诊断用）
    this.statsTimer = setInterval((): void => {
      if (this.runningSurface.length === 0) {
        return;
      }
      try {
        const s: string = nativeShell.stats();
        if (s.length > 0) {
          this.statsText = s;
        }
      } catch (e) {
        // 忽略
      }
    }, 500);

    this.editorTimer = setInterval((): void => {
      this.pollEditor();
    }, 50);

    this.xController.setCallback((kind: string, surfaceId: string, width: number, height: number): void => {
      if (kind === 'destroyed') {
        hilog.info(DOMAIN, TAG, 'onSurfaceDestroyed surfaceId=%{public}s', surfaceId);
        this.stopRender();
        this.statusText = 'surface 已销毁';
        this.detailText = '';
        return;
      }
      hilog.info(DOMAIN, TAG, 'onSurface%s surfaceId=%{public}s %{public}dx%{public}d',
        kind === 'created' ? 'Created' : 'Changed', surfaceId, width, height);
      this.startRender(surfaceId, width, height);
    });
  }

  aboutToDisappear(): void {
    if (this.statsTimer !== -1) {
      clearInterval(this.statsTimer);
      this.statsTimer = -1;
    }
    if (this.editorTimer !== -1) {
      clearInterval(this.editorTimer);
      this.editorTimer = -1;
    }
    this.stopRender();
  }

  /** 在给定 surface 上启动（或按尺寸重启）Vulkan 渲染；同 surface 同尺寸时幂等。 */
  private startRender(surfaceId: string, width: number, height: number): void {
    let w: number = width;
    let h: number = height;
    if (w <= 0 || h <= 0) {
      try {
        const rect: SurfaceRect = this.xController.getXComponentSurfaceRect();
        w = rect.surfaceWidth;
        h = rect.surfaceHeight;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'getXComponentSurfaceRect 失败：%{public}s', JSON.stringify(e));
      }
    }
    if (w <= 0 || h <= 0) {
      this.statusText = `surface 尺寸未就绪（${w}x${h}），等 onSurfaceChanged`;
      return;
    }
    if (surfaceId === this.runningSurface) {
      if (w === this.runningWidth && h === this.runningHeight) {
        return;
      }
      // 同一 surface 尺寸变化（窗口缩放 / 旋转）：只通知 Go 端重建场景，
      // 不能走 stop/start（stop 会 Quit 整个 Viva 应用）。
      try {
        nativeShell.resize(w, h, 0);
        this.runningWidth = w;
        this.runningHeight = h;
        this.statusText = `Vulkan 渲染中（resize ${w}x${h}）`;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'nativeShell.resize 失败：%{public}s', JSON.stringify(e));
      }
      return;
    }
    if (this.runningSurface.length > 0) {
      this.stopRender();
    }
    try {
      const rc: number = nativeShell.start(surfaceId, w, h);
      if (rc === 0) {
        this.runningSurface = surfaceId;
        this.runningWidth = w;
        this.runningHeight = h;
        this.statusText = `Vulkan 渲染中（Go c-shared 跑在 ArkTS 进程内）${w}x${h}`;
        this.detailText = `surface=${surfaceId}`;
      } else {
        this.statusText = `启动失败 rc=${rc}`;
        this.detailText = nativeShell.lastError();
      }
    } catch (e) {
      this.statusText = '启动异常';
      this.detailText = JSON.stringify(e);
      hilog.error(DOMAIN, TAG, 'nativeShell.start 抛异常：%{public}s', JSON.stringify(e));
    }
  }

  private stopRender(): void {
    if (this.runningSurface.length === 0) {
      return;
    }
    try {
      nativeShell.stop();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'nativeShell.stop 抛异常：%{public}s', JSON.stringify(e));
    }
    this.runningSurface = '';
    this.runningWidth = 0;
    this.runningHeight = 0;
  }

  /** 把指针事件转成像素坐标转发给 Go 侧。 */
  private forwardPointerEx(x: number, y: number, kind: number, button: number, device: number,
    mods: number, pointerId: number, screenX: number, screenY: number): void {
    if (this.runningSurface.length === 0) {
      return;
    }
    try {
      const ui = this.getUIContext();
      nativeShell.pointerEx(ui.vp2px(x), ui.vp2px(y), kind, button, device, mods,
        pointerId, ui.vp2px(screenX), ui.vp2px(screenY), 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'forwardPointerEx 失败：%{public}s', JSON.stringify(e));
    }
  }

  private mouseButtonToViva(button: MouseButton): number {
    if (button === MouseButton.Left) {
      return 1;
    }
    if (button === MouseButton.Right) {
      return 2;
    }
    if (button === MouseButton.Middle) {
      return 3;
    }
    if (button === MouseButton.Back) {
      return 4;
    }
    if (button === MouseButton.Forward) {
      return 5;
    }
    return 0;
  }

  private eventMods(event: MouseEvent | TouchEvent | KeyEvent): number {
    let shift = false;
    let ctrl = false;
    let alt = false;
    try {
      if (event.getModifierKeyState) {
        shift = event.getModifierKeyState(['Shift']);
        ctrl = event.getModifierKeyState(['Ctrl']);
        alt = event.getModifierKeyState(['Alt']);
      }
    } catch (e) {
      // 旧版本没有 getModifierKeyState：退回 0，由 Go 侧跟踪修饰键
    }
    let mods = 0;
    if (shift) {
      mods |= 1;
    }
    if (ctrl) {
      mods |= 2;
    }
    if (alt) {
      mods |= 4;
    }
    return mods;
  }

  /** startMoving 必须在触摸/鼠标回调里调用；Go 的 move 请求先挂起，等下一个 Move 事件触发。 */
  private tryPendingMove(winId: string, win: window.Window | null): boolean {
    if (win === null || !HostBridge.takePendingMove(winId)) {
      return false;
    }
    try {
      win.startMoving().catch((err: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, 'startMoving 失败：%{public}s', String(err));
        HostBridge.requestMove(winId);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'startMoving 异常：%{public}s', String(e));
      HostBridge.requestMove(winId);
    }
    return true;
  }

  private handleMouse(event: MouseEvent): void {
    if (event.action === MouseAction.Move && this.tryPendingMove('0', this.mainWindow)) {
      return;
    }
    if (event.action === MouseAction.Release || event.action === MouseAction.CANCEL) {
      HostBridge.clearPendingMove('0');
    }
    let kind = 1;
    if (event.action === MouseAction.Press) {
      kind = 0;
    } else if (event.action === MouseAction.Release) {
      kind = 2;
    } else if (event.action === MouseAction.LEAVE_WINDOW) {
      kind = 3;
    } else if (event.action === MouseAction.Hover || event.action === MouseAction.ENTER_WINDOW) {
      kind = 1;
    }
    const mods = this.eventMods(event);
    if (event.action === MouseAction.CANCEL) {
      this.forwardPointerEx(event.x, event.y, 4, 0, 0, mods, 0, event.displayX, event.displayY);
      return;
    }
    this.forwardPointerEx(event.x, event.y, kind, this.mouseButtonToViva(event.button), 0,
      mods, 0, event.displayX, event.displayY);
  }

  private handleTouch(event: TouchEvent): void {
    if (event.type === TouchType.Move && this.tryPendingMove('0', this.mainWindow)) {
      return;
    }
    if (event.type === TouchType.Down || event.type === TouchType.Up || event.type === TouchType.Cancel) {
      HostBridge.clearPendingMove('0');
    }
    // 鼠标的左键点击会同时转成 onTouch 触发，跳过避免重复。
    if (event.source === SourceType.Mouse || event.sourceTool === SourceTool.MOUSE ||
      event.sourceTool === SourceTool.TOUCHPAD) {
      return;
    }
    const touch: TouchObject | null = event.touches.length > 0 ? event.touches[0]
      : (event.changedTouches.length > 0 ? event.changedTouches[0] : null);
    if (touch === null) {
      return;
    }
    let kind = 1;
    if (event.type === TouchType.Down) {
      kind = 0;
    } else if (event.type === TouchType.Up) {
      kind = 2;
    } else if (event.type === TouchType.Cancel) {
      kind = 4;
    }
    const device = event.sourceTool === SourceTool.Pen ? 2 : 1;
    const button = (kind === 0 || kind === 2) ? 1 : 0;
    this.forwardPointerEx(touch.x, touch.y, kind, button, device, this.eventMods(event),
      touch.id, touch.displayX, touch.displayY);
  }

  private handleKey(event: KeyEvent): void {
    try {
      event.stopPropagation();
    } catch (e0) {
      // ignore
    }
    if (this.runningSurface.length === 0) {
      return;
    }

    try {
      const pressed = event.type === KeyType.Down ? 1 : 0;
      let mods = this.eventMods(event);
      if (event.metaKey === 1) {
        mods |= 8;
      }
      const unicode = event.unicode !== undefined ? event.unicode : 0;
      const caps = event.isCapsLockOn === true ? 1 : 0;
      const num = event.isNumLockOn === true ? 1 : 0;
      const scroll = event.isScrollLockOn === true ? 1 : 0;
      nativeShell.key(pressed, event.keyCode, mods, unicode, caps, num, scroll, 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'handleKey 失败：%{public}s', JSON.stringify(e));
    }
  }

  private handleAxis(event: AxisEvent): void {
    if (this.runningSurface.length === 0) {
      return;
    }
    try {
      const ui = this.getUIContext();
      const dx: number = ui.vp2px(event.getHorizontalAxisValue());
      const dy: number = ui.vp2px(event.getVerticalAxisValue());
      if (dx === 0 && dy === 0) {
        return;
      }
      const precise = event.sourceTool === SourceTool.TOUCHPAD ? 1 : 0;
      let mods = 0;
      try {
        if (event.getModifierKeyState) {
          if (event.getModifierKeyState(['Shift'])) {
            mods |= 1;
          }
          if (event.getModifierKeyState(['Ctrl'])) {
            mods |= 2;
          }
          if (event.getModifierKeyState(['Alt'])) {
            mods |= 4;
          }
        }
      } catch (e2) {
        // ignore
      }
      let phase = 0;
      if (event.action === AxisAction.END || event.action === AxisAction.CANCEL) {
        phase = 3;
      }
      nativeShell.scroll(ui.vp2px(event.x), ui.vp2px(event.y), dx, dy, mods, precise, phase, 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'handleAxis 失败：%{public}s', JSON.stringify(e));
    }
  }

  /** 宿主消息分流：REQ\t... 是同步 host call，其余是窗口/命令动作。 */
  private onHostMessage(message: string): void {
    if (message.startsWith('REQ\t')) {
      const parts: string[] = message.split('\t');
      if (parts.length >= 3) {
        const id: number = Number(parts[1]);
        const method: string = parts[2];
        const args: string[] = parts.length > 3 ? parts.slice(3) : [];
        this.handleHostRequest(id, method, args);
      }
      return;
    }
    this.onHostAction(message);
  }

  private hostArg(args: string[], index: number): string {
    if (index >= args.length) {
      return '';
    }
    try {
      return decodeURIComponent(args[index]);
    } catch (e) {
      return args[index];
    }
  }

  private hostReply(id: number, status: number, payload: string): void {
    try {
      nativeShell.hostReply(id, status, payload);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'hostReply 失败：%{public}s', String(e));
    }
  }

  private isPickerCancel(error: Object): boolean {
    const text: string = String(error).toLowerCase();
    return text.indexOf('13900042') >= 0 || text.indexOf('cancel') >= 0;
  }

  private replyPickerError(id: number, error: Object): void {
    if (this.isPickerCancel(error)) {
      this.hostReply(id, 1, '');
    } else {
      this.hostReply(id, 2, encodeURIComponent(String(error)));
    }
  }

  private patternToSuffixes(pattern: string): string {
    const parts: string[] = pattern.split(';');
    const suffixes: string[] = [];
    for (const raw of parts) {
      let p: string = raw.trim();
      if (p.length === 0 || p === '*' || p === '*.*') {
        continue;
      }
      if (p.startsWith('*.')) {
        p = p.substring(1);
      }
      if (p.startsWith('.') && p.length > 1) {
        suffixes.push(p);
      }
    }
    return suffixes.join(',');
  }

  private encodedPaths(uris: string[]): string {
    const encoded: string[] = [];
    for (const uri of uris) {
      let path: string = uri;
      try {
        path = new fileUri.FileUri(uri).path;
      } catch (e) {
        path = uri;
      }
      encoded.push(encodeURIComponent(path));
    }
    return encoded.join('\t');
  }

  private async handleHostRequest(id: number, method: string, args: string[]): Promise<void> {
    try {
      if (method === 'openFiles' || method === 'openDirectories') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const initial: string = this.hostArg(args, 1);
        const multiple: boolean = args.length > 2 && args[2] === '1';
        const options = new picker.DocumentSelectOptions();
        options.maxSelectNumber = multiple ? 100 : 1;
        if (initial.length > 0 && initial.startsWith('/')) {
          options.defaultFilePathUri = `file://docs${initial}`;
        }
        if (method === 'openDirectories') {
          options.selectMode = picker.DocumentSelectMode.FOLDER;
          options.maxSelectNumber = 1;
        } else {
          const filters: string[] = [];
          for (let i = 3; i + 1 < args.length; i += 2) {
            const name: string = this.hostArg(args, i);
            const suffixes: string = this.patternToSuffixes(this.hostArg(args, i + 1));
            if (suffixes.length > 0) {
              filters.push(`${name}|${suffixes}`);
            }
          }
          if (filters.length > 0) {
            options.fileSuffixFilters = filters;
          }
        }
        try {
          const uris: string[] = await new picker.DocumentViewPicker(ctx).select(options);
          if (!uris || uris.length === 0) {
            this.hostReply(id, 1, '');
            return;
          }
          if (method === 'openDirectories') {
            const uri: string = uris[0];
            let path: string = '';
            try {
              path = new fileUri.FileUri(uri).path;
            } catch (e) {
              path = uri;
            }
            try {
              const policy: fileShare.PolicyInfo = {
                uri: uri,
                operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE
              };
              await fileShare.persistPermission([policy]);
              await fileShare.activatePermission([policy]);
            } catch (e) {
              hilog.warn(DOMAIN, TAG, '持久授权目录失败：%{public}s', String(e));
            }
            // 记下这次选择：下次启动重新激活（见 common/foldergrant.ets）。
            rememberGrantedDir(ctx, uri, path);
          }
          this.hostReply(id, 0, this.encodedPaths(uris));
        } catch (e) {
          this.replyPickerError(id, e);
        }
        return;
      }
      if (method === 'saveFile') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const suggested: string = this.hostArg(args, 1);
        const ext: string = this.hostArg(args, 2);
        let name: string = suggested.length > 0 ? suggested : 'untitled';
        if (ext.length > 0 && !name.endsWith(`.${ext}`)) {
          name = `${name}.${ext}`;
        }
        const options = new picker.DocumentSaveOptions();
        options.newFileNames = [name];
        const choices: string[] = [];
        for (let i = 3; i + 1 < args.length; i += 2) {
          const fname: string = this.hostArg(args, i);
          const suffixes: string = this.patternToSuffixes(this.hostArg(args, i + 1));
          if (suffixes.length > 0) {
            choices.push(`${fname}|${suffixes}`);
          }
        }
        if (choices.length > 0) {
          options.fileSuffixChoices = choices;
        }
        try {
          const uris: string[] = await new picker.DocumentViewPicker(ctx).save(options);
          if (!uris || uris.length === 0) {
            this.hostReply(id, 1, '');
            return;
          }
          this.hostReply(id, 0, this.encodedPaths(uris));
        } catch (e) {
          this.replyPickerError(id, e);
        }
        return;
      }
      if (method === 'createWindow') {
        const stage = HostBridge.getWindowStage();
        const winId: number = Number(args.length > 0 ? args[0] : '-1');
        const w: number = Number(args.length > 2 ? args[2] : '0');
        const h: number = Number(args.length > 3 ? args[3] : '0');
        if (stage === null || winId < 0) {
          this.hostReply(id, 2, encodeURIComponent('no window stage'));
          return;
        }
        try {
          let cw: number = w > 0 ? w : 1200;
          let ch: number = h > 0 ? h : 800;
          let scrW: number = 1600;
          let scrH: number = 1000;
          try {
            const scr = display.getDefaultDisplaySync();
            if (scr.width > 0 && scr.height > 0) {
              scrW = scr.width;
              scrH = scr.height;
            }
          } catch (e2) {
            // use fallback display size
          }
          // 可用区域取「主窗口矩形 ∩ 屏幕」，子窗口不能超过主窗口，否则标题栏会被裁掉
          let areaL: number = 0;
          let areaT: number = 0;
          let areaW: number = scrW;
          let areaH: number = scrH;
          if (this.mainWindow !== null) {
            try {
              const mr: window.Rect = this.mainWindow.getWindowProperties().windowRect;
              const l: number = Math.max(mr.left, 0);
              const t: number = Math.max(mr.top, 0);
              const r: number = Math.min(mr.left + mr.width, scrW);
              const b: number = Math.min(mr.top + mr.height, scrH);
              if (r - l > 240 && b - t > 180) {
                areaL = l;
                areaT = t;
                areaW = r - l;
                areaH = b - t;
              }
            } catch (e3) {
              // fallback to display area
            }
          }
          const margin: number = 24;
          const maxW: number = Math.max(320, areaW - margin * 2);
          const maxH: number = Math.max(240, areaH - margin * 2);
          cw = Math.max(320, Math.min(cw, maxW));
          ch = Math.max(240, Math.min(ch, maxH));
          const left: number = Math.max(0, Math.min(areaL + Math.floor((areaW - cw) / 2), scrW - cw));
          const top: number = Math.max(0, Math.min(areaT + Math.floor((areaH - ch) / 2), scrH - ch));
          nativeShell.setNextWindow(winId, cw, ch);
          const rect: window.Rect = { left: left, top: top, width: cw, height: ch };
          const subOpts: window.SubWindowOptions = {
            title: '', decorEnabled: false, windowRect: rect, maximizeSupported: true
          };
          const sub = await stage.createSubWindowWithOptions(`viva-win-${winId}`, subOpts);
          // SubWindowOptions.windowRect 在部分版本只生效尺寸不生效位置，显式再设一次
          try {
            await sub.resize(cw, ch);
          } catch (e4) {
            hilog.warn(DOMAIN, TAG, '子窗口 resize 失败：%{public}s', String(e4));
          }
          try {
            await sub.moveWindowTo(left, top);
          } catch (e5) {
            hilog.warn(DOMAIN, TAG, '子窗口 moveWindowTo 失败：%{public}s', String(e5));
          }
          await sub.setUIContent('pages/Window');
          await sub.showWindow();
          this.hostReply(id, 0, '');
        } catch (e) {
          this.hostReply(id, 2, encodeURIComponent(String(e)));
        }
        return;
      }
      if (method === 'openURL') {
        const ctx = HostBridge.getContext();
        const target: string = this.hostArg(args, 0);
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const want: Want = { action: 'ohos.want.action.viewData', uri: target };
        ctx.startAbility(want).then((): void => {
          this.hostReply(id, 0, '');
        }).catch((err: BusinessError): void => {
          this.hostReply(id, 2, encodeURIComponent(String(err)));
        });
        return;
      }
      if (method === 'revealPath') {
        const ctx = HostBridge.getContext();
        const target: string = this.hostArg(args, 0);
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const cut: number = target.lastIndexOf('/');
        const dir: string = cut > 0 ? target.substring(0, cut) : target;
        let uri: string = '';
        try {
          uri = fileUri.getUriFromPath(dir);
        } catch (e) {
          this.hostReply(id, 2, encodeURIComponent(String(e)));
          return;
        }
        const want: Want = { action: 'ohos.want.action.viewData', uri: uri };
        ctx.startAbility(want).then((): void => {
          this.hostReply(id, 0, '');
        }).catch((err: BusinessError): void => {
          this.hostReply(id, 2, encodeURIComponent(String(err)));
        });
        return;
      }
      if (method === 'requestPublicDirs') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const perms: Permissions[] = [
          'ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY',
          'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY'
        ];
        abilityAccessCtrl.createAtManager().requestPermissionsFromUser(ctx, perms).then((result): void => {
          let granted = false;
          for (const v of result.authResults) {
            if (v === 0) {
              granted = true;
            }
          }
          this.hostReply(id, 0, granted ? '1' : '0');
        }).catch((err: BusinessError): void => {
          this.hostReply(id, 2, encodeURIComponent(String(err)));
        });
        return;
      }
      if (method === 'getDataDir') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        this.hostReply(id, 0, encodeURIComponent(ctx.filesDir));
        return;
      }
      if (method === 'canOpenLink') {
        const scheme: string = this.hostArg(args, 0);
        let ok = false;
        try {
          ok = bundleManager.canOpenLink(`${scheme}://`);
        } catch (e) {
          ok = false;
        }
        this.hostReply(id, 0, ok ? '1' : '0');
        return;
      }
      if (method === 'schemeClaim' || method === 'schemeRelease' || method === 'schemeRoute') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const scheme: string = args.length > 0 ? args[0] : '';
        const opts: preferences.Options = { name: 'viva_schemes' };
        const prefs = preferences.getPreferencesSync(ctx, opts);
        if (method === 'schemeClaim') {
          prefs.putSync(scheme, '1');
          prefs.flushSync();
          this.hostReply(id, 0, '');
          return;
        }
        if (method === 'schemeRelease') {
          prefs.deleteSync(scheme);
          prefs.flushSync();
          this.hostReply(id, 0, '');
          return;
        }
        const claimed: boolean = prefs.hasSync(scheme);
        let handler = '';
        if (claimed) {
          handler = ctx.abilityInfo.bundleName;
        }
        const payload: string = `${encodeURIComponent(handler)}\t${claimed ? '1' : '0'}`;
        this.hostReply(id, 0, payload);
        return;
      }
      if (method === 'secretStore' || method === 'secretLoad' || method === 'secretDelete') {
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const key: string = `${args.length > 0 ? args[0] : ''}|${args.length > 1 ? args[1] : ''}`;
        const opts: preferences.Options = { name: 'viva_secrets' };
        const prefs = preferences.getPreferencesSync(ctx, opts);
        if (method === 'secretStore') {
          prefs.putSync(key, args.length > 2 ? args[2] : '');
          prefs.flushSync();
          this.hostReply(id, 0, '');
          return;
        }
        if (method === 'secretLoad') {
          if (!prefs.hasSync(key)) {
            this.hostReply(id, 3, '');
            return;
          }
          const value = prefs.getSync(key, '');
          if (typeof value === 'string') {
            this.hostReply(id, 0, value);
          } else {
            this.hostReply(id, 3, '');
          }
          return;
        }
        prefs.deleteSync(key);
        prefs.flushSync();
        this.hostReply(id, 0, '');
        return;
      }
      if (method === 'autoStartupStatus') {
        let enabled = false;
        try {
          if (deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet' || deviceInfo.deviceType === 'phone') {
            let supported = true;
            try {
              supported = autoStartupManager.isAutoStartupSupported();
            } catch (e0) {
              supported = true;
            }
            if (supported) {
              enabled = await autoStartupManager.getAutoStartupStatusForSelf();
            }
          }
        } catch (e1) {
          hilog.warn(DOMAIN, TAG, 'getAutoStartupStatusForSelf 失败：%{public}s', String(e1));
          enabled = false;
        }
        this.hostReply(id, 0, enabled ? '1' : '0');
        return;
      }
      if (method === 'statusBarAdd') {
        const tip: string = this.hostArg(args, 0);
        const wire: string = this.hostArg(args, 1);
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        if (deviceInfo.deviceType !== '2in1') {
          this.hostReply(id, 2, encodeURIComponent('unsupported device'));
          return;
        }
        let supported = false;
        try {
          supported = await statusBarManager.isStatusBarCapabilitySupported(ctx);
        } catch (e0) {
          supported = false;
        }
        if (!supported) {
          this.hostReply(id, 2, encodeURIComponent('status bar unsupported'));
          return;
        }
        const iconsOk: boolean = await this.ensureStatusBarIcons(ctx);
        if (!iconsOk || this.statusBarIconWhite === null || this.statusBarIconBlack === null) {
          this.hostReply(id, 2, encodeURIComponent('status bar icons unavailable'));
          return;
        }
        this.registerStatusBarListeners();
        const icons: statusBarManager.StatusBarIcon = {
          white: this.statusBarIconWhite, black: this.statusBarIconBlack
        };
        const quick: statusBarManager.QuickOperation = {
          title: 'Motty', height: 80, abilityName: ''
        };
        const item: statusBarManager.StatusBarItem = {
          icons: icons, quickOperation: quick, hoverTips: tip.length > 0 ? tip : 'Motty'
        };
        const groups: statusBarManager.StatusBarGroupMenu[] = this.parseStatusBarMenu(wire);
        if (groups.length > 0) {
          item.statusBarGroupMenu = groups;
        }
        statusBarManager.addToStatusBar(ctx, item);
        this.hostReply(id, 0, '');
        return;
      }
      if (method === 'statusBarMenu') {
        const wire: string = this.hostArg(args, 0);
        const ctx = HostBridge.getContext();
        if (ctx === null) {
          this.hostReply(id, 2, encodeURIComponent('no ability context'));
          return;
        }
        const groups: statusBarManager.StatusBarGroupMenu[] = this.parseStatusBarMenu(wire);
        statusBarManager.updateStatusBarMenu(ctx, groups);
        this.hostReply(id, 0, '');
        return;
      }
      if (method === 'statusBarTooltip') {
        const tip: string = this.hostArg(args, 0);
        const ctx = HostBridge.getContext();
        if (ctx !== null) {
          try {
            await statusBarManager.updateStatusBarHoverTips(ctx, tip);
          } catch (e1) {
            hilog.warn(DOMAIN, TAG, 'updateStatusBarHoverTips 失败：%{public}s', String(e1));
          }
        }
        this.hostReply(id, 0, '');
        return;
      }
      if (method === 'statusBarRemove') {
        const ctx = HostBridge.getContext();
        if (ctx !== null) {
          try {
            statusBarManager.removeFromStatusBar(ctx);
          } catch (e2) {
            hilog.warn(DOMAIN, TAG, 'removeFromStatusBar 失败：%{public}s', String(e2));
          }
          this.unregisterStatusBarListeners();
        }
        this.hostReply(id, 0, '');
        return;
      }
      this.hostReply(id, 2, encodeURIComponent(`unknown method ${method}`));
    } catch (e) {
      this.hostReply(id, 2, encodeURIComponent(String(e)));
    }
  }

  private parseStatusBarMenu(wire: string): statusBarManager.StatusBarGroupMenu[] {
    const groups: statusBarManager.StatusBarGroupMenu[] = [];
    if (wire.length === 0) {
      return groups;
    }
    const sep: string = '\x1f';
    const tops: StatusBarWireTop[] = [];
    const lines: string[] = wire.split('\n');
    for (const line of lines) {
      if (line.length === 0) {
        continue;
      }
      const fields: string[] = line.split(sep);
      if (fields.length < 4) {
        continue;
      }
      const depth: number = Number(fields[0]);
      const code: string = fields[1];
      const checked: boolean = fields[2] === '1';
      const title: string = fields[3];
      if (title.length === 0 || code.length === 0) {
        continue;
      }
      if (depth === 0) {
        if (tops.length >= 20) {
          continue;
        }
        const top: StatusBarWireTop = { title: title, code: code, checked: checked, subs: [] };
        tops.push(top);
      } else if (tops.length > 0) {
        const subs: StatusBarWireSub[] = tops[tops.length - 1].subs;
        if (subs.length < 20) {
          const sub: StatusBarWireSub = { title: title, code: code, checked: checked };
          subs.push(sub);
        }
      }
    }
    const items: statusBarManager.StatusBarMenuItem[] = [];
    for (const top of tops) {
      if (top.subs.length > 0) {
        const subMenus: statusBarManager.StatusBarSubMenuItem[] = [];
        for (const sub of top.subs) {
          const action: statusBarManager.StatusBarMenuAction = {
            abilityName: 'EntryAbility', notifyOnly: true, menuCode: sub.code
          };
          const subItem: statusBarManager.StatusBarSubMenuItem = {
            subTitle: sub.title, menuCode: sub.code, menuAction: action
          };
          subMenus.push(subItem);
        }
        const topItem: statusBarManager.StatusBarMenuItem = {
          title: top.title, menuCode: top.code, subMenu: subMenus
        };
        if (top.checked) {
          const opts: statusBarManager.StatusBarMenuItemOptions = { selected: true };
          topItem.options = opts;
        }
        items.push(topItem);
      } else {
        const action: statusBarManager.StatusBarMenuAction = {
          abilityName: 'EntryAbility', notifyOnly: true, menuCode: top.code
        };
        const topItem: statusBarManager.StatusBarMenuItem = {
          title: top.title, menuCode: top.code, menuAction: action
        };
        if (top.checked) {
          const opts: statusBarManager.StatusBarMenuItemOptions = { selected: true };
          topItem.options = opts;
        }
        items.push(topItem);
      }
    }
    if (items.length > 0) {
      groups.push(items);
    }
    return groups;
  }

  private rawBytesToBuffer(data: Uint8Array): ArrayBuffer {
    const buf: ArrayBuffer = new ArrayBuffer(data.length);
    new Uint8Array(buf).set(data);
    return buf;
  }

  private async ensureStatusBarIcons(ctx: common.UIAbilityContext): Promise<boolean> {
    if (this.statusBarIconWhite !== null && this.statusBarIconBlack !== null) {
      return true;
    }
    try {
      const rm = ctx.resourceManager;
      const whiteData: Uint8Array = rm.getRawFileContentSync('tray_white.png');
      const whiteBuf: ArrayBuffer = this.rawBytesToBuffer(whiteData);
      const whiteSource: image.ImageSource = image.createImageSource(whiteBuf);
      const whitePix: image.PixelMap = await whiteSource.createPixelMap();
      await whiteSource.release();
      const blackData: Uint8Array = rm.getRawFileContentSync('tray_black.png');
      const blackBuf: ArrayBuffer = this.rawBytesToBuffer(blackData);
      const blackSource: image.ImageSource = image.createImageSource(blackBuf);
      const blackPix: image.PixelMap = await blackSource.createPixelMap();
      await blackSource.release();
      try {
        const info: image.ImageInfo = whitePix.getImageInfoSync();
        hilog.info(DOMAIN, TAG, '状态栏图标尺寸：%{public}dx%{public}d', info.size.width, info.size.height);
      } catch (eInfo) {
        // ignore
      }
      this.statusBarIconWhite = whitePix;
      this.statusBarIconBlack = blackPix;
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '状态栏图标加载失败：%{public}s', String(e));
      return false;
    }
  }

  private registerStatusBarListeners(): void {
    if (this.statusBarIconClickCb !== null) {
      return;
    }
    const iconCb = (event: emitter.EventData): void => {
      try {
        const data = event.data;
        if (data === undefined) {
          return;
        }
        const kind: string = String(data['iconClickType']);
        if (kind === 'leftClick') {
          nativeShell.statusBarClick();
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'statusBarIconClick 处理失败：%{public}s', String(e));
      }
    };
    const menuCb = (event: emitter.EventData): void => {
      try {
        const data = event.data;
        if (data === undefined) {
          return;
        }
        const code: string = String(data['menuCode']);
        hilog.info(DOMAIN, TAG, 'rightMenuClick menuCode=%{public}s', code);
        if (code.length > 0) {
          nativeShell.statusBarMenu(code);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'rightMenuClick 处理失败：%{public}s', String(e));
      }
    };
    try {
      statusBarManager.on('statusBarIconClick', iconCb);
      statusBarManager.on('rightMenuClick', menuCb);
      this.statusBarIconClickCb = iconCb;
      this.statusBarMenuClickCb = menuCb;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '状态栏事件监听失败：%{public}s', String(e));
    }
  }

  private unregisterStatusBarListeners(): void {
    try {
      if (this.statusBarIconClickCb !== null) {
        statusBarManager.off('statusBarIconClick', this.statusBarIconClickCb);
      }
      if (this.statusBarMenuClickCb !== null) {
        statusBarManager.off('rightMenuClick', this.statusBarMenuClickCb);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '注销状态栏事件失败：%{public}s', String(e));
    }
    this.statusBarIconClickCb = null;
    this.statusBarMenuClickCb = null;
  }

  private publishNotification(title: string, body: string): void {
    const ctx = HostBridge.getContext();
    if (ctx === null) {
      return;
    }
    const request: notificationManager.NotificationRequest = {
      id: 0,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: { title: title, text: body }
      }
    };
    notificationManager.publish(request).catch((err: BusinessError): void => {
      notificationManager.requestEnableNotification(ctx).then((): void => {
        notificationManager.publish(request).catch((e2: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, '通知发送失败：%{public}s', String(e2));
        });
      }).catch((e3: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, '通知授权失败：%{public}s', String(e3));
      });
    });
  }

  private playSystemSound(kind: string): void {
    const play = (player: systemSoundManager.SystemSoundPlayer): void => {
      const type: systemSoundManager.SystemSoundType =
        (kind === '0' || kind === '1') ? systemSoundManager.SystemSoundType.PHOTO_SHUTTER
          : systemSoundManager.SystemSoundType.VIDEO_RECORDING_END;
      player.play(type).catch((err: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, '系统音效播放失败：%{public}s', String(err));
      });
    };
    if (this.soundPlayer !== null) {
      play(this.soundPlayer);
      return;
    }
    systemSoundManager.createSystemSoundPlayer().then((player: systemSoundManager.SystemSoundPlayer | null): void => {
      if (player === null) {
        return;
      }
      this.soundPlayer = player;
      play(player);
    }).catch((err: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, '创建系统音效播放器失败：%{public}s', String(err));
    });
  }

  private onHostCommand(command: string): void {
    if (command.startsWith('keepawake\t')) {
      if (command === 'keepawake\t1') {
        this.keepAwakeCount++;
      } else if (this.keepAwakeCount > 0) {
        this.keepAwakeCount--;
      }
      const win = this.mainWindow;
      if (win !== null) {
        win.setWindowKeepScreenOn(this.keepAwakeCount > 0).catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, 'setWindowKeepScreenOn 失败：%{public}s', String(err));
        });
      }
      return;
    }
    if (command.startsWith('sound\t')) {
      const parts: string[] = command.split('\t');
      this.playSystemSound(parts.length > 1 ? parts[1] : '0');
      return;
    }
    if (command.startsWith('closeWindow\t')) {
      const parts: string[] = command.split('\t');
      const winId: string = parts.length > 1 ? parts[1] : '';
      if (winId.length > 0) {
        try {
          const sub = window.findWindow(`viva-win-${winId}`);
          sub.destroy().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, '关闭子窗口失败：%{public}s', String(err));
          });
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'findWindow 失败：%{public}s', String(e));
        }
      }
      return;
    }
    if (command.startsWith('notify\t')) {
      const parts: string[] = command.split('\t');
      const title: string = parts.length > 1 ? this.hostArg(parts, 1) : '';
      const body: string = parts.length > 2 ? this.hostArg(parts, 2) : '';
      this.publishNotification(title, body);
    }
  }

  /** 拿到应用主窗口，用来响应 Viva 自定义标题栏按钮 / 记录最大化状态。 */
  private bindMainWindow(): void {
    const ctx = this.getUIContext().getHostContext();
    if (ctx === undefined) {
      return;
    }
    window.getLastWindow(ctx).then((win: window.Window): void => {
      this.mainWindow = win;
      try {
        win.setWindowDecorVisible(false);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setWindowDecorVisible 失败：%{public}s', String(e));
      }
      try {
        win.setWindowTitleButtonVisible(false, false, false);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setWindowTitleButtonVisible 失败：%{public}s', String(e));
      }
      try {
        win.setWindowLayoutFullScreen(true);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setWindowLayoutFullScreen 失败：%{public}s', String(e));
      }
      try {
        win.setTitleAndDockHoverShown(false, false).catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, 'setTitleAndDockHoverShown 失败：%{public}s', String(err));
        });
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setTitleAndDockHoverShown 异常：%{public}s', String(e));
      }
      try {
        const status: window.WindowStatusType = win.getWindowStatus();
        this.windowMaximized = status === window.WindowStatusType.MAXIMIZE ||
          status === window.WindowStatusType.FULL_SCREEN;
        nativeShell.setMaximized(this.windowMaximized ? 1 : 0);
        nativeShell.setMinimized(status === window.WindowStatusType.MINIMIZE ? 1 : 0);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'getWindowStatus 失败：%{public}s', String(e));
      }
      try {
        win.on('windowStatusChange', (status: window.WindowStatusType): void => {
          const maximized: boolean = status === window.WindowStatusType.MAXIMIZE ||
            status === window.WindowStatusType.FULL_SCREEN;
          if (maximized !== this.windowMaximized) {
            this.windowMaximized = maximized;
            nativeShell.setMaximized(maximized ? 1 : 0);
          }
          nativeShell.setMinimized(status === window.WindowStatusType.MINIMIZE ? 1 : 0);
        });
      } catch (e) {
        hilog.warn(DOMAIN, TAG, '监听 windowStatusChange 失败：%{public}s', String(e));
      }
    }).catch((err: BusinessError): void => {
      hilog.warn(DOMAIN, TAG, 'getLastWindow 失败：%{public}s', String(err));
    });
  }

  /** Go（Viva 后端）请求的窗口操作：最小化 / 最大化切换 / 关闭 / 拖动。 */
  private onHostAction(action: string): void {
    if (action.startsWith('cmd:')) {
      this.onHostCommand(action.substring(4));
      return;
    }
    if (action.startsWith('win\t')) {
      const parts: string[] = action.split('\t');
      const winId: string = parts.length > 1 ? parts[1] : '';
      const act: string = parts.length > 2 ? parts[2] : '';
      if (winId.length === 0 || act.length === 0) {
        return;
      }
      if (act === 'move') {
        // startMoving 只能在触摸/鼠标回调里调用，延迟到下一个 Move 事件
        HostBridge.requestMove(winId);
        return;
      }
      let sub: window.Window | null = null;
      try {
        sub = window.findWindow(`viva-win-${winId}`);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'findWindow(%{public}s) 失败：%{public}s', winId, String(e));
        return;
      }
      if (sub !== null) {
        this.applyWindowAction(sub, act, false);
      }
      return;
    }
    if (action === 'move') {
      HostBridge.requestMove('0');
      return;
    }
    if (this.mainWindow !== null) {
      this.applyWindowAction(this.mainWindow, action, true);
    }
  }

  private applyWindowAction(win: window.Window, action: string, isMain: boolean): void {
    try {
      if (action === 'minimize') {
        win.minimize().catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, 'minimize 失败：%{public}s', String(err));
        });
      } else if (action === 'maximize') {
        if (isMain) {
          this.windowMaximized = true;
          nativeShell.setMaximized(1);
          win.maximize().catch((err: BusinessError): void => {
            this.windowMaximized = false;
            nativeShell.setMaximized(0);
            hilog.warn(DOMAIN, TAG, 'maximize 失败：%{public}s', String(err));
          });
          return;
        }
        let maxed = false;
        try {
          const st: window.WindowStatusType = win.getWindowStatus();
          maxed = st === window.WindowStatusType.MAXIMIZE || st === window.WindowStatusType.FULL_SCREEN;
        } catch (e) {
          maxed = false;
        }
        if (maxed) {
          win.recover().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'recover 失败：%{public}s', String(err));
          });
        } else {
          win.maximize().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'maximize 失败：%{public}s', String(err));
          });
        }
      } else if (action === 'recover') {
        if (isMain) {
          this.windowMaximized = false;
          nativeShell.setMaximized(0);
        }
        win.recover().catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, 'recover 失败：%{public}s', String(err));
        });
      } else if (action === 'move') {
        win.startMoving().catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, 'startMoving 失败：%{public}s', String(err));
        });
      } else if (action === 'hide') {
        if (isMain) {
          win.minimize().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, '主窗口收起到托盘失败：%{public}s', String(err));
          });
        }
      } else if (action === 'show') {
        if (isMain) {
          let minimized = false;
          try {
            minimized = win.getWindowStatus() === window.WindowStatusType.MINIMIZE;
          } catch (e4) {
            minimized = false;
          }
          if (minimized) {
            win.restore().catch((err: BusinessError): void => {
              hilog.warn(DOMAIN, TAG, '主窗口 restore 失败：%{public}s', String(err));
            });
          } else {
            win.showWindow().catch((err: BusinessError): void => {
              hilog.warn(DOMAIN, TAG, '主窗口 showWindow 失败：%{public}s', String(err));
            });
          }
        } else {
          win.showWindow().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'showWindow 失败：%{public}s', String(err));
          });
        }
      } else if (action === 'close') {
        if (!isMain) {
          win.destroy().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'destroy 子窗口失败：%{public}s', String(err));
          });
          return;
        }
        const ctx = HostBridge.getContext();
        if (ctx !== null) {
          ctx.terminateSelf().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'terminateSelf 失败：%{public}s', String(err));
            try {
              win.destroy().catch((e2: BusinessError): void => {
                hilog.warn(DOMAIN, TAG, 'destroy 失败：%{public}s', String(e2));
              });
            } catch (e3) {
              hilog.warn(DOMAIN, TAG, 'destroy 异常：%{public}s', String(e3));
            }
          });
        } else {
          win.destroy().catch((err: BusinessError): void => {
            hilog.warn(DOMAIN, TAG, 'destroy 失败：%{public}s', String(err));
          });
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '窗口操作 %{public}s 异常：%{public}s', action, String(e));
    }
  }

  /** 轮询 Go 侧的原生编辑框状态（Revision 变化才更新 ArkTS 状态）。 */
  private pollEditor(): void {
    if (this.runningSurface.length === 0) {
      return;
    }
    try {
      const meta: string = nativeShell.textInputMeta(0);
      const parts: string[] = meta.split(',');
      if (parts.length < 16) {
        return;
      }
      const rev: number = Number(parts[0]);
      if (rev === this.editorRev) {
        return;
      }
      this.editorRev = rev;
      const active: boolean = parts[1] === '1';
      const wasActive: boolean = this.editorActive;
      if (!active) {
        this.editorActive = false;
        return;
      }
      this.editorX = Number(parts[2]);
      this.editorY = Number(parts[3]);
      this.editorW = Number(parts[4]);
      this.editorH = Number(parts[5]);
      this.editorFontSize = Number(parts[6]);
      this.editorMultiline = parts[7] === '1';
      this.editorSecure = parts[8] === '1';
      this.editorHideNative = parts[9] === '1';
      this.editorSelStart = Number(parts[10]);
      this.editorSelEnd = Number(parts[11]);
      const argb: number = Number(parts[15]);
      const rgb: number = argb & 0xFFFFFF;
      let hex: string = rgb.toString(16);
      while (hex.length < 6) {
        hex = '0' + hex;
      }
      this.editorColor = '#' + hex;
      const bgArgb: number = parts.length > 16 ? Number(parts[16]) : 0;
      const bgRgb: number = bgArgb & 0xFFFFFF;
      let bgHex: string = bgRgb.toString(16);
      while (bgHex.length < 6) {
        bgHex = '0' + bgHex;
      }
      this.editorBgColor = '#' + bgHex;
      this.editorValue = nativeShell.textInputValue(0);
      this.editorActive = true;
      const start: number = this.editorSelStart;
      const end: number = this.editorSelEnd;
      if (!wasActive) {
        setTimeout((): void => {
          this.focusEditor();
        }, 30);
      }
      setTimeout((): void => {
        this.applyEditorSelection(start, end);
      }, 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'pollEditor 失败：%{public}s', String(e));
    }
  }

  private focusEditor(): void {
    if (!this.editorActive) {
      return;
    }
    try {
      this.getUIContext().getFocusController().requestFocus('vivaEditor');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'focusEditor 失败：%{public}s', JSON.stringify(e));
    }
  }

  private focusCanvas(): void {
    try {
      this.getUIContext().getFocusController().requestFocus('vivaCanvas');
    } catch (e) {
      // ignore
    }
  }

  private applyEditorSelection(start: number, end: number): void {
    if (!this.editorActive) {
      return;
    }
    try {
      if (this.editorMultiline) {
        this.editorAreaController.setTextSelection(start, end);
      } else {
        this.editorController.setTextSelection(start, end);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyEditorSelection 失败：%{public}s', JSON.stringify(e));
    }
  }

  private sendEditorChange(value: string, previewText: PreviewText | undefined,
    options: TextChangeOptions | undefined): void {
    let preview: string = '';
    let previewOffset: number = 0;
    if (previewText !== undefined) {
      preview = previewText.value;
      previewOffset = previewText.offset;
    }
    let start: number = value.length;
    let end: number = value.length;
    if (options !== undefined) {
      const rs = options.rangeAfter.start;
      const re = options.rangeAfter.end;
      if (rs !== undefined) {
        start = rs;
      }
      if (re !== undefined) {
        end = re;
      }
    }
    try {
      nativeShell.textInputEvent(0, value, start, end, preview, previewOffset, 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'textInputEvent 失败：%{public}s', JSON.stringify(e));
    }
  }

  private sendEditorSelection(start: number, end: number): void {
    try {
      nativeShell.textInputEvent(1, '', start, end, '', 0, 0);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'textInputEvent(selection) 失败：%{public}s', JSON.stringify(e));
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Stack() {
        ContentSlot(this.a11yContent)
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)
      XComponent({ type: XComponentType.SURFACE, controller: this.xController })
        .id('vivaCanvas')
        .width('100%')
        .height('100%')
        .focusable(true)
        .defaultFocus(true)
        .focusOnTouch(true)
        .onTouch((event: TouchEvent): void => {
          this.handleTouch(event);
        })
        .onMouse((event: MouseEvent): void => {
          this.handleMouse(event);
        })
        .onKeyEvent((event: KeyEvent): boolean => {
          if (!this.editorFocused) {
            this.handleKey(event);
          }
          return true;
        })
        .onAxisEvent((event: AxisEvent): void => {
          this.handleAxis(event);
        })

      if (this.editorActive) {
        if (this.editorMultiline) {
          TextArea({ text: this.editorValue, controller: this.editorAreaController })
            .id('vivaEditor')
            .position({ x: `${this.editorX}px`, y: `${this.editorY}px` })
            .width(`${this.editorW}px`)
            .height(`${this.editorH}px`)
            .fontSize(`${this.editorFontSize}px`)
            .fontColor(this.editorHideNative ? '#00000000' : this.editorColor)
            .backgroundColor('#00000000')
            .selectedBackgroundColor(this.editorHideNative ? '#00000000' : '#660078D7')
            .padding(0)
            .borderRadius(0)
            .onChange((value: string, previewText?: PreviewText, options?: TextChangeOptions): void => {
              this.sendEditorChange(value, previewText, options);
            })
            .onTextSelectionChange((start: number, end: number): void => {
              this.sendEditorSelection(start, end);
            })
            .onFocus((): void => {
              this.editorFocused = true;
            })
            .onBlur((): void => {
              this.editorFocused = false;
              this.focusCanvas();
            })
        } else {
          TextInput({ text: this.editorValue, controller: this.editorController })
            .id('vivaEditor')
            .position({ x: `${this.editorX}px`, y: `${this.editorY}px` })
            .width(`${this.editorW}px`)
            .height(`${this.editorH}px`)
            .fontSize(`${this.editorFontSize}px`)
            .fontColor(this.editorHideNative ? '#00000000' : this.editorColor)
            .backgroundColor('#00000000')
            .selectedBackgroundColor(this.editorHideNative ? '#00000000' : '#660078D7')
            .caretColor(this.editorHideNative ? '#00000000' : this.editorColor)
            .padding(0)
            .borderRadius(0)
            .type(this.editorSecure ? InputType.Password : InputType.Normal)
            .showPasswordIcon(false)
            .onChange((value: string, previewText?: PreviewText, options?: TextChangeOptions): void => {
              this.sendEditorChange(value, previewText, options);
            })
            .onTextSelectionChange((start: number, end: number): void => {
              this.sendEditorSelection(start, end);
            })
            .onFocus((): void => {
              this.editorFocused = true;
            })
            .onBlur((): void => {
              this.editorFocused = false;
              this.focusCanvas();
            })
        }
      }

    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }
}
