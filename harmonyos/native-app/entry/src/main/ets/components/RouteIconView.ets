import { TailscaleMarkView } from './TailscaleMarkView';
import { EasyTierMarkView } from './EasyTierMarkView';

/**
 * 连接方式列表统一图标：
 * - Tailscale / EasyTier 直接复用官方默认标记组件（不再用unicode占位符号）
 * - 自动 / 公网 / 局域网使用同套 24dp 线性图标，随深浅色切换
 */
@Component
export struct RouteIconView {
  @Prop route: string = 'auto';
  @Prop isDark: boolean = false;
  @Prop connected: boolean = false;
  @Prop engineEnabled: boolean = false;
  @Prop iconSize: number = 22;

  private tint(): string {
    return this.isDark ? 'rgba(255,255,255,0.92)' : 'rgba(0,0,0,0.90)';
  }

  build() {
    if (this.route === 'tailscale') {
      TailscaleMarkView({
        connected: this.connected,
        tint: this.tint(),
        markSize: this.iconSize
      })
    } else if (this.route === 'easytier') {
      EasyTierMarkView({
        connected: this.connected,
        engineEnabled: this.engineEnabled,
        animateAlways: true,
        tint: this.tint(),
        markSize: this.iconSize
      })
    } else if (this.route === 'public') {
      Image(this.isDark ? $r('app.media.route_public_white') : $r('app.media.route_public_ink'))
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
    } else if (this.route === 'cloudflare') {
      Image(this.isDark ? $r('app.media.route_cloudflare_white') : $r('app.media.route_cloudflare_ink'))
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
    } else if (this.route === 'lan') {
      Image(this.isDark ? $r('app.media.route_lan_white') : $r('app.media.route_lan_ink'))
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
    } else {
      Image(this.isDark ? $r('app.media.route_auto_white') : $r('app.media.route_auto_ink'))
        .width(this.iconSize)
        .height(this.iconSize)
        .objectFit(ImageFit.Contain)
    }
  }
}
