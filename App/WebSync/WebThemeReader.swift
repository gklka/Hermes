import AppKit

/// Reads a chat's rendered Messenger theme (outgoing bubble color or gradient) and quick reaction
/// from Messenger's web app. The thread sync's theme metadata can disagree with the rendered color.
final class WebThemeReader {
    static let shared = WebThemeReader()

    private var reading: Set<String> = []
    private var loggedGradientDiagnostics: Set<String> = []

    /// Forgets which chats were read (the account logged out).
    func reset() {
        reading = []
        loggedGradientDiagnostics = []
    }

    /// Reads the theme whenever the chat is opened, so another device's theme change is picked up.
    /// The colors are stored with the chat in the core, so they show right away next time.
    func refresh(threadID: String) async {
        // The user may be entering the PIN there; don't navigate away.
        guard !reading.contains(threadID), WebSyncController.shared.window?.isVisible != true else { return }
        reading.insert(threadID)
        defer { reading.remove(threadID) }
        let account = ChatStore.shared.account?.id
        do {
            struct Params: Encodable { let threadID: String }
            struct PathResult: Decodable { let path: String }
            let path = try await CoreBridge.shared.call("web.threadPath", Params(threadID: threadID), as: PathResult.self).path
            guard !path.isEmpty else {
                // Encrypted chat not matched to the web chat list yet; try again next time.
                reading.remove(threadID)
                return
            }
            let web = WebSyncController.shared
            guard web.isChatShown?(threadID) ?? true else { throw CancellationError() }
            struct Theme: Decodable {
                let colors: [String]
                let emoji: String
                /// The incoming bubble and text colors ("" when the page doesn't set them).
                let incoming: String?
                let incomingText: String?
                let gradientDiagnostics: [String]?
                /// Whether the page was in dark mode: Facebook's own appearance setting can keep
                /// it dark (or light) whatever the web view's appearance.
                let dark: Bool?
            }
            let themes = try await web.withExclusiveAccess(shouldStart: { web.isChatShown?(threadID) ?? true }) {
                () async throws -> (current: Theme?, other: Theme?, viewWasDark: Bool) in
                // Closed while it waited for the page (clicking through chats): not needed now,
                // it's read when the chat is opened again.
                guard web.isChatShown?(threadID) ?? true else { throw CancellationError() }
                try await web.navigate(toPath: path)
                let current = try await web.evaluate(Self.readScript(path: path), as: Theme?.self)
                guard let current, !current.colors.isEmpty else { return (nil, nil, false) }
                // The other appearance's variant: the web view is forced into it, given a
                // moment to re-render, and read again.
                guard let page = web.liveWebView else { return (current, nil, false) }
                let isDark = page.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let original = page.appearance
                page.appearance = isDark ? NSAppearance(named: .aqua) : NSAppearance(named: .darkAqua)
                try? await Task.sleep(for: .seconds(2.5))
                let other = try? await web.evaluate(Self.readScript(path: path), as: Theme?.self)
                page.appearance = original
                return (current, other ?? nil, isDark)
            }
            guard let current = themes.current else {
                CoreBridge.shared.log("WebThemeReader: no theme found for \(threadID) at \(path)")
                reading.remove(threadID)
                return
            }
            // Logged out (or in as someone else) while the page was read.
            guard ChatStore.shared.account?.id == account else { return }
            CoreBridge.shared.log("WebThemeReader: \(threadID) colors \(current.colors), emoji '\(current.emoji)'")
            if current.colors.count == 1, let details = current.gradientDiagnostics, !details.isEmpty {
                let signature = "\(threadID):\(details.joined(separator: "|"))"
                if loggedGradientDiagnostics.insert(signature).inserted {
                    CoreBridge.shared.log("WebThemeReader: \(threadID) gradient diagnostics \(details)")
                }
            }
            // Which sample is which variant: what the page says it rendered (the web view's
            // appearance otherwise). A variant the page never showed keeps the theme's bubble
            // colors but not its incoming colors: those are the other mode's grays.
            var light: Theme?
            var dark: Theme?
            if current.dark ?? themes.viewWasDark { dark = current } else { light = current }
            if let other = themes.other, !other.colors.isEmpty {
                if other.dark ?? !themes.viewWasDark { dark = dark ?? other } else { light = light ?? other }
            }
            let lightColors = (light ?? dark ?? current).colors
            let darkColors = (dark ?? light ?? current).colors
            struct ThemeParams: Encodable {
                let threadID: String
                let colorsLight: [String]
                let colorsDark: [String]
                let incomingLight: String
                let incomingDark: String
                let incomingTextLight: String
                let incomingTextDark: String
                let emoji: String
            }
            try await CoreBridge.shared.call(
                "web.setThreadTheme",
                ThemeParams(
                    threadID: threadID, colorsLight: lightColors, colorsDark: darkColors,
                    incomingLight: light?.incoming ?? "", incomingDark: dark?.incoming ?? "",
                    incomingTextLight: light?.incomingText ?? "", incomingTextDark: dark?.incomingText ?? "",
                    emoji: current.emoji
                )
            )
        } catch {
            CoreBridge.shared.log("WebThemeReader: \(threadID) \(error)")
            reading.remove(threadID)
        }
    }

