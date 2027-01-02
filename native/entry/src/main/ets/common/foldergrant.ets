/*
 * 目录授权记忆：让“选过一次的目录”在应用重启后不用再选。
 *
 * 鸿蒙的授权生命周期：
 *   1) DocumentViewPicker 选目录拿到 URI，是临时授权（进程退出即失效）；
 *   2) persistPermission 把 URI 授权持久化（跨应用重启、设备重启有效，
 *      卸载 / 清除数据 / 系统撤销才失效）；
 *   3) 但持久化不等于自动生效：应用每次进程启动后，要用 activatePermission
 *      重新激活，访问才被允许。
 *
 * 所以选完目录后把 URI 记进 Preferences，EntryAbility.onCreate 时对记录的
 * URI 逐个校验（checkPersistentPermission）并重新激活；本地终端里的
 * `cd` 就能直接成功，不再弹授权卡片/系统选择器。
 */

import { common } from '@kit.AbilityKit';
import { fileShare } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xE0B1;
const TAG = 'VIVA-OHOS';
const STORE = 'viva_grants';
const KEY = 'dirs';
/** 记住的目录数上限：接口单次最多 500 条 policy，这里限量并在写入时去重。 */
const MAX_GRANTED = 64;

/** 一条已选目录的授权记录：uri 是持久化授权用的 URI，path 是真实路径。 */
export interface GrantedDir {
  uri: string;
  path: string;
}

function policyOf(uri: string): fileShare.PolicyInfo {
  const policy: fileShare.PolicyInfo = {
    uri: uri,
    operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
  };
  return policy;
}

function loadGranted(ctx: common.UIAbilityContext): GrantedDir[] {
  const dirs: GrantedDir[] = [];
  try {
    const opts: preferences.Options = { name: STORE };
    const prefs = preferences.getPreferencesSync(ctx, opts);
    const raw = prefs.getSync(KEY, '');
    if (typeof raw !== 'string' || raw.length === 0) {
      return dirs;
    }
    for (const line of raw.split('\n')) {
      if (line.length === 0) {
        continue;
      }
      const cut: number = line.indexOf('\t');
      const uri: string = cut >= 0 ? line.substring(0, cut) : line;
      const path: string = cut >= 0 ? line.substring(cut + 1) : '';
      if (uri.length > 0) {
        const item: GrantedDir = { uri: uri, path: path };
        dirs.push(item);
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, '读取授权目录记录失败：%{public}s', String(e));
  }
  return dirs;
}

function saveGranted(ctx: common.UIAbilityContext, dirs: GrantedDir[]): void {
  const lines: string[] = [];
  for (const dir of dirs) {
    lines.push(`${dir.uri}\t${dir.path}`);
  }
  try {
    const opts: preferences.Options = { name: STORE };
    const prefs = preferences.getPreferencesSync(ctx, opts);
    prefs.putSync(KEY, lines.join('\n'));
    prefs.flushSync();
  } catch (e) {
    hilog.warn(DOMAIN, TAG, '保存授权目录记录失败：%{public}s', String(e));
  }
}

/** 记住一个刚选中的目录（按 URI 去重，多了淘汰最早的）。 */
export function rememberGrantedDir(ctx: common.UIAbilityContext, uri: string, path: string): void {
  if (uri.length === 0) {
    return;
  }
  const kept: GrantedDir[] = [];
  for (const dir of loadGranted(ctx)) {
    if (dir.uri !== uri) {
      kept.push(dir);
    }
  }
  const item: GrantedDir = { uri: uri, path: path };
  kept.push(item);
  while (kept.length > MAX_GRANTED) {
    kept.shift();
  }
  saveGranted(ctx, kept);
  hilog.info(DOMAIN, TAG, '已记住授权目录 uri=%{public}s path=%{public}s', uri, path);
}

/**
 * 应用启动时重新激活记住的目录授权。校验不通过的条目（权限已被撤销、
 * URI 失效等）从记录里剔除，下次访问会重新走选择器；激活失败的保留，
 * 下次启动再试。
 */
export async function reactivateGrantedDirs(ctx: common.UIAbilityContext): Promise<void> {
  const dirs: GrantedDir[] = loadGranted(ctx);
  if (dirs.length === 0) {
    return;
  }
  let active: number = 0;
  const kept: GrantedDir[] = [];
  for (const dir of dirs) {
    let valid: boolean = true;
    try {
      const results: boolean[] = await fileShare.checkPersistentPermission([policyOf(dir.uri)]);
      valid = results.length > 0 && results[0];
    } catch (e) {
      // 校验接口不可用时按原样尝试激活。
      hilog.warn(DOMAIN, TAG, '校验授权目录失败：uri=%{public}s err=%{public}s', dir.uri, String(e));
    }
    if (!valid) {
      hilog.info(DOMAIN, TAG, '授权目录已失效，移除：uri=%{public}s', dir.uri);
      continue;
    }
    kept.push(dir);
    try {
      await fileShare.activatePermission([policyOf(dir.uri)]);
      active++;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '激活授权目录失败：uri=%{public}s err=%{public}s', dir.uri, String(e));
    }
  }
  if (kept.length !== dirs.length) {
    saveGranted(ctx, kept);
  }
  hilog.info(DOMAIN, TAG, '已激活授权目录 %{public}d/%{public}d 个', active, dirs.length);
}
