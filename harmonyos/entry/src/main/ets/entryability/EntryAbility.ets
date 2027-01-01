import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BridgeStore } from '../services/BridgeStore';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const isDark: boolean = this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    AppStorage.setOrCreate<boolean>('isDarkMode', isDark);
    AppStorage.setOrCreate<string>('appVersion', '1.3.19');
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const isDark: boolean = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    AppStorage.setOrCreate<boolean>('isDarkMode', isDark);
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {
    try {
      await BridgeStore.getInstance().init(this.context);
    } catch (err) {
      console.error('GaleryBridge BridgeStore init failed: %{public}s', JSON.stringify(err));
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (err && err.code) {
        console.error('GaleryBridge loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
