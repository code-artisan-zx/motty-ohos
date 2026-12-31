/*
 * motty-ohos · 后端生命周期与前端资源准备。
 *
 * 页面只关心三件事：现在什么状态、能不能加载 Web、失败原因是什么。
 * 启动流程、rawfile 解包、端口探测、健康检查都收这里。
 *
 * 与同类项目的两个关键点相同：
 *   1. WASM 工作台的相对路径要求 ArkWeb 从 http://127.0.0.1:<port>/ 这个源加载，
 *      而 relay 的静态目录只能吃文件系统路径 → rawfile 里的 webui.zip 首次启动解到
 *      filesDir 下按版本号分目录的位置。
 *   2. 固定端口（保证 origin 稳定 → 浏览器存储的设置不丢），先探测再启动。
 */

import mottyshell from 'libmottyshell.so';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { socket, http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0xD0B1;
const TAG = 'MOTTY-OHOS';

/** 随包 WASM 工作台产物的版本号：换产物必须 bump（解包判据 + 目录名）。 */
const WEB_VERSION: string = 'v10';
/** rawfile 下前端压缩包的名字（zip 内根目录即 full.html / motty-full.wasm …）。 */
const WEB_ARCHIVE: string = 'webui.zip';

/** 固定回环端口组（与 cpp/motty_relay_entry.h 一致）。 */
const PINNED_PORTS: Array<number> = [38940, 38941, 38942];

export interface BackendInfo {
  /** 中继实际监听的端口。 */
  port: number;
  /** 中继状态根目录。 */
  dataDir: string;
  /** WASM 工作台目录（作为 -static 传给中继）。 */
  webDir: string;
  /** 本次会话随机生成的访问令牌（relay 的 -token）。 */
  token: string;
}

/** 中继状态根目录。 */
export function dataDirOf(context: common.Context): string {
  return `${context.filesDir}/motty`;
}

/** WASM 工作台目录（按版本号分目录）。 */
function webDirOf(context: common.Context): string {
  return `${context.filesDir}/motty-webui/${WEB_VERSION}`;
}

/** 建目录：先判断再建（recursion=true 不等于 mkdir -p 的幂等语义，沿用同类项目经验）。 */
function ensureDir(dir: string, what: string): void {
  if (fs.accessSync(dir)) {
    return;
  }
  fs.mkdirSync(dir, true);
  hilog.info(DOMAIN, TAG, '已创建 %{public}s：%{public}s', what, dir);
}

function removeDirIfExists(dir: string): void {
  if (fs.accessSync(dir)) {
    fs.rmdirSync(dir);
  }
}

/** 清理旧版本前端产物目录（只删形状明确的 v<数字> 与 *.unpacking 残骸）。 */
function pruneOldWebVersions(webDir: string): void {
  const cut = webDir.lastIndexOf('/');
  if (cut <= 0) {
    return;
  }
  const parent = webDir.substring(0, cut);
  const keep = webDir.substring(cut + 1);
  if (!fs.accessSync(parent)) {
    return;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(parent);
  } catch (err) {
    hilog.warn(DOMAIN, TAG, '列前端产物目录失败，跳过清理：%{public}s', JSON.stringify(err));
    return;
  }
  for (const name of names) {
    if (name === keep) {
      continue;
    }
    const isVersionDir = /^v\d+$/.test(name);
    const isUnpackingLeftover = name.endsWith('.unpacking');
    if (!isVersionDir && !isUnpackingLeftover) {
      continue;
    }
    try {
      removeDirIfExists(`${parent}/${name}`);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '清理旧前端产物失败（不影响启动）：%{public}s', `${parent}/${name}`);
    }
  }
}

/** 把 rawfile 里的工作台 zip 解到文件系统，返回目录。已解过就跳过。 */
async function ensureWebAssets(context: common.Context, dataDir: string, webDir: string): Promise<string> {
  const marker = `${webDir}/full.html`;
  if (fs.accessSync(marker)) {
    pruneOldWebVersions(webDir);
    return webDir;
  }

  removeDirIfExists(webDir);
  hilog.info(DOMAIN, TAG, '解包 WASM 工作台到 %{public}s', webDir);

  const zipPath = `${dataDir}/${WEB_ARCHIVE}`;
  const bytes: Uint8Array = await context.resourceManager.getRawFileContent(WEB_ARCHIVE);
  const zipFile = fs.openSync(zipPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(zipFile.fd, bytes.buffer);
  } finally {
    fs.closeSync(zipFile);
  }

  const tmpDir = `${webDir}.unpacking`;
  removeDirIfExists(tmpDir);
  fs.mkdirSync(tmpDir, true);
  await zlib.decompressFile(zipPath, tmpDir);

  if (!fs.accessSync(`${tmpDir}/full.html`)) {
    removeDirIfExists(tmpDir);
    throw new Error(`WASM 工作台缺少 full.html：${tmpDir}/full.html`);
  }
  ensureDir(webDir.substring(0, webDir.lastIndexOf('/')), '工作台父目录');
  fs.renameSync(tmpDir, webDir);
  pruneOldWebVersions(webDir);
  return webDir;
}

