import native from 'libeffectcraft.so';
import { common } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { i18n } from '@kit.LocalizationKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display } from '@kit.ArkUI';
import { inputMethod } from '@kit.IMEKit';
import { SYSTEM_THEME_DARK, SYSTEM_THEME_LIGHT } from '../SystemTheme';

// Mirrors the Rust `Config` deserialized in native/rust/src/lib.rs.
class NativeConfig {
  files: string;
  documents: string;
  scale: number;
  language: string;
  systemLocale: string;
  displayP3: boolean;
  systemTheme: string;
  fullscreen: boolean;
  deviceType: string;
  widthVp: number;
  constructor(files: string, documents: string, scale: number, language: string, systemLocale: string,
              displayP3: boolean, systemTheme: string, fullscreen: boolean, deviceType: string, widthVp: number) {
    this.files = files;
    this.documents = documents;
    this.scale = scale;
    this.language = language;
    this.systemLocale = systemLocale;
    this.displayP3 = displayP3;
    this.systemTheme = systemTheme;
    this.fullscreen = fullscreen;
    this.deviceType = deviceType;
    this.widthVp = widthVp;
  }
}

/**
 * 系统语言的完整 BCP-47 标签（如 `zh-Hans-CN`）：Rust 侧用它决定界面语言，也据此挑中文字体。
 * getSystemLocale 在个别设备上可能不可用，退回只带语言的 getSystemLanguage。
 */
function systemLocaleTag(): string {
  try {
    const locale = i18n.System.getSystemLocale();
    if (locale && locale.length > 0) {
      return locale;
    }
  } catch (error) {
    console.info(`System locale unavailable: ${(error as Error).message}`);
  }
  return i18n.System.getSystemLanguage();
}

/**
 * 对文件名或 file:// URI 里的百分号（%xx）解码，得到真实可读名（如 文档1）。
 * filmcraft 用回传路径的末段（file_stem）作文档标题，若不先解码，标题/信息页/最近列表
 * 会显示原始百分号串（%E6%96%87…）。
 * - 含 `://`（完整 URI）：只解码各路径段，保留 scheme 与分隔符。
 * - 其余（裸文件名）：整体解码。
 * 解码失败则原样返回，绝不影响原值。
 */
function percentDecodeName(s: string): string {
  if (!s || s.length === 0) { return s; }
  try {
    if (s.includes('://')) {
      const parts = s.split('/');
      for (let i = 1; i < parts.length; i++) { parts[i] = decodeURIComponent(parts[i]); }
      return parts.join('/');
    }
    return decodeURIComponent(s);
  } catch (error) {
    return s;
  }
}

/**
 * 把 file:// URI 各路径段重新百分号编码（保留 scheme 与分隔符），用于把「解码后的名」
 * 还原成 picker 原始 URI 形式，供 fileIo.openSync 打开写入（兜底：若解码形式打不开则用此）。
 */
function percentEncodePath(uri: string): string {
  try {
    const parts = uri.split('/');
    for (let i = 1; i < parts.length; i++) { parts[i] = encodeURIComponent(parts[i]); }
    return parts.join('/');
  } catch (error) {
    return uri;
  }
}

class NativeMessage { kind: string = ''; text: string = ''; }

/** `pick_save_as` 的 text 是 JSON：{ filter, exts, name }；其余保存 kinds 直接就是文件名。 */
interface SaveAsRequest {
  name?: string;
  filter?: string;
}

@Entry
@Component
struct Index {
  @State private failure: string = '';
  @State private initialized: boolean = false;
  @State private startupVisible: boolean = true;
  @State private startupOpacity: number = 1;
  private alive: boolean = false;
  private generation: number = 0;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  @State private deviceScale: number = 1;
  // 中文输入法（与 DeckCraft / GridCraft 同一修法）：官方「自定义编辑框」方案要求
  // attach 前先有一个获焦的 ArkUI 编辑组件（XComponent 原生表面不算），
  // 且监听器必须在 attach 成功之后注册（否则 12800009）。
  private imeController: inputMethod.InputMethodController | undefined = undefined;
  private imeAttached: boolean = false;
  private imeShown: boolean = false;
  private imeInComposition: boolean = false;
  // 硬件键盘修饰键状态（总纲 §68）：IME 锚点/画布持焦期间 onKeyEvent 会截获
  // 硬件事件；修饰键自身也被截获，需自行跟踪（getModifierKeyState 部分 SDK 不可用）。
  private keyCtrl: boolean = false;
  private keyShift: boolean = false;
  private keyAlt: boolean = false;
  private imeBound: boolean = false;
  private imeWanted: boolean = false;
  // 引擎命令自测（诊断）：由 EntryAbility 经 want 参数 ecTest 触发，首帧后逐条 native.command()。
  private ecTestRunning: boolean = false;

