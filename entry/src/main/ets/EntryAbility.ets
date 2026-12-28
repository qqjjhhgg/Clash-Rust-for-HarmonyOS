import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

export default class EntryAbility extends UIAbility {
  onWindowStageCreate(stage: window.WindowStage): void {
    this.loadPage(stage).catch(() => { console.error('Page load failed'); });
  }

  private async loadPage(stage: window.WindowStage): Promise<void> {
    try { await stage.loadContent('pages/Index'); }
    catch { console.error('Unable to load UI'); return; }
    // Stage windows can change background only after the UI has loaded.
    try {
      const win = stage.getMainWindowSync();
      win.setWindowBackgroundColor('#0C2131');
      await win.setWindowSystemBarProperties({
        statusBarContentColor: '#FFFFFFFF', navigationBarContentColor: '#FFFFFFFF',
        statusBarColor: '#00000000', navigationBarColor: '#00000000'
      });
    } catch { console.warn('System bar appearance unavailable'); }
  }
}
