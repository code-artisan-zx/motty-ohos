import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { HostBridge } from '../common/hostbridge';
import nativeShell from 'libvivashell.so';

const DOMAIN = 0xE0B1;
const TAG = 'VIVA-OHOS';

type VivaWinSurfaceCallback = (kind: string, surfaceId: string, width: number, height: number) => void;

class VivaWinSurfaceController extends XComponentController {
  private cb: VivaWinSurfaceCallback | null = null;

  setCallback(cb: VivaWinSurfaceCallback): void {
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

@Entry
@Component
struct WindowView {
  private windowId: number = -1;
  private initWidth: number = 640;
  private initHeight: number = 480;
  private surfaceId: string = '';
  private attached: boolean = false;
  private surfaceW: number = 0;
  private surfaceH: number = 0;
  private xController: VivaWinSurfaceController = new VivaWinSurfaceController();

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
  private editorFocused: boolean = false;
  private editorTimer: number = -1;
  private editorController: TextInputController = new TextInputController();
  private editorAreaController: TextAreaController = new TextAreaController();

  aboutToAppear(): void {
    try {
      nativeShell.setScale(this.getUIContext().vp2px(1));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setScale 失败：%{public}s', String(e));
    }
    const desc: string = nativeShell.takeNextWindow();
    const parts: string[] = desc.split(',');
    if (parts.length >= 3) {
      this.windowId = Number(parts[0]);
      this.initWidth = Number(parts[1]);
      this.initHeight = Number(parts[2]);
    }
    this.xController.setCallback((kind: string, surfaceId: string, width: number, height: number): void => {
      if (kind === 'destroyed') {
        if (this.attached && this.windowId >= 0) {
          try {
            nativeShell.windowClosed(this.windowId);
          } catch (e) {
            // ignore
          }
        }
        this.attached = false;
        return;
      }
      this.onSurface(kind, surfaceId, width, height);
    });
    this.editorTimer = setInterval((): void => {
      this.pollEditor();
    }, 50);
  }

  aboutToDisappear(): void {
    if (this.editorTimer !== -1) {
      clearInterval(this.editorTimer);
      this.editorTimer = -1;
    }
  }

  private onSurface(kind: string, surfaceId: string, width: number, height: number): void {
    if (this.windowId < 0) {
      return;
    }
    let w: number = width;
    let h: number = height;
    if (w <= 0 || h <= 0) {
      w = this.initWidth;
      h = this.initHeight;
    }
    if (kind === 'changed' && this.attached && surfaceId === this.surfaceId) {
      if (w !== this.surfaceW || h !== this.surfaceH) {
        try {
          nativeShell.resize(w, h, this.windowId);
          this.surfaceW = w;
          this.surfaceH = h;
        } catch (e) {
          hilog.warn(DOMAIN, TAG, '子窗口 resize 失败：%{public}s', String(e));
        }
      }
      return;
    }
    if (this.attached) {
      return;
    }
    try {
      nativeShell.attachWindowSurface(this.windowId, surfaceId, w, h);
      this.attached = true;
      this.surfaceId = surfaceId;
      this.surfaceW = w;
      this.surfaceH = h;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'attachWindowSurface 失败：%{public}s', String(e));
    }
  }

  private modsOf(event: MouseEvent | TouchEvent | KeyEvent): number {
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
      // ignore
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

  private mouseButton(button: MouseButton): number {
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

  private forwardPointer(x: number, y: number, kind: number, button: number, device: number,
    mods: number, pointerId: number, screenX: number, screenY: number): void {
    if (this.windowId < 0) {
      return;
    }
    try {
      const ui = this.getUIContext();
      nativeShell.pointerEx(ui.vp2px(x), ui.vp2px(y), kind, button, device, mods,
        pointerId, ui.vp2px(screenX), ui.vp2px(screenY), this.windowId);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '子窗口 pointerEx 失败：%{public}s', String(e));
    }
  }

  private tryPendingMove(): boolean {
    if (this.windowId < 0) {
      return false;
    }
    const id: string = String(this.windowId);
    if (!HostBridge.takePendingMove(id)) {
      return false;
    }
    try {
      const sub = window.findWindow(`viva-win-${id}`);
      try {
        sub.startMoving().catch((err: BusinessError): void => {
          hilog.warn(DOMAIN, TAG, '子窗口 startMoving 失败：%{public}s', String(err));
          HostBridge.requestMove(id);
        });
      } catch (e2) {
        hilog.warn(DOMAIN, TAG, '子窗口 startMoving 异常：%{public}s', String(e2));
        HostBridge.requestMove(id);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '子窗口 findWindow 失败：%{public}s', String(e));
      HostBridge.requestMove(id);
    }
    return true;
  }

  private handleMouse(event: MouseEvent): void {
    if (event.action === MouseAction.Move && this.tryPendingMove()) {
      return;
    }
    if (event.action === MouseAction.Release || event.action === MouseAction.CANCEL) {
      HostBridge.clearPendingMove(String(this.windowId));
    }
    let kind = 1;
    if (event.action === MouseAction.Press) {
      kind = 0;
    } else if (event.action === MouseAction.Release) {
      kind = 2;
    } else if (event.action === MouseAction.LEAVE_WINDOW) {
      kind = 3;
    }
    if (event.action === MouseAction.CANCEL) {
      this.forwardPointer(event.x, event.y, 4, 0, 0, this.modsOf(event), 0, event.displayX, event.displayY);
      return;
    }
    this.forwardPointer(event.x, event.y, kind, this.mouseButton(event.button), 0,
      this.modsOf(event), 0, event.displayX, event.displayY);
  }

  private handleTouch(event: TouchEvent): void {
    if (event.type === TouchType.Move && this.tryPendingMove()) {
      return;
    }
    if (event.type === TouchType.Down || event.type === TouchType.Up || event.type === TouchType.Cancel) {
      HostBridge.clearPendingMove(String(this.windowId));
    }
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
    this.forwardPointer(touch.x, touch.y, kind, button, device, this.modsOf(event),
      touch.id, touch.displayX, touch.displayY);
  }

  private handleKey(event: KeyEvent): void {
    try {
      event.stopPropagation();
    } catch (e0) {
      // ignore
    }
    if (this.windowId < 0) {
      return;
    }
    try {
      const pressed = event.type === KeyType.Down ? 1 : 0;
      let mods = this.modsOf(event);
      if (event.metaKey === 1) {
        mods |= 8;
      }
      const unicode = event.unicode !== undefined ? event.unicode : 0;
      const caps = event.isCapsLockOn === true ? 1 : 0;
      const num = event.isNumLockOn === true ? 1 : 0;
      const scroll = event.isScrollLockOn === true ? 1 : 0;
      nativeShell.key(pressed, event.keyCode, mods, unicode, caps, num, scroll, this.windowId);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '子窗口 key 失败：%{public}s', String(e));
    }
  }

  private handleAxis(event: AxisEvent): void {
    if (this.windowId < 0) {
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
      nativeShell.scroll(ui.vp2px(event.x), ui.vp2px(event.y), dx, dy, 0, precise, 0, this.windowId);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '子窗口 scroll 失败：%{public}s', String(e));
    }
  }