  aboutToAppear(): void {
    console.info('EffectCraft native page appearing');
    this.alive = true;
    this.generation++;
    this.initializeHost(this.generation);
    // 启动兜底：遮罩盖在 XComponent 之上，若首帧通知因任何原因没到，它会永久遮住原生画面
    // （表现为满屏漆黑）。到点必须揭开。
    setTimeout((): void => { this.hideStartup(); }, 4000);
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.generation++;
    this.initialized = false;
    native.active(false);
  }

  private async initializeHost(generation: number): Promise<void> {
    try {
      let scale: number = this.getUIContext().vp2px(1);
      this.deviceScale = scale;
      let systemTheme = AppStorage.get<string>('effectcraftSystemTheme') ?? '';
      if (systemTheme !== SYSTEM_THEME_DARK && systemTheme !== SYSTEM_THEME_LIGHT) {
        systemTheme = '';
      }
      const filesDir = this.context.filesDir;
      const documents = filesDir + '/Documents';
      try { fileIo.mkdirSync(documents, true); } catch (e) { /* exists */ }
      native.init(JSON.stringify(new NativeConfig(
          filesDir, documents, scale, i18n.System.getSystemLanguage(), systemLocaleTag(), false, systemTheme,
          false, deviceInfo.deviceType, this.getUIContext().px2vp(display.getDefaultDisplaySync().width))),
        (id: number, message: string, data: ArrayBuffer): void => { this.receive(id, message, data); });
      this.initialized = true;
      this.failure = '';
      // A file launched from the system shares its URI through onNewWant.
      const want = AppStorage.get<string>('effectcraftOpenWant');
      if (want && want.length > 0) {
        AppStorage.setOrCreate('effectcraftOpenWant', '');
        this.openWant(want);
      }
    } catch (error) {
      if (this.alive && generation === this.generation) { this.failure = (error as Error).message; }
    }
  }

  private openWant(uri: string): void {
    try {
      const path = new fileUri.FileUri(uri).path;
      const name = path.length > 0 ? path.substring(path.lastIndexOf('/') + 1) : 'document';
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const bytes = this.readAll(file.fd);
      fileIo.closeSync(file);
      native.open(name, bytes);
    } catch (error) {
      console.error(`EffectCraft open want failed: ${(error as Error).message}`);
    }
  }

  private readAll(fd: number): ArrayBuffer {
    const chunks: ArrayBuffer[] = [];
    let total = 0;
    const bufSize = 1024 * 1024;
    while (true) {
      const buf = new ArrayBuffer(bufSize);
      const n = fileIo.readSync(fd, buf);
      if (n <= 0) { break; }
      chunks.push(n === bufSize ? buf : buf.slice(0, n));
      total += n;
    }
    const out = new Uint8Array(total);
    let offset = 0;
    for (const c of chunks) {
      out.set(new Uint8Array(c), offset);
      offset += c.byteLength;
    }
    return out.buffer;
  }

