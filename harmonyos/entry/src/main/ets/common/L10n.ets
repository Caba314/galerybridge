import { i18n } from '@kit.LocalizationKit';

export class L10n {
  private static isSpanishCache: boolean | null = null;

  static isSpanish(): boolean {
    if (L10n.isSpanishCache !== null) {
      return L10n.isSpanishCache;
    }
    try {
      const lang: string = i18n.System.getSystemLanguage().toLowerCase();
      L10n.isSpanishCache = lang.startsWith('es');
    } catch {
      L10n.isSpanishCache = true;
    }
    return L10n.isSpanishCache;
  }

  static t(es: string, en: string): string {
    return L10n.isSpanish() ? es : en;
  }
}
