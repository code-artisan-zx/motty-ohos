import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { WindowCtl } from '../common/windowctl';
import { requestRuntimePermissions } from '../common/permission';
import { reactivatePersistedFolder } from '../common/foldergrant';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-OHOS';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    // 公共目录（文档/下载）读写权限是 user_grant：启动时申请一次（已授权不弹窗）。
    // 不 await，避免拖慢启动；失败只记日志。
    requestRuntimePermissions(this.context).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'requestRuntimePermissions failed: %{public}s', e.message);
    });
    // 重启后重新激活上次“授权目录”，否则同一路径会 Operation not permitted。
    reactivatePersistedFolder(this.context).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'reactivatePersistedFolder failed: %{public}s', e.message);
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onWindowStageCreate');
    // ArkWeb 内核预初始化：让内核加载与"解包前端 / 拉 Go relay / 启动 WASM"并行，
    // 缩短白屏。约束：必须在本进程 UI 线程、且在任何 Web 组件加载之前调用。
    try {
      webview.WebviewController.initializeWebEngine();
      hilog.info(DOMAIN, TAG, 'ArkWeb 内核预初始化完成');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'ArkWeb 内核预初始化失败（不影响功能）：%{public}s', JSON.stringify(e));
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, '加载页面失败：%{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, '页面加载完成');
      // 沉浸式窗口：隐藏系统标题栏、保留原生三键（须在 loadContent 之后调用）。
      try {
        const win: window.Window = windowStage.getMainWindowSync();
        WindowCtl.init(win, this.context);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'init window failed: %{public}s', JSON.stringify(e));
      }
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
  }
}
