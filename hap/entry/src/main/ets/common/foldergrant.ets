/*
 * 公共目录之外的“按目录持久授权”（方案 A，仅宿主层）。
 *
 * 三方应用沙箱默认只能进 文档/下载 等公共目录。想进用户其它目录（如
 * /storage/Users/currentUser/IDEProjects），正规做法是：
 *   1) DocumentViewPicker 以 FOLDER 模式让用户选一个目录，拿到其 URI；
 *   2) fileshare.persistPermission 持久化该 URI 的读写授权（需 FILE_ACCESS_PERSIST）；
 *   3) 之后每次进程启动 fileshare.activatePermission 重新激活（重启后授权会失效）。
 *
 * 授权到的真实路径写入 <filesDir>/motty/shell-dir，relay 的本地终端会把它当作
 * shell 的起始目录（见 work/cmd/motty-relay serveShell / pickAuthorizedShellDir）。
 */

import { picker, fileUri, fileShare, fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-OHOS';
const DIR_FILE = 'shell-dir';       // relay 读取：授权到的真实路径
const URI_FILE = 'shell-dir-uri';   // 本模块用：URI，供下次启动 activate

function mottyDir(filesDir: string): string {
  const dir = `${filesDir}/motty`;
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
  } catch (e) {
    // 已存在或并发创建，忽略
  }
  return dir;
}

function writeText(path: string, text: string): void {
  const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f);
  }
}

function readText(path: string): string {
  try {
    if (!fs.accessSync(path)) {
      return '';
    }
    return fs.readTextSync(path).trim();
  } catch (e) {
    return '';
  }
}

function policyOf(uri: string): fileShare.PolicyInfo {
  return {
    uri: uri,
    operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
  };
}

/**
 * 让用户选一个文件夹并持久授权，返回真实路径（失败返回空串）。
 * 成功后把路径写到 <filesDir>/motty/shell-dir，下次打开本地终端即以此为起始目录。
 */
export async function pickAndPersistFolder(ctx: common.UIAbilityContext): Promise<string> {
  try {
    const viewPicker = new picker.DocumentViewPicker(ctx);
    const options = new picker.DocumentSelectOptions();
    options.selectMode = picker.DocumentSelectMode.FOLDER;
    options.maxSelectNumber = 1;
    const uris = await viewPicker.select(options);
    if (!uris || uris.length === 0) {
      return '';
    }
    const uri = uris[0];
    const path = new fileUri.FileUri(uri).path;
    await fileShare.persistPermission([policyOf(uri)]);
    await fileShare.activatePermission([policyOf(uri)]);
    const dir = mottyDir(ctx.filesDir);
    writeText(`${dir}/${URI_FILE}`, uri);
    writeText(`${dir}/${DIR_FILE}`, path);
    hilog.info(DOMAIN, TAG, '授权目录：uri=%{public}s path=%{public}s', uri, path);
    return path;
  } catch (error) {
    hilog.error(DOMAIN, TAG, '授权目录失败：%{public}s', JSON.stringify(error));
    return '';
  }
}

/** 启动时重新激活上次持久授权的目录（重启后需重新 activate）。失败只记日志。 */
export async function reactivatePersistedFolder(ctx: common.UIAbilityContext): Promise<void> {
  try {
    const uri = readText(`${mottyDir(ctx.filesDir)}/${URI_FILE}`);
    if (uri.length === 0) {
      return;
    }
    await fileShare.activatePermission([policyOf(uri)]);
    hilog.info(DOMAIN, TAG, '已重新激活授权目录 uri=%{public}s', uri);
  } catch (error) {
    hilog.warn(DOMAIN, TAG, '重新激活授权目录失败：%{public}s', JSON.stringify(error));
  }
}

/** 当前授权目录（供 UI 显示）。 */
export function currentAuthorizedDir(filesDir: string): string {
  return readText(`${filesDir}/motty/${DIR_FILE}`);
}
