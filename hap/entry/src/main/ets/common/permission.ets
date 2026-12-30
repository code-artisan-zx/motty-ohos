/*
 * 公共目录读写权限的运行时申请。
 *
 *   ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY
 *   ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY
 *
 * 这两条是 user_grant + normal 级：module.json5 声明只是“可授予”，系统不会在访问
 * 目录时自动弹窗，必须主动 requestPermissionsFromUser，否则 relay(NCP 子进程，共享
 * 应用 UID) 按裸路径读写 /storage/Users/.../Documents|Download 会被拒。
 *
 * 申请失败只记日志、不阻断启动；已授权时再申请不会重复弹窗。
 */

import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-OHOS';

const RUNTIME_PERMS: Permissions[] = [
  'ohos.permission.READ_WRITE_DOCUMENTS_DIRECTORY' as Permissions,
  'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY' as Permissions,
];

export async function requestRuntimePermissions(ctx: common.UIAbilityContext): Promise<void> {
  let tokenId: number = -1;
  try {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    tokenId = info.appInfo.accessTokenId;
  } catch (error) {
    hilog.error(DOMAIN, TAG, 'PERM 取 tokenId 失败：%{public}s', JSON.stringify(error));
    return;
  }
  try {
    const atManager = abilityAccessCtrl.createAtManager();
    const pending: Permissions[] = [];
    for (const perm of RUNTIME_PERMS) {
      const state = await atManager.checkAccessToken(tokenId, perm);
      if (state !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        pending.push(perm);
      }
    }
    if (pending.length === 0) {
      return;
    }
    const res = await atManager.requestPermissionsFromUser(ctx, pending);
    hilog.info(DOMAIN, TAG, 'PERM 申请返回 %{public}s', JSON.stringify(res.authResults));
  } catch (error) {
    hilog.error(DOMAIN, TAG, 'PERM 申请异常：%{public}s', JSON.stringify(error));
  }
}
