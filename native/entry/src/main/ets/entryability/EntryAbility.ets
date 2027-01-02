import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import nativeShell from 'libvivashell.so';
import { HostBridge } from '../common/hostbridge';
import { reactivateGrantedDirs } from '../common/foldergrant';

const DOMAIN = 0xE0B1;
const TAG = 'VIVA-OHOS';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onCreate');
    HostBridge.setContext(this.context);
    this.pushAppearance(this.context.config.colorMode);
    // 重新激活之前选过并持久化的目录授权，让本地终端重启后直接可访问。
    reactivateGrantedDirs(this.context).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, '重新激活授权目录失败：%{public}s', String(e));
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    this.pushAppearance(newConfig.colorMode);
  }

  private pushAppearance(mode: number | undefined): void {
    const dark = mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK ? 1 : 0;
    try {
      nativeShell.setAppearance(dark);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setAppearance 失败：%{public}s', String(e));
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onWindowStageCreate');
    HostBridge.setWindowStage(windowStage);
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, '加载页面失败：%{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, '页面加载完成');
      this.requestClipboardPermission();
    });
  }

  private requestClipboardPermission(): void {
    const permissions: Permissions[] = ['ohos.permission.READ_PASTEBOARD'];
    try {
      const at = abilityAccessCtrl.createAtManager();
      at.requestPermissionsFromUser(this.context, permissions).then((result) => {
        hilog.info(DOMAIN, TAG, 'READ_PASTEBOARD 授权结果：%{public}s', JSON.stringify(result.authResults));
      }).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, '申请 READ_PASTEBOARD 失败：%{public}s', String(err));
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '申请 READ_PASTEBOARD 异常：%{public}s', String(e));
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'EntryAbility onDestroy');
  }
}
