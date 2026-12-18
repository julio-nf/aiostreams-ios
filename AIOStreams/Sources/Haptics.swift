import UIKit

/**
 * Haptic feedback for the page, played through the system's own generators so it feels as a native
 * app's does and follows Settings → Sounds & Haptics → System Haptics. The page can't play any itself:
 * WebKit on iOS has no `navigator.vibrate`. `script` watches the page and sends `haptic` messages with a
 * kind; the app plays them here. An iPad has no haptic engine, and nothing plays there.
 *
 * What gets what follows Apple's own apps, a step firmer:
 * - `selection`, as a choice changes: a tab, a season, a filter, a switch, a sort order, a rating, a
 *   theme preset, the seek bar crossing a chapter, the volume reaching an end. Played as a light impact
 *   rather than iOS's selection tick, which was too faint to notice.
 * - `light`, `soft` and `medium` impacts as something physical happens: a favourite or watched mark, a
 *   double-tap seek, a watch party reaction (light); a long press opening a menu, firm as iOS's own
 *   context menus, held 2× speed, and the player locking and unlocking (medium).
 * - `success`, `warning` and `error` for outcomes: a download done (from `DownloadQueue`), Quick
 *   Connect accepted; "Still watching?"; playback or sign-in failing.
 * Ordinary taps (Play, opening a title, the bottom bar's tabs), scrolling and every step of a scrub
 * get nothing, as in iOS. The page's Haptic feedback switch (Settings, Interface, `haptics` messages)
 * turns all of it off.
 */
@MainActor
final class Haptics {
    static let shared = Haptics()

