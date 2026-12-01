import { spawn, type ChildProcess } from 'node:child_process';
import { existsSync } from 'node:fs';
import type { TranslationLanguage } from '../../shared/quick-target';
import { markedQuickTargetItem } from './clipboard-marker';

const maxImageBytes = 32 * 1024 * 1024;
const invalidImage = '图片过大或无法读取，请缩小截图范围后重试';
const unavailable = '无法打开系统翻译，请重试';

export class ScreenshotTranslation {
  private child: ChildProcess | null = null;

  constructor(private readonly helper: string, private readonly platform: string, private readonly systemVersion: string) {}

  supported() {
    const [major, minor] = this.systemVersion.split('.').map(Number);
    return this.platform === 'darwin' && (major > 14 || (major === 14 && minor >= 4)) && existsSync(this.helper);
  }

  automaticSupported() {
    return this.supported() && Number(this.systemVersion.split('.')[0]) >= 15;
  }

  async show(marker: string, target: TranslationLanguage, signal: AbortSignal) {
    signal.throwIfAborted();
    const item = await markedQuickTargetItem(marker).catch(() => undefined);
    if (!item) throw new Error('剪贴板已变化，请重新截图');
    const type = ['image/png', 'image/jpeg'].find(mime => item.types.includes(mime));
    if (!type) throw new Error('当前剪贴板没有可翻译的截图');
    const image = await item.getType(type);
    if (!(image instanceof Blob) || !image.size || image.size > maxImageBytes) throw new Error(invalidImage);
    const bytes = Buffer.from(await image.arrayBuffer());
    signal.throwIfAborted();
    this.close();
    await new Promise<void>((resolve, reject) => {
      const child = spawn(this.helper, ['translate-image', target], { stdio: ['pipe', 'pipe', 'ignore'] });
      this.child = child;
      let finished = false;
      let response = '';
      const finish = (error?: Error) => {
        if (finished) return;
        finished = true;
        signal.removeEventListener('abort', abort);
        if (error) { child.kill(); reject(error); }
        else resolve();
      };
      const abort = () => finish(signal.reason instanceof Error ? signal.reason : new Error(unavailable));
      const failed = () => finish(new Error(unavailable));
      child.on('error', failed);
      child.once('close', () => { if (this.child === child) this.child = null; failed(); });
      child.stdin.on('error', failed);
      child.stdout.setEncoding('utf8').on('data', (chunk: string) => {
        if (finished) return;
        response += chunk;
        if (response.length > 32) { failed(); return; }
        const end = response.indexOf('\n');
        if (end < 0) return;
        const status = response.slice(0, end);
        if (status === 'ready') finish();
        else finish(new Error(status === 'invalidImage' ? invalidImage : unavailable));
      });
      signal.addEventListener('abort', abort, { once: true });
      child.stdin.end(bytes);
    });
  }

  close() {
    this.child?.kill();
    this.child = null;
  }
}