  private receive(id: number, message: string, data: ArrayBuffer): void {
    const request = JSON.parse(message) as NativeMessage;
    console.info(`EffectCraft native ${request.kind}: ${request.text}`);
    if (!this.alive) {
      if (id > 0) { native.reply(id, false, 'cancelled', new ArrayBuffer(0)); }
      return;
    }
    if (request.kind === 'error') {
      this.failure = request.text;
    } else if (request.kind === 'ready' || request.kind === 'first_frame') {
      this.failure = '';
      if (request.kind === 'first_frame') {
        this.revealEditor();
        const testFlag = AppStorage.get<string>('effectcraftTest');
        if (testFlag && testFlag.length > 0) {
          AppStorage.setOrCreate('effectcraftTest', '');
          setTimeout((): void => this.startFCTest(), 1500);
        }
      }
    } else if (request.kind === 'close') {
      this.context.terminateSelf();
    } else if (request.kind === 'url') {
      this.context.startAbility({ action: 'ohos.want.action.viewData', uri: request.text })
        .catch((error: BusinessError) => { console.error(`External link: ${error.message}`); });
    } else if (request.kind === 'openfiles') {
      // EffectCraft FileDialog::Open：text 为 { exts, many }。many → 多选媒体导入（JSON 数组），否则单选。
      if (this.wantMany(request.text)) {
        this.pickMediaFiles(id);
      } else {
        this.pickDocument(id, false);
      }
    } else if (request.kind === 'open' || request.kind === 'file' || request.kind === 'openmedia' ||
               request.kind === 'openproject' || request.kind === 'openfile' || request.kind === 'relink') {
      // 单选：picker 授权文件复制进沙箱 .inbox，回传真实路径供 Rust std::fs 读取。
      this.pickDocument(id, false);
    } else if (request.kind === 'savefile' || request.kind === 'save' ||
               request.kind === 'saveproject' || request.kind === 'saveas') {
      // EffectCraft save_dialog：返回一个 std::fs 可写路径（沙箱 exports/<name>）。上游随后经
      // session.execute 用 std::fs 直接写入该沙箱路径（非阻塞，无需字节回传；用户可见位置导出为首版外延）。
      native.reply(id, true, this.exportSavePath(request.text), new ArrayBuffer(0));
    } else if (request.kind === 'pickfolder' || request.kind === 'pickfolderat') {
      // 鸿蒙的目录选择器给的是 URI 授权，Rust std::fs 写不了；回沙箱内可写目录更实用。
      native.reply(id, true, this.ensureExportDir(), new ArrayBuffer(0));
    } else if (request.kind === 'openurl') {
      this.context.startAbility({ action: 'ohos.want.action.viewData', uri: request.text })
        .catch((error: BusinessError) => { console.warn(`EffectCraft open URL: ${error.message}`); });
      native.reply(id, true, request.text, new ArrayBuffer(0));
    } else if (request.kind === 'openpath') {
      // 「在文件管理器中显示」鸿蒙首版不接，但必须回包：bridge::request 是阻塞的。
      native.reply(id, true, request.text, new ArrayBuffer(0));
    } else if (request.kind === 'savebytes' || request.kind === 'hostsave' || request.kind === 'download') {
      // 工程保存 / 导出：弹系统保存选择器，把字节写入用户授权的 URI。
      this.saveBytes(id, request.text, data);
    } else if (request.kind === 'ime') {
      // Rust 通知：egui 文本字段获得/失去焦点 → 弹起/收起软键盘。
      this.setImeKeyboard(request.text === 'show');
    } else {
      // 兜底：任何未识别的请求（id>0）都必须回包，否则 Rust worker 会永久阻塞在 bridge::request。
      if (id > 0) {
        console.warn(`EffectCraft unsupported native request: ${request.kind}`);
        native.reply(id, false, `unsupported: ${request.kind}`, new ArrayBuffer(0));
      }
    }
  }

  // ===================== 中文输入法（IME） =====================
  // 鸿蒙软键盘中文输入法走 InputMethod 框架，不经 XComponent 原始按键事件。
  // 顺序（实测必须）：锚点获焦 → attach(showKeyboard=true) → attach 成功后注册监听。
  // 否则 attach 报 12800003（编辑框未获焦）或监听注册报 12800009（未附加）。

  private imeControllerOrGet(): inputMethod.InputMethodController | undefined {
    if (this.imeController) {
      return this.imeController;
    }
    try {
      const controller: inputMethod.InputMethodController = inputMethod.getController();
      this.imeController = controller;
      return controller;
    } catch (error) {
      console.error(`EffectCraft IME controller failed: ${(error as Error).message}`);
      return undefined;
    }
  }

  private bindImeListeners(controller: inputMethod.InputMethodController): void {
    if (this.imeBound) {
      return;
    }
    try {
      // insertText = 已确认上屏文本；setPreviewText = 拼音组合态；finishTextPreview = 组合结束；
      // deleteLeft = 退格（组合态内由键盘自行处理）；sendFunctionKey = 回车；sendKeyboardStatus = 显隐。
      controller.on('insertText', (text: string): void => {
        // 总纲 §68 模式 B：提交即复位组合态标志，否则标志卡 true、后续 deleteLeft
        // 被永久抑制（搜索框输入后退格失效的根因之一）。
        this.imeInComposition = false;
        this.sendIme('commit', text);
      });
      controller.on('setPreviewText', (text: string, _range: inputMethod.Range): void => {
        this.imeInComposition = (text.length > 0);
        this.sendIme('preedit', text);
      });
      controller.on('finishTextPreview', (): void => { this.imeInComposition = false; this.sendIme('preedit', ''); });
      controller.on('deleteLeft', (length: number): void => {
        if (!this.imeInComposition) { this.sendIme('delete', String(length)); }
      });
      controller.on('sendFunctionKey', (_key: inputMethod.FunctionKey): void => { this.sendIme('enter', ''); });
      controller.on('sendKeyboardStatus', (status: inputMethod.KeyboardStatus): void => {
        this.imeShown = (status === inputMethod.KeyboardStatus.SHOW);
      });
      this.imeBound = true;
      console.info('EffectCraft IME listeners bound');
    } catch (error) {
      console.warn(`EffectCraft IME bind failed: ${(error as Error).message}`);
    }
  }