    private static let enabledKey = "haptics.enabled"
    /// The page's Haptic feedback switch (Settings, Interface), kept for the next launch so it holds
    /// before the page has loaded; on until it's turned off.
    var enabled = UserDefaults.standard.object(forKey: Haptics.enabledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Haptics.enabledKey) }
    }

    private var light: UIImpactFeedbackGenerator?
    private var soft: UIImpactFeedbackGenerator?
    private var medium: UIImpactFeedbackGenerator?
    private var notification: UINotificationFeedbackGenerator?
    /// When each kind last played, for the rate limit.
    private var played: [String: CFTimeInterval] = [:]
    private var lastAny: CFTimeInterval = 0

    /// The generators, made for the view the page is in, as iOS 17.5 has them made; on 17.4, the
    /// older kind, which plays the same.
    func attach(to view: UIView) {
        if #available(iOS 17.5, *) {
            light = UIImpactFeedbackGenerator(style: .light, view: view)
            soft = UIImpactFeedbackGenerator(style: .soft, view: view)
            medium = UIImpactFeedbackGenerator(style: .medium, view: view)
            notification = UINotificationFeedbackGenerator(view: view)
        } else {
            light = UIImpactFeedbackGenerator(style: .light)
            soft = UIImpactFeedbackGenerator(style: .soft)
            medium = UIImpactFeedbackGenerator(style: .medium)
            notification = UINotificationFeedbackGenerator()
        }
    }

    /// Readies the engine as a touch starts, so what the touch leads to plays without a lag.
    func prepare() {
        guard enabled else { return }
        light?.prepare()
        // A touch can turn into a long press, whose menu plays this one.
        medium?.prepare()
    }

    /**
     * Plays a kind the page or the app names. A kind repeats at most every 60 ms (a selection) or
     * 150 ms (the rest), and nothing plays within 40 ms of the last, so a burst of changes can't make
     * the phone chatter.
     */
    func play(_ kind: String) {
        guard enabled else { return }
        if kind == "prepare" { return prepare() }
        let now = CACurrentMediaTime()
        let gap: CFTimeInterval = kind == "selection" ? 0.06 : 0.15
        if let last = played[kind], now - last < gap { return }
        if now - lastAny < 0.04 { return }
        switch kind {
        // A selection plays the light impact: firmer than iOS's selection tick, which was too faint.
        case "selection", "light":
            light?.impactOccurred()
            light?.prepare()
        case "soft":
            soft?.impactOccurred()
        case "medium":
            medium?.impactOccurred()
        case "success":
            notification?.notificationOccurred(.success)
        case "warning":
            notification?.notificationOccurred(.warning)
        case "error":
            notification?.notificationOccurred(.error)
        default:
            return
        }
        played[kind] = now
        lastAny = now
    }

    /**
     * Watches the page for what earns a haptic and sends `haptic` messages. A change counts as the
     * user's only while a finger is down or within 1.2 s of lifting it, so what the page changes by
     * itself (a page loading with a tab selected, a stream failing on its own) stays quiet. Each hook is
     * a `data-ui` name the web app gives the element, or a standard role or ARIA state.
     */
    static let script = """
    (() => {
      if (window.top !== window) return;
      // One kind once per 50 ms: an element often marks itself chosen twice over (data-selected and
      // aria-selected), which is one change.
      const sentAt = {};
      const send = (kind) => {
        const now = performance.now();
        if (now - (sentAt[kind] ?? -1e9) < 50) return;
        sentAt[kind] = now;
        if (window.aiostreamsApp) window.aiostreamsApp.send({ type: 'haptic', kind });
      };
      let down = false;
      let touchedAt = -1e9;
      let preparedAt = -1e9;
      const opt = { capture: true, passive: true };
      addEventListener('pointerdown', () => {
        down = true;
        touchedAt = performance.now();
        if (touchedAt - preparedAt > 2000) {
          preparedAt = touchedAt;
          send('prepare');
        }
      }, opt);
      const lifted = () => {
        down = false;
        touchedAt = performance.now();
      };
      addEventListener('pointerup', lifted, opt);
      addEventListener('pointercancel', lifted, opt);
      const byUser = () => down || performance.now() - touchedAt < 1200;
      // A slider's last move can reach here just after the finger lifts; playback moving the seek bar
      // a second later is not the user's.
      const held = () => down || performance.now() - touchedAt < 150;

      // The bottom bar's tabs, which iOS's own tab bars don't buzz for.
      const quiet = (el) => !!el.closest('[data-ui="mobile-nav"]');
      const on = (attr, value) => {
        if (value === null) return false;
        if (attr === 'data-selected' || attr === 'data-active') return true;
        if (attr === 'data-state') return value === 'checked' || value === 'on' || value === 'active';
        return value === 'true';
      };

      // The seek bar crossing a chapter mark, and the volume reaching an end, while a finger moves it.
      const sliderMoved = (el, before) => {
        const now = Number(el.getAttribute('aria-valuenow'));
        const was = Number(before);
        const max = Number(el.getAttribute('aria-valuemax'));
        if (!Number.isFinite(now) || !Number.isFinite(was) || !(max > 0) || now === was) return;
        if (el.matches('[data-ui="volume-bar"]')) {
          if ((now <= 0 && was > 0) || (now >= max && was < max)) send('selection');
          return;
        }
        const marks = el.querySelectorAll('[data-ui="seek-bar-chapter"]');
        if (!marks.length) return;
        const lo = Math.min(now, was) / max;
        const hi = Math.max(now, was) / max;
        for (const mark of marks) {
          const at = parseFloat(mark.style.left) / 100;
          if (at > 0 && at > lo && at <= hi) return send('selection');
        }
      };

      const changed = (m) => {
        const el = m.target;
        if (!(el instanceof Element) || quiet(el)) return;
        const attr = m.attributeName;
        const value = el.getAttribute(attr);
        if (attr === 'aria-valuenow') return held() && el.getAttribute('role') === 'slider' && sliderMoved(el, m.oldValue);
        if (!byUser()) return;
        // A favourite or watched mark, on or off: a light tap, as it lands.
        if (attr === 'data-active' && el.matches('[data-ui="item-action"], [data-ui="live-favourite"]')) {
          if ((value === null) !== (m.oldValue === null)) send('light');
          return;
        }
        // A switch ticks both ways, as UISwitch does.
        if (attr === 'aria-checked' && el.getAttribute('role') === 'switch') {
          if (value !== m.oldValue) send('selection');
          return;
        }
        if (attr === 'data-active' && !el.matches('[data-ui="rating-picker"]')) return;
        if (attr === 'data-state' && el.getAttribute('role') === 'switch') return;
        // A tab, pill, filter, option or preset becoming the chosen one.
        if (on(attr, value) && !on(attr, m.oldValue)) send('selection');
      };

      const SHOWN = {
        'seek-flash': 'light',
        'party-reaction-sent': 'light',
        // Firm enough to feel without looking, as other players' hold for 2× is: soft was too faint.
        'player-held-speed': 'medium',
        'player-lock': 'medium',
        'still-watching': 'warning',
        'player-error': 'error',
        'connection-note': 'error',
      };
      // Outcomes the page shows by itself, which play whoever caused them; the rest need a finger.
      const ALWAYS = new Set(['still-watching', 'player-error', 'party-reaction-sent']);
      const shown = (el) => {
        const name = el.getAttribute('data-ui');
        if (name === 'item-menu') {
          // A long press: the finger is still down as the menu opens. A tap on More plays nothing.
          // Medium, as firm as iOS's own context menus: a light one was too faint to notice.
          if (down) send('medium');
          return;
        }
        const kind = SHOWN[name];
        if (kind && (ALWAYS.has(name) || byUser())) send(kind);
      };
      const signInError = (el) =>
        el.classList && el.classList.contains('text-red-300') && el.closest('[data-ui="auth-card"]');
      const gone = (el) => {
        const name = el.getAttribute('data-ui');
        if (name === 'player-lock' && byUser()) send('medium');
        // Quick Connect accepted: its code goes, and the sign-in screen with it. Cancelled, the card stays.
        if (name === 'quick-connect-code')
          setTimeout(() => {
            if (!document.querySelector('[data-ui="auth-card"]')) send('success');
          }, 600);
      };
      // Only the elements hooked, so a page's worth of new cards costs one query.
      const hooks = (names) => names.map((n) => `[data-ui="${n}"]`).join(',');
      const SHOWN_HOOKS = hooks([...Object.keys(SHOWN), 'item-menu']);
      const GONE_HOOKS = hooks(['player-lock', 'quick-connect-code']);
      const each = (node, selector, fn) => {
        if (!(node instanceof Element)) return;
        if (node.matches(selector)) fn(node);
        for (const el of node.querySelectorAll(selector)) fn(el);
      };

      const watch = () => {
        new MutationObserver((list) => {
          for (const m of list) {
            if (m.type === 'attributes') {
              changed(m);
              continue;
            }
            for (const node of m.addedNodes) {
              each(node, SHOWN_HOOKS, shown);
              if (node instanceof Element && signInError(node)) send('error');
            }
            for (const node of m.removedNodes) each(node, GONE_HOOKS, gone);
          }
        }).observe(document.body, {
          subtree: true,
          childList: true,
          attributes: true,
          attributeOldValue: true,
          attributeFilter: [
            'aria-selected', 'aria-pressed', 'aria-checked', 'data-selected', 'data-state', 'data-active', 'aria-valuenow',
          ],
        });
      };
      if (document.body) watch();
      else addEventListener('DOMContentLoaded', watch, { once: true });
    })();
    """
}
