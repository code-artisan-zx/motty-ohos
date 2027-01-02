import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

/**
 * 宿主能力桥：EntryAbility 在 onCreate 时把 UIAbilityContext 存进来，
 * Index 页面的 host 请求（文件选择、剪贴板/偏好、通知、startAbility）从这里取用。
 */
export class HostBridge {
  private static ctx: common.UIAbilityContext | null = null;
  private static stage: window.WindowStage | null = null;
  // 最近一次 Go 请求拖动（startMoving 必须在触摸回调里调用，先记下来等下一个 Move 事件）
  private static pendingMove: string = '';

  static setContext(ctx: common.UIAbilityContext): void {
    HostBridge.ctx = ctx;
  }

  static requestMove(winId: string): void {
    HostBridge.pendingMove = winId;
  }

  static takePendingMove(winId: string): boolean {
    if (HostBridge.pendingMove === winId) {
      HostBridge.pendingMove = '';
      return true;
    }
    return false;
  }

  static clearPendingMove(winId: string): void {
    if (HostBridge.pendingMove === winId) {
      HostBridge.pendingMove = '';
    }
  }

  static getContext(): common.UIAbilityContext | null {
    return HostBridge.ctx;
  }

  static setWindowStage(stage: window.WindowStage): void {
    HostBridge.stage = stage;
  }

  static getWindowStage(): window.WindowStage | null {
    return HostBridge.stage;
  }
}