  private async setImeKeyboard(show: boolean): Promise<void> {
    if (!this.alive) {
      return;
    }
    this.imeWanted = show;
    const controller = this.imeControllerOrGet();
    if (!controller) {
      return;
    }
    if (show) {
      try {
        this.getUIContext().getFocusController().requestFocus('effectcraft-ime-anchor');
      } catch (error) {
        console.warn(`EffectCraft IME anchor focus failed: ${(error as Error).message}`);
      }
      try {
        await controller.attach(true, this.imeTextConfig());
        this.imeAttached = true;
        this.imeShown = true;
        console.info('EffectCraft IME attached');
      } catch (error) {
        console.warn(`EffectCraft IME attach failed: ${(error as Error).message}`);
        try {
          await controller.showTextInput(inputMethod.RequestKeyboardReason.OTHER);
          this.imeAttached = true;
          this.imeShown = true;
        } catch (e2) {
          console.warn(`EffectCraft IME show failed: ${(e2 as Error).message}`);
        }
      }
      if (this.imeAttached) {
        this.bindImeListeners(controller);
        try {
          // PC 模式/外接键盘下 attach(true) 可能只出现悬浮工具栏，TOUCH 理由尝试强制展开面板。
          await controller.showTextInput(inputMethod.RequestKeyboardReason.TOUCH);
        } catch (error) {
          console.warn(`EffectCraft IME touch-show failed: ${(error as Error).message}`);
        }
      }
    } else {
      this.imeInComposition = false;
      try {
        if (this.imeAttached) { await controller.hideTextInput(); }
      } catch (error) {
        console.warn(`EffectCraft IME hide failed: ${(error as Error).message}`);
      }
      try {
        if (this.imeAttached) { await controller.detach(); }
      } catch (error) {
        // 未绑定 / 重复 detach：忽略。
      }
      this.imeAttached = false;
      this.imeShown = false;
    }
  }

  private imeTextConfig(): inputMethod.TextConfig {
    return {
      inputAttribute: {
        textInputType: inputMethod.TextInputType.TEXT,
        enterKeyType: inputMethod.EnterKeyType.NEWLINE,
        consumeKeyEvents: true,
      },
    };
  }

  private sendIme(op: string, text: string): void {
    if (!this.alive) {
      return;
    }
    native.input(JSON.stringify({ kind: 'ime', op, text }));
  }

  // ===================== 引擎命令自测（诊断） =====================
  // 直接驱动上游 `Session::execute`（经 native.command → wc_command），绕过 UI 点击坐标的不确定性，
  // 覆盖 项目/选择/剪贴板/标记/播放头/序列/修剪/效果/偏好 等子系统。刻意避开会阻塞等 picker 回包的
  // 命令（file.open / file.import / file.save / file.saveAs / file.export*），以免 worker 卡在 reply。
  // 每条结果由 lib.rs 经 `command`(成功)/`command_err`(失败) 通知回传 hilog，便于核对。
  private ecTestPayloads(): string[] {
    return [
      '{"id":"file.openDemoProject","params":{}}',
      '{"id":"edit.selectAll","params":{}}',
      '{"id":"edit.copy","params":{}}',
      '{"id":"edit.paste","params":{}}',
      '{"id":"markers.markSelection","params":{}}',
      '{"id":"markers.clearAll","params":{}}',
      '{"id":"playhead.start","params":{}}',
      '{"id":"playhead.set","params":{"frame":5}}',
      '{"id":"playhead.stepForward","params":{}}',
      '{"id":"playhead.stepBack","params":{}}',
      '{"id":"sequence.setWorkArea","params":{"frame":0,"frameEnd":5}}',
      '{"id":"sequence.snap","params":{}}',
      '{"id":"trim.forward","params":{}}',
      '{"id":"trim.backward","params":{}}',
      '{"id":"effects.reset","params":{}}',
      '{"id":"effects.toggleEnabled","params":{}}',
      '{"id":"edit.deselectAll","params":{}}',
      '{"id":"edit.undo","params":{}}',
      '{"id":"edit.redo","params":{}}',
      '{"id":"prefs.reset","params":{}}',
      '{"id":"file.newProject","params":{}}',
      '{"id":"file.newSequence","params":{"name":"FC-Test","width":1280,"height":720,"fps":24}}',
    ];
  }

