import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { webview } from '@kit.ArkWeb';
import { BackendInfo, startBackend, stopBackend } from '../common/backend';
import { WindowCtl, RESERVE_KEY } from '../common/windowctl';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-OHOS';
/** 上次运行记录的主题（dark/light），用于启动遮罩与系统启动窗配色对齐。 */
const THEME_FILE = 'motty-theme';

function readSavedDark(filesDir: string): boolean | undefined {
  try {
    const p = `${filesDir}/${THEME_FILE}`;
    if (!fs.accessSync(p)) {
      return undefined;
    }
    const t: string = fs.readTextSync(p).trim();
    if (t === 'dark') {
      return true;
    }
    if (t === 'light') {
      return false;
    }
  } catch (e) {
    // 读不到就用默认
  }
  return undefined;
}

/** 页面阶段（同时用于显示）。 */
type Phase = 'starting' | 'ready' | 'failed';

/** 遮罩兜底时长：到点还没等到界面就强制撤，宁可露出半成品也不能一直盖着。 */
const SPLASH_FALLBACK_MS = 10000;
/** 轮询 canvas 是否已绘制的上限：40 × 150ms = 6s。 */
const READY_POLL_MAX = 40;

/** 暴露给页面的宿主桥（window.mottyHost.{startMove,toggleMaximize,setThemeDark}）。 */
class MottyHostProxy {
  startMove(): void {
    WindowCtl.startMove();
  }
  toggleMaximize(): void {
    WindowCtl.toggleMaximize();
  }
  setThemeDark(dark: boolean): void {
    WindowCtl.setThemeDark(dark);
  }
  pickFolder(): void {
    WindowCtl.pickFolder();
  }
}

@Entry
@Component
struct Index {
  @State private phase: Phase = 'starting';
  @State private bootStage: string = '正在启动本地服务…';
  @State private webUrl: string = '';
  @State private errorText: string = '';
  @State private webReady: boolean = false;
  @State private isDarkMode: boolean = true;

  private reserve: number = 0;
  private splashFallback: number = -1;
  private splashGone: boolean = false;
  private readyPollTimer: number = -1;
  private readyPollTries: number = 0;
  private booting: boolean = false;
  /** Web 组件是否已创建并绑定 controller（onPageEnd 后为 true）。绑定前调 runJavaScript 会同步抛错。 */
  private webBound: boolean = false;
  private controller: webview.WebviewController = new webview.WebviewController();
  private hostProxy: MottyHostProxy = new MottyHostProxy();