    /// Waits for the chat at `path` to show, then returns `{colors, emoji}`. Colors are the outgoing
    /// bubble colors as "#rrggbb": one for a solid theme, several for a gradient, none for the
    /// default theme. Emoji is the composer's quick reaction, "" for the default like. Null if not found.
    private static func readScript(path: String) -> String {
        #"""
        const sleep = ms => new Promise(r => setTimeout(r, ms));
        const trim = p => p.replace(/^\/+|\/+$/g, '');
        const want = trim('\#(path)');
        for (let i = 0; i < 40 && trim(location.pathname) !== want; i++) await sleep(250);
        if (trim(location.pathname) !== want) return JSON.stringify(null);
        // Give the new chat time to replace the previous one, which has its own colors.
        await sleep(1500);
        const selector = '[role="main"] [style*="--chat-outgoing-message-bubble-background-color"]';
        let bubbles = [];
        for (let i = 0; i < 20 && !(bubbles = Array.from(document.querySelectorAll(selector))).length; i++) await sleep(500);
        if (!bubbles.length) return JSON.stringify(null);

        const toHex = color => {
          if (!CSS.supports('color', color)) return null;
          const probe = document.createElement('div');
          probe.style.color = color;
          document.body.appendChild(probe);
          const value = getComputedStyle(probe).color;
          probe.remove();
          const m = value.match(/rgba?\(([^)]+)\)/);
          if (m) {
            const parts = m[1].split(/[\s,/]+/).filter(Boolean).map(Number);
            if (parts.length < 3 || (parts.length >= 4 && parts[3] === 0)) return null;
            return '#' + parts.slice(0, 3).map(n => Math.round(n).toString(16).padStart(2, '0')).join('');
          }
          const canvas = document.createElement('canvas');
          canvas.width = canvas.height = 1;
          const context = canvas.getContext('2d');
          if (!context) return null;
          context.fillStyle = color;
          context.fillRect(0, 0, 1, 1);
          const [red, green, blue, alpha] = context.getImageData(0, 0, 1, 1).data;
          if (!alpha) return null;
          return '#' + [red, green, blue].map(n => n.toString(16).padStart(2, '0')).join('');
        };
        // The theme's incoming bubble and text colors, as the web app sets them on the chat.
        const incomingTheme = () => {
          const style = getComputedStyle(bubbles[0]);
          return {
            incoming: toHex(style.getPropertyValue('--chat-incoming-message-bubble-background-color').trim()) || '',
            incomingText: toHex(style.getPropertyValue('--chat-incoming-message-text-color').trim()) || ''
          };
        };
        // The mode the page rendered in: Facebook marks it on the root element; otherwise the
        // page's background tells.
        const pageIsDark = () => {
          const root = document.documentElement.classList;
          if (root.contains('__fb-dark-mode')) return true;
          if (root.contains('__fb-light-mode')) return false;
          const hex = toHex(getComputedStyle(document.body).backgroundColor);
          if (!hex) return null;
          const [r, g, b] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16) / 255);
          return 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.4;
        };
        // A gray with no hue (the mode's neutral bubble or background) isn't a theme color.
        const isNeutral = hex => {
          const [r, g, b] = [1, 3, 5].map(i => parseInt(hex.slice(i, i + 2), 16));
          return Math.max(r, g, b) - Math.min(r, g, b) < 16;
        };
        const gradientColors = value => {
          const colors = [];
          const pattern = /#[0-9a-fA-F]{3,8}\b|(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color-mix|color)\(/gi;
          let match;
          while ((match = pattern.exec(value))) {
            if (match[0].startsWith('#')) {
              const color = toHex(match[0]);
              if (color) colors.push(color);
              continue;
            }
            let cursor = match.index + match[0].length;
            let depth = 1;
            for (; cursor < value.length && depth; cursor++) {
              if (value[cursor] === '(') depth++;
              else if (value[cursor] === ')') depth--;
            }
            const color = toHex(value.slice(match.index, cursor));
            if (color) colors.push(color);
            pattern.lastIndex = cursor;
          }
          return colors;
        };

        // The quick reaction is the rightmost button on the text box's line: an emoji image for a
        // custom one, the thumbs-up icon for the default like. (The same line only: the area also
        // holds the message list, whose outgoing rows are further right.) A custom emoji gets a
        // moment to appear, in case the chat's settings load after it renders.
        const quickEmoji = () => {
          const textbox = document.querySelector('[role="main"] [role="textbox"]');
          if (!textbox) return '';
          const box = textbox.getBoundingClientRect();
          let area = textbox;
          for (let i = 0; i < 8 && area.parentElement; i++) area = area.parentElement;
          const buttons = Array.from(area.querySelectorAll('[role="button"]')).filter(b => {
            const r = b.getBoundingClientRect();
            const middle = r.top + r.height / 2;
            return r.width > 0 && r.left >= box.right - 5 && middle >= box.top - 10 && middle <= box.bottom + 10;
          }).sort((a, b) => a.getBoundingClientRect().left - b.getBoundingClientRect().left);
          const img = buttons.length ? buttons[buttons.length - 1].querySelector('img[alt]') : null;
          return img ? img.getAttribute('alt') : '';
        };
        let emoji = quickEmoji();
        for (let i = 0; i < 4 && !emoji; i++) {
          await sleep(500);
          emoji = quickEmoji();
        }

        const main = document.querySelector('[role="main"]');
        // Gradients count only when they're on the outgoing bubbles themselves: one on an
        // ancestor or on the container that declares the theme variables is the chat's
        // wallpaper, and ones inside a bubble are decorations (overlays, cards).
        // An element carrying the bubble color variable can be a container of several bubbles
        // (and painted with the wallpaper): only the innermost ones are bubbles.
        const nodes = new Set(bubbles.filter(el => !bubbles.some(other => other !== el && el.contains(other))));
        const gradients = [];
        for (const node of nodes) {
          if (!node) continue;
          const style = getComputedStyle(node);
          const custom = style.getPropertyValue('--chat-outgoing-message-background-gradient').trim();
          if (custom) gradients.push(custom);
          if (style.backgroundImage && style.backgroundImage !== 'none') gradients.push(style.backgroundImage);
          for (const pseudo of ['::before', '::after']) {
            const image = getComputedStyle(node, pseudo).backgroundImage;
            if (image && image !== 'none') gradients.push(image);
          }
        }
        // The theme's own declaration, if the web app exposes it (the container's background
        // image is the wallpaper, so only the variable is read from there).
        for (const node of main.querySelectorAll('[style*="--chat-outgoing-message-background-gradient"]')) {
          const custom = getComputedStyle(node).getPropertyValue('--chat-outgoing-message-background-gradient').trim();
          if (custom) gradients.push(custom);
        }
        const gradientDiagnostics = gradients.filter(value => /gradient\(/i.test(value)).slice(0, 5);
        for (const bubble of bubbles.slice(0, 3)) {
          const style = getComputedStyle(bubble);
          gradientDiagnostics.push([
            'bubble',
            style.getPropertyValue('--chat-outgoing-message-background-gradient').trim(),
            style.backgroundImage,
            style.getPropertyValue('--chat-outgoing-message-bubble-background-color').trim(),
            style.backgroundColor
          ].join(' | '));
        }
        for (const gradient of gradients) {
            if (!/gradient\(/i.test(gradient)) continue;
            // Semi-transparent overlays (hover / selection tints) aren't the theme.
            if (/rgba\([^)]*,\s*0?\.\d+\s*\)|\/\s*0?\.\d+\s*\)/i.test(gradient)) continue;
            let stops = gradientColors(gradient);
            // A flat "gradient" (every stop the same color) isn't one either.
            if (new Set(stops).size < 2) continue;
            const direction = gradient.match(/linear-gradient\(\s*([^,]+)/i)?.[1].trim().toLowerCase();
            if (direction === 'to top' || /^0(?:deg)?$/.test(direction || '')) stops = stops.reverse();
            if (stops.length > 1) return JSON.stringify({ colors: stops, emoji, ...incomingTheme(), gradientDiagnostics, dark: pageIsDark() });
        }
        // No bubble gradient: the web app paints gradient themes as solid interpolated colors,
        // one per bubble. Sample the bubbles' colors — across the conversation's top and bottom
        // too, so the outermost colors approximate the gradient's stops.
        const sampleColors = () => {
          const viewport = main.getBoundingClientRect();
          const samples = bubbles.map(el => {
            const rect = el.getBoundingClientRect();
            const style = getComputedStyle(el);
            const color = toHex(style.getPropertyValue('--chat-outgoing-message-bubble-background-color').trim())
              || toHex(style.backgroundColor);
            return { top: rect.top, color, visible: rect.width > 0 && rect.height > 0 &&
              rect.bottom > viewport.top && rect.top < viewport.bottom &&
              rect.bottom > 0 && rect.top < innerHeight };
          }).filter(sample => sample.visible && sample.color).sort((a, b) => a.top - b.top);
          const stops = [];
          for (const sample of samples) {
            // Pure white or black is an unthemed element (an attachment card, a sticker's box).
            if (sample.color === '#ffffff' || sample.color === '#000000') continue;
            if (stops[stops.length - 1] !== sample.color) stops.push(sample.color);
          }
          return stops;
        };
        const colors = await (async () => {
          const stops = sampleColors();
          const scroller = (() => {
            let best = null;
            for (const el of main.querySelectorAll('div')) {
              if (el.scrollHeight > el.clientHeight + 100 && el.clientHeight > 200) { best = el; break; }
            }
            return best;
          })();
          if (scroller && bubbles.length) {
            const original = scroller.scrollTop;
            for (const target of [0, scroller.scrollHeight]) {
              scroller.scrollTop = target;
              await sleep(700);
              for (const color of sampleColors()) {
                if (!stops.includes(color)) stops.push(color);
              }
            }
            scroller.scrollTop = original;
          }
          // Neutral grays come from unthemed outgoing elements (in dark mode, #252728): left
          // out when the theme has a hue.
          if (stops.some(color => !isNeutral(color))) {
            for (let i = stops.length - 1; i >= 0; i--) if (isNeutral(stops[i])) stops.splice(i, 1);
          }
          // Sampling across the chat can come back to a color seen before; a theme's stops don't.
          for (let i = stops.length - 1; i > 0; i--) if (stops.indexOf(stops[i]) < i) stops.splice(i, 1);
          if (stops.length > 5) {
            return Array.from({ length: 5 }, (_, i) => stops[Math.round(i * (stops.length - 1) / 4)]);
          }
          // The default theme ("Classic") is a constant blue; sampled from it, that's not a
          // custom color.
          if (stops.length === 1 && ['#0099ff', '#0e92eb'].includes(stops[0])) return [];
          return stops;
        })();
        return JSON.stringify({ colors, emoji, ...incomingTheme(), gradientDiagnostics, dark: pageIsDark() });
        """#
    }
}