  private startFCTest(): void {
    if (this.ecTestRunning) {
      return;
    }
    this.ecTestRunning = true;
    const payloads = this.ecTestPayloads();
    console.info(`EC-TEST begin (${payloads.length} engine commands)`);
    this.fireFcTest(payloads, 0);
  }

  private fireFcTest(payloads: string[], i: number): void {
    if (!this.alive) {
      this.ecTestRunning = false;
      console.info(`EC-TEST aborted (page torn down) at ${i}/${payloads.length}`);
      return;
    }
    if (i >= payloads.length) {
      console.info(`EC-TEST done: ${payloads.length} commands dispatched`);
      this.ecTestRunning = false;
      return;
    }
    console.info(`EC-TEST [${i + 1}/${payloads.length}] ${payloads[i]}`);
    try {
      native.command(payloads[i]);
    } catch (error) {
      console.error(`EC-TEST fire failed: ${(error as Error).message}`);
    }
    setTimeout((): void => { this.fireFcTest(payloads, i + 1); }, 800);
  }

  private async pickDocument(id: number, _gallery: boolean): Promise<void> {
    const generation = this.generation;
    try {
      const uris = await new picker.DocumentViewPicker(this.context).select(new picker.DocumentSelectOptions());
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        console.info(`EffectCraft pick open: cancelled (alive=${this.alive} gen ${generation}!=${this.generation} n=${uris.length})`);
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const uriStr = uris[0];
      const info = new fileUri.FileUri(uriStr);
      // 文件名先解码，落沙箱的临时名与 filmcraft 显示的文档名都应是真实可读名（而非 %xx 串）。
      const baseName = percentDecodeName(info.name || uriStr.substring(uriStr.lastIndexOf('/') + 1) || 'document');
      console.info(`EffectCraft pick open: uri=${uriStr} path=${info.path} name=${baseName}`);

      // 把 picker 授权的文件复制进沙箱 .inbox，Rust 侧再用 std::fs 按路径读取。
      // 关键：fileIo.copyFileSync 原生支持 picker 返回的 file:// URI（含非 ASCII 名），
      // 直接完成 URI→沙箱复制；不要自己 open+writeSync 循环——writeSync 的 buffer 参数
      // 必须是 ArrayBuffer/string，传 Uint8Array 视图会触发 "Invalid arraybuffer or options"。
      const inbox = this.context.filesDir + '/.inbox';
      try {
        fileIo.mkdirSync(inbox, true);
      } catch (e) {
        // 目录已存在。
      }
      const dst = inbox + '/' + Date.now() + '_' + baseName;
      try {
        fileIo.copyFileSync(uriStr, dst);
      } catch (uriErr) {
        // 极少数情况下按 URI 复制失败，退回用解码后的真实路径复制。
        console.warn(`EffectCraft pick open: copySync by URI failed (${(uriErr as Error).message}); trying decoded path`);
        fileIo.copyFileSync(info.path, dst);
      }
      const size = fileIo.statSync(dst).size;
      console.info(`EffectCraft pick open: copied ${size} bytes -> ${dst}`);
      // 把沙箱路径回传给 Rust（open/file 读此路径，save 写此路径）。
      native.reply(id, true, dst, new ArrayBuffer(0));
    } catch (error) {
      const err = error as Error;
      console.error(`EffectCraft pick open FAILED: ${err.message}\n${err.stack ?? ''}`);
      native.reply(id, false, String(err.message ?? error), new ArrayBuffer(0));
    }
  }