  private pollEditor(): void {
    if (this.windowId < 0) {
      return;
    }
    try {
      const meta: string = nativeShell.textInputMeta(this.windowId);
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
      this.editorValue = nativeShell.textInputValue(this.windowId);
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
      hilog.warn(DOMAIN, TAG, '子窗口 pollEditor 失败：%{public}s', String(e));
    }
  }

  private focusEditor(): void {
    if (!this.editorActive) {
      return;
    }
    try {
      this.getUIContext().getFocusController().requestFocus(`vivaEditor-${this.windowId}`);
    } catch (e) {
      // ignore
    }
  }

  private focusCanvas(): void {
    try {
      this.getUIContext().getFocusController().requestFocus(`vivaCanvas-${this.windowId}`);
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
      // ignore
    }
  }

  private sendEditorChange(value: string, previewText: PreviewText | undefined,
    options: TextChangeOptions | undefined): void {
    let preview = '';
    let previewOffset = 0;
    if (previewText !== undefined) {
      preview = previewText.value;
      previewOffset = previewText.offset;
    }
    let start = value.length;
    let end = value.length;
    if (options !== undefined) {
      if (options.rangeAfter.start !== undefined) {
        start = options.rangeAfter.start;
      }
      if (options.rangeAfter.end !== undefined) {
        end = options.rangeAfter.end;
      }
    }
    try {
      nativeShell.textInputEvent(0, value, start, end, preview, previewOffset, this.windowId);
    } catch (e) {
      // ignore
    }
  }

  private sendEditorSelection(start: number, end: number): void {
    try {
      nativeShell.textInputEvent(1, '', start, end, '', 0, this.windowId);
    } catch (e) {
      // ignore
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      XComponent({ type: XComponentType.SURFACE, controller: this.xController })
        .id(`vivaCanvas-${this.windowId}`)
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
            .id(`vivaEditor-${this.windowId}`)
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
            .id(`vivaEditor-${this.windowId}`)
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