/** 读取子进程日志尾部（Go 的 log.* 通过 fdList 重定向到这里），用于失败诊断。 */
function readChildLogTail(dataDir: string): string {
  const p = `${dataDir}/relay-child.log`;
  try {
    if (!fs.accessSync(p)) {
      return '';
    }
    const raw: string = fs.readTextSync(p);
    if (raw.length === 0) {
      return '';
    }
    return raw.length > 1200 ? raw.substring(raw.length - 1200) : raw;
  } catch (e) {
    return '';
  }
}

/** 探测 127.0.0.1:<port> 是否空闲（连不上=空闲）。 */
async function isPortFree(port: number): Promise<boolean> {
  const tcp = socket.constructTCPSocketInstance();
  let busy = false;
  let settled = false;
  const done = (): void => {
    if (!settled) {
      settled = true;
    }
    try {
      tcp.off('connect');
      tcp.off('error');
      tcp.close();
    } catch (e) {
      // ignore
    }
  };
  return new Promise<boolean>((resolve: (free: boolean) => void): void => {
    tcp.on('connect', (): void => {
      busy = true;
      done();
      resolve(false);
    });
    tcp.on('error', (): void => {
      done();
      resolve(true);
    });
    tcp.connect({ address: { address: '127.0.0.1', port: port }, timeout: 400 })
      .then((): void => {
        if (!settled) {
          busy = true;
          done();
          resolve(false);
        }
      })
      .catch((): void => {
        if (!settled) {
          done();
          resolve(true);
        }
      });
    setTimeout((): void => {
      if (!settled) {
        done();
        resolve(!busy);
      }
    }, 600);
  });
}

/** 选端口：优先固定端口，全被占才用兜底端口。 */
async function pickPort(): Promise<number> {
  for (let i = 0; i < PINNED_PORTS.length; i++) {
    const candidate = PINNED_PORTS[i];
    if (await isPortFree(candidate)) {
      return candidate;
    }
  }
  // 都被占：退回一个固定兜底端口（仍然固定，避免 origin 漂移）
  return PINNED_PORTS[0];
}

/** 生成 32 字节随机 token 的十六进制串。 */
function makeToken(): string {
  const rand = cryptoFramework.createRandom();
  const blob = rand.generateRandomSync(32);
  const data: Uint8Array = blob.data;
  let hex = '';
  for (let i = 0; i < data.length; i++) {
    hex += data[i].toString(16).padStart(2, '0');
  }
  return hex;
}

/** 轮询 /healthz 直到中继就绪（最多 ~6s）。 */
async function waitHealthy(port: number): Promise<boolean> {
  const url = `http://127.0.0.1:${port}/healthz`;
  for (let attempt = 0; attempt < 20; attempt++) {
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 800,
        readTimeout: 800,
      });
      if (resp.responseCode === 200) {
        req.destroy();
        return true;
      }
    } catch (e) {
      // 还没起来，继续等
    }
    req.destroy();
    await new Promise<void>((resolve: () => void): void => {
      setTimeout(() => resolve(), 300);
    });
  }
  return false;
}

/** 启动中继（NCP 子进程）并等它 /healthz 就绪。 */
export async function startBackend(context: common.Context): Promise<BackendInfo> {
  const dataDir = dataDirOf(context);
  ensureDir(dataDir, '数据目录');

  const abi: number = mottyshell.abiVersion();
  if (abi !== 1) {
    throw new Error(`NAPI 桥 ABI 版本不匹配：期望 1，实际 ${abi}`);
  }

  const webDir: string = await ensureWebAssets(context, dataDir, webDirOf(context));
  const port: number = await pickPort();
  const token: string = makeToken();

  hilog.info(DOMAIN, TAG, '拉起 motty-relay：port=%{public}d dataDir=%{public}s webDir=%{public}s',
    port, dataDir, webDir);
  mottyshell.startRelay(dataDir, webDir, port, token);

  const ok: boolean = await waitHealthy(port);
  if (!ok) {
    const err: string = mottyshell.lastError();
    const childLog: string = readChildLogTail(dataDir);
    throw new Error(
      `motty-relay 未就绪（port=${port}）${err.length > 0 ? '：' + err : ''}` +
      `${childLog.length > 0 ? ' | child.log: ' + childLog : ' | (no child.log)'}`);
  }
  hilog.info(DOMAIN, TAG, 'motty-relay 就绪，端口 %{public}d', port);
  return { port: port, dataDir: dataDir, webDir: webDir, token: token };
}

/** 终止中继子进程。 */
export function stopBackend(): number {
  return mottyshell.stopRelay();
}

/** 当前子进程 pid（未启动为 0）。 */
export function backendPid(): number {
  return mottyshell.pid();
}