  // 另存为：弹系统保存位置选择器（DocumentViewPicker.save），把用户选的 file:// URI 回传上游作为
  // 「保存路径」；真正写盘由 hostsave（上游 host_save）经该 URI + fd 完成——OHOS 沙箱外位置只能经
  // picker 授权 URI 访问，Rust std::fs 写不了，故走 host_save。
  private async pickSave(id: number, suggested: string): Promise<void> {
    const generation = this.generation;
    try {
      if (!this.alive || generation !== this.generation) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const suggestedName = suggested.length > 0 ? suggested : 'document.docx';
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [suggestedName];
      const uris = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.alive || generation !== this.generation || !uris || uris.length === 0) {
        console.info(`EffectCraft save: picker cancelled (alive=${this.alive} n=${uris ? uris.length : 0})`);
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const uri = uris[0];
      // 回传解码后的名：filmcraft 用末段作标题/落盘名，解码后即为真实文件名（文档1 而非 %E6%96%87…）。
      // 真正的写入由 hostsave 完成，writeSave 会先按此 URI 打开、打不开再回退到编码形式。
      const name = percentDecodeName(uri);
      console.info(`EffectCraft save: picker -> ${uri} (name=${name})`);
      native.reply(id, true, name, new ArrayBuffer(0));
    } catch (error) {
      const err = error as Error;
      console.error(`EffectCraft save picker FAILED: ${err.message}`);
      native.reply(id, false, String(err.message ?? error), new ArrayBuffer(0));
    }
  }

