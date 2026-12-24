import CoreGraphics
import Foundation

public struct BriefImage: Equatable, Sendable {
    public let name: String
    public let count: Int
    public let frame: PixelSize
    public let source: PixelSize

    public init?(_ reply: Any?) {
        guard let fields = reply as? [String: Any],
              let name = fields["name"] as? String, let count = fields["count"] as? Int,
              let width = fields["width"] as? Double, let height = fields["height"] as? Double,
              let density = fields["density"] as? Double, width > 0, height > 0, density > 0
        else { return nil }
        self.name = name
        self.count = count
        frame = PixelSize(width: width, height: height)
        source = PixelSize(width: width * density, height: height * density)
    }
}

public enum BriefImageMessage: Equatable, Sendable {
    case clickStart, image(Int)

    public init?(_ body: Any) {
        if let index = body as? Int {
            self = .image(index)
        } else if body as? String == "clickStart" {
            self = .clickStart
        } else {
            return nil
        }
    }
}

public enum BriefImageScript {
    public static let channel = "meatboxImage"
    public static let hit = "return meatboxImages.hit(x, y)"
    public static let present = "return meatboxImages.open(index, backdrop)"
    public static let place = "meatboxImages.place(x, y, width)"
    public static let close = "meatboxImages.close()"

    public static let source = """
    (() => {
      const sheet = document.createElement('style');
      const paint = backdrop => {
        sheet.textContent = `
          :where(img) { cursor: pointer }
          html:has([data-meatbox-solo]) { overflow: hidden !important }
          [data-meatbox-solo]::backdrop { background: ${backdrop} !important }`;
      };
      paint('Canvas');
      (document.head ?? document.documentElement).append(sheet);
      const controls = 'a[href],area[href],button,input,select,textarea,label,summary,'
        + '[role="button"],[role="link"],[onclick],audio[controls],video[controls],'
        + '[contenteditable=""],[contenteditable="true"]';
      const containers = 'html,body,main,article,section,td,th,li';
      const slack = 16;
      const post = body => window.webkit.messageHandlers.\(channel).postMessage(body);
      const rendered = image => image.naturalWidth > 0 && image.getClientRects().length > 0;

      const frameOf = image => {
        const box = image.getBoundingClientRect();
        let frame = image;
        for (let parent = frame.parentElement; parent; parent = frame.parentElement) {
          const outer = parent.getBoundingClientRect();
          if (parent.matches(containers) || parent.querySelectorAll('img').length !== 1
            || ['left', 'top', 'right', 'bottom'].some(
              edge => Math.abs(outer[edge] - box[edge]) > slack)) break;
          frame = parent;
        }
        return frame;
      };

      const find = (x, y, target) => {
        if (!target || target.closest(controls)) return null;
        const image = document.elementsFromPoint(x, y)
          .find(element => element instanceof HTMLImageElement && rendered(element));
        return image && frameOf(image).parentElement.contains(target)
          ? [...document.images].indexOf(image) : null;
      };

      let solo = null;
      const close = () => {
        if (!solo) return;
        const { frame, style, popover, x, y } = solo;
        solo = null;
        if (frame.matches(':popover-open')) frame.hidePopover();
        frame.removeAttribute('data-meatbox-solo');
        for (const [name, value] of [['popover', popover], ['style', style]]) {
          if (value === null) frame.removeAttribute(name);
          else frame.setAttribute(name, value);
        }
        window.scrollTo({ left: x, top: y, behavior: 'instant' });
      };

      const open = async (index, backdrop) => {
        const image = document.images[index];
        if (!image) return null;
        image.loading = 'eager';
        await image.decode().catch(() => {});
        if (!rendered(image)) return null;
        close();
        paint(backdrop);
        const frame = frameOf(image);
        const rect = frame.getBoundingClientRect();
        const size = (exact, whole) => Math.abs(exact - whole) < 1 ? exact : whole;
        const width = size(rect.width, frame.offsetWidth);
        const height = size(rect.height, frame.offsetHeight);
        const across = image.naturalWidth / image.offsetWidth;
        const down = image.naturalHeight / image.offsetHeight;
        const inset = ['contain', 'scale-down'].includes(getComputedStyle(image).objectFit);
        const computed = getComputedStyle(frame);
        const kept = ['padding', 'border', 'background', 'color', 'overflow']
          .map(name => [name, computed.getPropertyValue(name)]);
        const caption = image.closest('figure')?.querySelector('figcaption')?.textContent;
        const name = [caption, image.alt].map(text => text?.trim()).find(Boolean) ?? 'Image';
        solo = {
          frame, width, style: frame.getAttribute('style'),
          popover: frame.getAttribute('popover'), x: window.scrollX, y: window.scrollY,
        };
        for (const [property, value] of [
          ...kept, ['box-sizing', 'border-box'], ['width', width + 'px'],
          ['height', height + 'px'], ['min-width', '0'], ['min-height', '0'],
          ['max-width', 'none'], ['max-height', 'none'], ['position', 'fixed'],
          ['margin', '0'], ['inset', 'auto'], ['transform', 'none'], ['transition', 'none'],
        ]) frame.style.setProperty(property, value, 'important');
        frame.setAttribute('data-meatbox-solo', '');
        frame.popover = 'manual';
        frame.showPopover();
        return {
          name, count: [...document.images].filter(rendered).length, width, height,
          density: inset ? Math.max(across, down) : Math.min(across, down),
        };
      };

      const place = (x, y, width) => {
        if (!solo) return;
        const { scale, offsetLeft, offsetTop } = window.visualViewport;
        const zoom = width / scale / solo.width;
        const { style } = solo.frame;
        style.setProperty('zoom', zoom, 'important');
        style.setProperty('left', (offsetLeft + x / scale) / zoom + 'px', 'important');
        style.setProperty('top', (offsetTop + y / scale) / zoom + 'px', 'important');
      };

      const hit = (x, y) => {
        const { scale, offsetLeft, offsetTop } = window.visualViewport;
        const [left, top] = [offsetLeft + x / scale, offsetTop + y / scale];
        return find(left, top, document.elementFromPoint(left, top));
      };

      let changes = 0;
      const observer = new MutationObserver(records => { changes += records.length; });
      window.addEventListener('click', () => {
        observer.disconnect();
        changes = 0;
        observer.observe(document, {
          subtree: true, childList: true, attributes: true, characterData: true,
        });
        post('clickStart');
      }, true);
      window.addEventListener('click', event => {
        changes += observer.takeRecords().length;
        observer.disconnect();
        if (solo || changes > 0 || event.defaultPrevented || event.button !== 0 || event.metaKey
          || event.ctrlKey || event.shiftKey || event.altKey
          || !window.getSelection().isCollapsed) return;
        const index = find(event.clientX, event.clientY, event.target);
        if (index !== null) post(index);
      });
      window.meatboxImages = { hit, open, place, close };
    })();
    """
}