  /** 安全执行 JS：Web 未绑定直接跳过；同步抛错/异步失败都不让它冒泡成崩溃。 */
  private runJsSafe(js: string, tag: string): void {
    if (!this.webBound) {
      return;
    }
    try {
      this.controller.runJavaScript(js).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, '%{public}s failed: %{public}s', tag, err.message);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '%{public}s sync-throw: %{public}s', tag, JSON.stringify(e));
    }
  }

  private pushReserve(reserve: number): void {
    const js = `window.__mottyTitlebarTrailing=${reserve};window.dispatchEvent(new Event('resize'));`;
    this.runJsSafe(js, 'push reserve');
  }

  private dispatchResize(): void {
    const js = "window.dispatchEvent(new Event('resize'));";
    const fire = (): void => {
      this.runJsSafe(js, 'dispatch resize');
    };
    fire();
    setTimeout(fire, 120);
    setTimeout(fire, 400);
  }

  /**
   * 撤掉系统启动页（静态 Motty 图标），把屏幕交给应用自己的转圈遮罩。幂等。
   * 不撤的话系统图标会一直盖在遮罩上面，用户只看到一个静止图标、看不到动画。
   */
  private dismissStartWindow(reason: string): void {
    if (this.splashGone) {
      return;
    }
    this.splashGone = true;
    hilog.info(DOMAIN, TAG, '撤系统启动页：%{public}s', reason);
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      ctx.windowStage.removeStartingWindow().catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'removeStartingWindow failed: %{public}s', error.message);
      });
    } catch (error) {
      const e = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'removeStartingWindow exception: %{public}s', e.message);
    }
  }

  /** 遮罩兜底：到点强撤。 */
  private armSplashFallback(): void {
    if (this.splashFallback !== -1) {
      return;
    }
    this.splashFallback = setTimeout(() => {
      if (!this.webReady) {
        hilog.info(DOMAIN, TAG, '遮罩兜底撤除（%{public}dms 未就绪）', SPLASH_FALLBACK_MS);
        this.dismissWebMask('超时兜底');
      }
    }, SPLASH_FALLBACK_MS);
  }

  /** 撤掉遮罩（= 界面可用）。幂等。 */
  private dismissWebMask(reason: string): void {
    if (this.readyPollTimer !== -1) {
      clearInterval(this.readyPollTimer);
      this.readyPollTimer = -1;
    }
    if (this.webReady) {
      return;
    }
    this.webReady = true;
    hilog.info(DOMAIN, TAG, '撤遮罩：%{public}s', reason);
  }

  /**
   * 页面 load 完后轮询 canvas 是否已带尺寸（WASM 首屏绘制），是则撤遮罩。
   * Motty 是 WASM 全屏 canvas，出现带尺寸的 canvas 基本等同于工作台开始绘制。
   */
  private watchWebReady(): void {
    if (this.readyPollTimer !== -1) {
      return;
    }
    const script = "(function(){var c=document.querySelector('canvas');" +
      "return !!(c&&c.width>0&&c.height>0);})()";
    this.readyPollTimer = setInterval(() => {
      this.readyPollTries += 1;
      try {
        this.controller.runJavaScript(script).then((result: string) => {
          if (result === 'true') {
            this.dismissWebMask(`canvas 已绘制（第 ${this.readyPollTries} 次探测）`);
          } else if (this.readyPollTries >= READY_POLL_MAX) {
            this.dismissWebMask('canvas 轮询超时 6s');
          }
        }).catch(() => {
          if (this.readyPollTries >= READY_POLL_MAX) {
            this.dismissWebMask('canvas 轮询异常兜底');
          }
        });
      } catch (e) {
        if (this.readyPollTries >= READY_POLL_MAX) {
          this.dismissWebMask('canvas 轮询同步异常兜底');
        }
      }
    }, 150);
  }

  // 页面注入：初始 inset + 16ms 轮询器（排队动作 + 主题即时推送）。
  private injectScript(): string {
    return `window.__mottyTitlebarTrailing=${this.reserve};` +
      `(function(){if(window.__mottyActionPoller){return;}window.__mottyActionPoller=setInterval(function(){` +
      `try{var h=window.mottyHost;if(!h){return;}` +
      `var a=window.__mottyAction;if(a){window.__mottyAction=null;` +
      `if(a==='move'&&h.startMove){h.startMove();}else if(a==='max'&&h.toggleMaximize){h.toggleMaximize();}` +
      `else if(a==='pickfolder'&&h.pickFolder){h.pickFolder();}}` +
      `var t=window.__mottyThemeDark;` +
      `if(typeof t==='boolean'&&window.__mottyThemeSent!==t){window.__mottyThemeSent=t;` +
      `if(h.setThemeDark){h.setThemeDark(t);}}` +
      `}catch(e){}},16);})()`;
  }

  private async boot(): Promise<void> {
    if (this.booting || this.phase === 'ready') {
      return;
    }
    this.booting = true;
    this.phase = 'starting';
    this.bootStage = '正在启动本地服务…';
    this.errorText = '';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const info: BackendInfo = await startBackend(context);
      this.reserve = AppStorage.get<number>(RESERVE_KEY) ?? 0;
      this.webUrl = `http://127.0.0.1:${info.port}/full.html?token=${info.token}`;
      hilog.info(DOMAIN, TAG, 'Web 加载 %{public}s (reserve=%{public}d)', this.webUrl, this.reserve);
      this.bootStage = '正在加载界面…';
      this.phase = 'ready';
      this.armSplashFallback();
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      this.errorText = `启动失败：${msg}`;
      this.phase = 'failed';
      // 失败界面必须能看见：撤掉遮罩。
      this.webReady = true;
      hilog.error(DOMAIN, TAG, '%{public}s', this.errorText);
    } finally {
      this.booting = false;
    }
  }

  /** 选择并持久授权一个文件夹（方案 A：仅宿主层）。授权后需重开本地终端生效。 */
  aboutToAppear(): void {
    WindowCtl.setReserveListener((r: number): void => {
      this.reserve = r;
      this.pushReserve(r);
    });
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 用上次运行记录的 Motty 主题（默认深色）来决定启动遮罩配色，与 app 实际主题一致，
      // 避免"系统浅色 → 启动白屏 → app 深色"的割裂。
      const saved = readSavedDark(ctx.filesDir);
      this.isDarkMode = saved !== undefined ? saved : true;
    } catch (e) {
      // 取不到就按深色（Motty 默认深色）
      this.isDarkMode = true;
    }
    // 不阻塞首帧：同步返回让遮罩立刻渲染，boot 异步跑。
    this.boot().catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'boot failed: %{public}s', e.message);
    });
  }

  aboutToDisappear(): void {
    this.webBound = false;
    if (this.splashFallback !== -1) {
      clearTimeout(this.splashFallback);
      this.splashFallback = -1;
    }
    if (this.readyPollTimer !== -1) {
      clearInterval(this.readyPollTimer);
      this.readyPollTimer = -1;
    }
    WindowCtl.setReserveListener(null);
    WindowCtl.setGeometryListener(null);
    stopBackend();
  }

  /**
   * 启动遮罩：只有加载动画 + 文案，不画 logo（避免与系统启动页的图标两个渲染器
   * 各画一遍对不齐）。onAppear 是交接点：ArkUI 这一帧挂上后撤系统启动页，
   * 屏幕上立刻就是转圈，中间不露空白。
   */
  @Builder
  splashView() {
    Column({ space: 18 }) {
      LoadingProgress()
        .width(56)
        .height(56)
        .color(this.isDarkMode ? '#4DA3FF' : '#0A59F7')
      Text(this.bootStage)
        .fontSize(14)
        .fontColor(this.isDarkMode ? '#D4D6DC' : '#666870')
      Text('首次启动需要初始化资源，可能多等几秒')
        .fontSize(12)
        .fontColor(this.isDarkMode ? '#6E727C' : '#A8ABB2')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
    .transition(TransitionEffect.OPACITY.animation({ duration: 180, curve: Curve.EaseOut }))
    .onAppear(() => {
      // 稍等约两帧再撤系统启动页：确保遮罩这一帧已合成，撤掉后立刻是转圈、不露白。
      setTimeout(() => {
        this.dismissStartWindow('遮罩已上屏（加载动画可见）');
      }, 32);
    })
  }

  @Builder
  failureView() {
    Column() {
      Text(this.errorText)
        .fontSize(16)
        .padding(24)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.phase === 'failed') {
        this.failureView()
      } else if (this.webUrl.length > 0) {
        Web({ src: this.webUrl, controller: this.controller })
          .width('100%')
          .height('100%')
          .domStorageAccess(true)
          .javaScriptAccess(true)
          .javaScriptOnDocumentStart([{
            script: this.injectScript(),
            scriptRules: ['*']
          }])
          .javaScriptProxy({
            object: this.hostProxy,
            name: 'mottyHost',
            methodList: ['startMove', 'toggleMaximize', 'setThemeDark', 'pickFolder'],
            controller: this.controller
          })
          .onPageEnd(() => {
            // 到此刻 Web 已创建并绑定 controller，才可以安全 runJavaScript。
            this.webBound = true;
            WindowCtl.setGeometryListener((): void => {
              this.dispatchResize();
            });
            this.pushReserve(this.reserve);
            // 页面 load 完还不算界面可用（WASM 首屏在之后），轮询 canvas 出现再撤遮罩。
            this.watchWebReady();
          })
          .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
      }

      // 遮罩盖在最上层，跨「后端启动中 → Web 加载中」两个阶段都不卸载，
      // 转圈动画连续，不会因阶段切换重建组件而卡一下。
      if (!this.webReady && this.phase !== 'failed') {
        this.splashView()
      }

    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isDarkMode ? '#131416' : '#FFFFFF')
  }
}