  // host_save 落盘：把字节写到 picker 授权的 URI（沙箱外位置）。ArrayBuffer 恰为字节长度（见 C++ CallJS）。
  private writeSave(id: number, uri: string, bytes: ArrayBuffer): void {
    if (!uri || uri.length === 0) {
      native.reply(id, false, 'no save target uri', new ArrayBuffer(0));
      return;
    }
    // pickSave 回传的是「解码后的名」（便于 filmcraft 正确显示标题/落盘名）。写入时优先按此 URI 打开；
    // 若系统 fileIo 要求 picker 原始的百分号形式，则回退到编码形式重试——两条都试，保证写盘成功。
    const targets: string[] = [uri];
    const enc = percentEncodePath(uri);
    if (enc !== uri) { targets.push(enc); }
    let lastErr = '';
    for (const target of targets) {
      try {
        const file = fileIo.openSync(target, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        try {
          fileIo.writeSync(file.fd, bytes);
        } finally {
          fileIo.closeSync(file);
        }
        console.info(`EffectCraft save: wrote ${bytes.byteLength} bytes -> ${target}`);
        native.reply(id, true, target, new ArrayBuffer(0));
        return;
      } catch (error) {
        lastErr = String((error as Error).message ?? error);
        console.warn(`EffectCraft save write: openSync failed for ${target}: ${lastErr}`);
      }
    }
    console.error(`EffectCraft save write FAILED: ${lastErr}`);
    native.reply(id, false, lastErr, new ArrayBuffer(0));
  }

  /** 把保存请求的 text 规整成纯文件名（saveas 传 JSON，其它传裸名，可能带全路径 / 百分号编码）。 */
  private suggestedName(text: string): string {
    let name = text && text.length > 0 ? text : 'Untitled.ecproj';
    try {
      if (name.trim().startsWith('{')) {
        const parsed = JSON.parse(name) as SaveAsRequest;
        if (parsed.name && parsed.name.length > 0) { name = parsed.name; }
      }
    } catch (error) {
      // 不是 JSON：本来就是文件名。
    }
    const slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
    if (slash >= 0) { name = name.substring(slash + 1); }
    name = percentDecodeName(name);
    return name.length > 0 ? name : 'Untitled.ecproj';
  }

  /** 沙箱内可写目录：供 pick_folder / 导出帧 / 代理等内部输出使用。 */
  private ensureExportDir(): string {
    const dir = this.context.filesDir + '/exports';
    try {
      fileIo.mkdirSync(dir, true);
    } catch (error) {
      // 目录已存在。
    }
    return dir;
  }

  /** `openfiles` 的 text 是 JSON：{ exts, many }；many 为真才走多选。 */
  private wantMany(text: string): boolean {
    if (!text || text.trim().indexOf('{') < 0) { return false; }
    try {
      const parsed = JSON.parse(text) as Record<string, Object>;
      return parsed['many'] === true;
    } catch (error) {
      return false;
    }
  }

  /** 保存目标：`savefile` 的 text 是 { default, ext }。返回沙箱 exports/<name>（std::fs 可写）。 */
  private exportSavePath(text: string): string {
    let name = this.suggestedName(text);
    if (!name || name.length === 0) { name = 'Untitled.ecproj'; }
    const dir = this.ensureExportDir();
    return dir + '/' + name;
  }

  /** 多选媒体导入：把 picker 授权的文件全部复制进 .inbox，回 JSON 数组路径。 */
  private async pickMediaFiles(id: number): Promise<void> {
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 20;
      const uris = await new picker.DocumentViewPicker(this.context).select(options);
      if (!this.alive || !uris || uris.length === 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const inbox = this.context.filesDir + '/.inbox';
      try {
        fileIo.mkdirSync(inbox, true);
      } catch (error) {
        // 目录已存在。
      }
      const paths: string[] = [];
      for (let i = 0; i < uris.length; i++) {
        const info = new fileUri.FileUri(uris[i]);
        const baseName = percentDecodeName(info.name ||
          uris[i].substring(uris[i].lastIndexOf('/') + 1) || 'media');
        const dst = inbox + '/' + Date.now() + '_' + i + '_' + baseName;
        try {
          fileIo.copyFileSync(uris[i], dst);
        } catch (error) {
          fileIo.copyFileSync(info.path, dst);
        }
        paths.push(dst);
      }
      console.info(`EffectCraft media: copied ${paths.length} files into .inbox`);
      native.reply(id, true, JSON.stringify(paths), new ArrayBuffer(0));
    } catch (error) {
      console.error(`EffectCraft media pick FAILED: ${(error as Error).message}`);
      native.reply(id, false, String((error as Error).message ?? error), new ArrayBuffer(0));
    }
  }

  /** 工程保存 / 导出：弹系统保存选择器，把字节写进用户授权的 URI。
   *  Rust worker 阻塞等 native.reply，故成功、取消、异常三条路径都必须回包。 */
  private async saveBytes(id: number, suggested: string, bytes: ArrayBuffer): Promise<void> {
    try {
      const name = this.suggestedName(suggested);
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [name];
      const uris = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.alive || !uris || uris.length === 0) {
        console.info('EffectCraft save: picker cancelled');
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      const uri = uris[0];
      const targets: string[] = [uri];
      const enc = percentEncodePath(uri);
      if (enc !== uri) { targets.push(enc); }
      let lastErr = '';
      for (const target of targets) {
        try {
          const file = fileIo.openSync(target,
            fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
          try {
            fileIo.writeSync(file.fd, bytes);
          } finally {
            fileIo.closeSync(file);
          }
          console.info(`EffectCraft save: wrote ${bytes?.byteLength ?? 0} bytes -> ${target}`);
          native.reply(id, true, target, new ArrayBuffer(0));
          return;
        } catch (error) {
          lastErr = String((error as Error).message ?? error);
          console.warn(`EffectCraft save write: openSync failed for ${target}: ${lastErr}`);
        }
      }
      console.error(`EffectCraft save write FAILED: ${lastErr}`);
      native.reply(id, false, lastErr, new ArrayBuffer(0));
    } catch (error) {
      const message = String((error as Error).message ?? error);
      console.error(`EffectCraft save FAILED: ${message}`);
      native.reply(id, false, message, new ArrayBuffer(0));
    }
  }

  private hideStartup(): void {
    if (!this.alive || !this.startupVisible) { return; }
    this.startupOpacity = 0;
    this.startupVisible = false;
  }

  private revealEditor(): void {
    if (!this.startupVisible) { return; }
    // 遮罩必须无条件消失：动画在任何环节失败都不能把原生画面永久盖住。
    try {
      this.getUIContext().animateTo({ duration: 320, curve: Curve.EaseOut, onFinish: (): void => this.hideStartup() },
        (): void => { this.startupOpacity = 0; });
    } catch (error) {
      console.warn(`Reveal animation failed: ${(error as Error).message}`);
      this.hideStartup();
    }
    // 兜底：动画若被系统丢弃（回调线程/丢帧），首帧之后必须让原生画面露出来。
    setTimeout((): void => this.hideStartup(), 600);
  }

  build() {
    Stack() {
      if (this.initialized) {
        XComponent({ id: 'effectcraft-native', type: XComponentType.SURFACE, libraryname: 'effectcraft' })
          .width('100%').height('100%')
          .onLoad((): void => {
            try { this.getUIContext().getFocusController().requestFocus('effectcraft-editor'); } catch (e) {}
          })
          // 不设 focusOnTouch：打字期间点击画布若把焦点抢回 XComponent（非编辑代理），
          // 会断开输入法绑定导致键盘收起；触摸/指针事件不经 ArkUI 焦点，不受影响。
          .id('effectcraft-editor').focusable(true).defaultFocus(true)
          .onKeyEvent((event: KeyEvent): boolean => {
            // 总纲 §68 模式 A/C：本组件持焦期间硬件键事件派发到此处。只拦截
            // Backspace(2055)/ForwardDel(2071) 并转发 native（native 已映射为
            // egui Key::Backspace/Delete）；字符键等其余按键保持系统原路径
            // （return false），避免双输入或改变既有行为。
          if (!this.alive) { return false; }
            let down: boolean = event.type === KeyType.Down;
            if (event.keyCode === 2072 || event.keyCode === 2073) { this.keyCtrl = down; }
            else if (event.keyCode === 2047 || event.keyCode === 2048) { this.keyShift = down; }
            else if (event.keyCode === 2045 || event.keyCode === 2046) { this.keyAlt = down; }
            if (event.keyCode === 2055 || event.keyCode === 2071) {
              native.input(JSON.stringify({
                kind: 'key', code: event.keyCode, action: down ? 0 : 1,
                ctrl: this.keyCtrl, shift: this.keyShift, alt: this.keyAlt, text: ''
              }));
              return true;
            }
            return false;
          })
      }
      // 隐藏的 IME 锚点：输入法框架只认「获得焦点的编辑组件」为可输入位置，
      // attach 前必须先聚焦它（官方自定义编辑框方案）。
      Text('')
        .id('effectcraft-ime-anchor')
        .focusable(true)
        .width(1).height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        .onKeyEvent((event: KeyEvent): boolean => {
          // 总纲 §68 模式 A/C：本组件持焦期间硬件键事件派发到此处。只拦截
          // Backspace(2055)/ForwardDel(2071) 并转发 native（native 已映射为
          // egui Key::Backspace/Delete）；字符键等其余按键保持系统原路径
          // （return false），避免双输入或改变既有行为。
          if (!this.alive) { return false; }
          let down: boolean = event.type === KeyType.Down;
          if (event.keyCode === 2072 || event.keyCode === 2073) { this.keyCtrl = down; }
          else if (event.keyCode === 2047 || event.keyCode === 2048) { this.keyShift = down; }
          else if (event.keyCode === 2045 || event.keyCode === 2046) { this.keyAlt = down; }
          if (event.keyCode === 2055 || event.keyCode === 2071) {
            native.input(JSON.stringify({
              kind: 'key', code: event.keyCode, action: down ? 0 : 1,
              ctrl: this.keyCtrl, shift: this.keyShift, alt: this.keyAlt, text: ''
            }));
            return true;
          }
          return false;
        })
        .onBlur((): void => {
          // 焦点离开锚点时复位修饰键，避免 Ctrl/Shift/Alt 状态粘住（总纲 §68）。
          this.keyCtrl = false; this.keyShift = false; this.keyAlt = false;
          if (this.imeAttached) {
            this.imeAttached = false;
            this.imeShown = false;
            console.info('EffectCraft IME anchor blurred, binding reset');
          }
        })
      if (this.startupVisible) {
        Column() {
          Column({ space: 18 }) {
            Image($r('app.media.app_icon')).width(76).height(76).borderRadius(18)
            Text('EffectCraft').fontSize(30).fontWeight(FontWeight.Medium).fontColor('#F4F4F5')
            Row({ space: 10 }) {
              LoadingProgress().width(18).height(18).color('#A5BFFF')
              Text(this.initialized ? '正在启动编辑器…' : '正在准备文档目录…')
                .fontSize(14).fontColor('#B8BAC2')
            }
          }
        }
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor('#10203F').opacity(this.startupOpacity)
        .hitTestBehavior(HitTestMode.Block)
      }
      if (this.failure.length > 0) {
        Column() {
          Text('EffectCraft 原生运行错误').fontSize(20).fontColor('#FFFFFF')
          Text(this.failure).fontSize(14).fontColor('#FFFFFF').margin({ top: 12 })
          if (!this.initialized) {
            Button('重试').onClick((): void => { this.failure = ''; this.initializeHost(this.generation); })
          } else {
            Button('关闭提示').onClick((): void => { this.failure = ''; })
          }
        }.padding(24).backgroundColor('#DD262626').borderRadius(8).width('80%')
      }
    }.width('100%').height('100%').backgroundColor('#262626')
  }
}
