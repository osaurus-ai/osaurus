//
//  BrowserPageScripts.swift
//  OsaurusCore — Native Browser Use
//
//  The JavaScript behind Browser Use's page engine. Everything here runs in
//  a private `WKContentWorld`, so the page cannot see or tamper with the id
//  map, and every call receives its inputs as `callAsyncJavaScript`
//  arguments rather than interpolated source.
//
//  One library (`library`) installs `globalThis.__osu` on first use in each
//  document; each entry point is a short body that ensures the library and
//  calls one function. The page-world `activityScript` only counts in-flight
//  requests for the settle check.
//

import Foundation

enum BrowserPageScripts {
    /// Name of the isolated world all automation runs in.
    static let worldName = "osaurus-browser"
    /// Message handler the page-world activity counter posts to.
    static let activityHandlerName = "osaurusActivity"

    /// A call body: install the library if this document doesn't have it,
    /// then run `call` (an expression using the `args` argument).
    static func body(_ call: String) -> String {
        "if (!globalThis.__osu) {\n\(library)\n}\nglobalThis.__osu.base(args.base || 0);\nreturn await \(call);"
    }

    static let observe = body("globalThis.__osu.observe(args)")
    static let describe = body("globalThis.__osu.describeId(args)")
    static let click = body("globalThis.__osu.click(args)")
    static let type = body("globalThis.__osu.type(args)")
    static let typed = body("globalThis.__osu.typed(args)")
    static let select = body("globalThis.__osu.select(args)")
    static let key = body("globalThis.__osu.key(args)")
    static let scroll = body("globalThis.__osu.scroll(args)")
    static let quiet = body("globalThis.__osu.quiet(args)")
    static let highlight = body("globalThis.__osu.highlight(args)")
    static let findText = body("globalThis.__osu.findText(args)")

    /// Page-world request counter. Posts +1 / -1 so the settle check can
    /// wait for in-flight fetch and XHR traffic. A page that fakes these
    /// messages can only make the settle wait shorter or longer, never act.
    static let activityScript = #"""
        (function () {
          if (window.__osuActivityInstalled) return;
          window.__osuActivityInstalled = true;
          var post = function (d) {
            try { window.webkit.messageHandlers.osaurusActivity.postMessage(d); } catch (e) {}
          };
          var origFetch = window.fetch;
          if (origFetch) {
            window.fetch = function () {
              post(1);
              var settled = false;
              var done = function () { if (!settled) { settled = true; post(-1); } };
              try {
                return origFetch.apply(this, arguments).then(
                  function (r) { done(); return r; },
                  function (e) { done(); throw e; });
              } catch (e) { done(); throw e; }
            };
          }
          var XHR = window.XMLHttpRequest;
          if (XHR && XHR.prototype) {
            var origSend = XHR.prototype.send;
            XHR.prototype.send = function () {
              post(1);
              var settled = false;
              this.addEventListener('loadend', function () { if (!settled) { settled = true; post(-1); } });
              return origSend.apply(this, arguments);
            };
          }
        })();
        """#

    /// The engine. Plain ES2020; no page globals are read or written.
    static let library = #"""
        const S = globalThis.__osu = {};
        S.nextId = 0;
        S.byId = new Map();
        S.ids = new WeakMap();
        S.lastSeen = null;
        S.mutations = 0;
        S.lastMutation = Date.now();
        S.host = null;

        S.base = (b) => { if (b > S.nextId) S.nextId = b; };

        const SKIP_TAGS = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link', 'title', 'svg', 'canvas', 'video', 'audio', 'object', 'embed', 'map', 'datalist']);
        const INPUT_ROLES = {
          checkbox: 'checkbox', radio: 'radio', range: 'slider', button: 'button', submit: 'button',
          reset: 'button', image: 'button', search: 'searchbox', email: 'textbox', tel: 'textbox',
          text: 'textbox', url: 'textbox', password: 'password', number: 'spinbutton', date: 'date',
          'datetime-local': 'date', month: 'date', week: 'date', time: 'time', color: 'color', file: 'file'
        };
        const CONTROL_ROLES = new Set([
          'link', 'button', 'checkbox', 'radio', 'slider', 'searchbox', 'textbox', 'password',
          'spinbutton', 'date', 'time', 'color', 'file', 'select', 'listbox', 'combobox', 'menuitem',
          'menuitemcheckbox', 'menuitemradio', 'option', 'tab', 'switch', 'treeitem'
        ]);
        const TEXT_ENTRY = new Set(['textbox', 'searchbox', 'password', 'spinbutton', 'date', 'time', 'combobox']);
        const INLINE_DISPLAYS = new Set(['inline', 'inline-block', 'inline-flex', 'inline-grid', 'contents', 'none']);

        function clean(s, max) {
          if (s === null || s === undefined) return '';
          s = String(s).replace(/\s+/g, ' ').trim();
          if (max && s.length > max) s = s.slice(0, max - 1) + '…';
          return s;
        }

        function idFor(el) {
          let id = S.ids.get(el);
          if (id === undefined) {
            id = ++S.nextId;
            S.ids.set(el, id);
            S.byId.set(id, new WeakRef(el));
          }
          return id;
        }

        S.resolve = (id) => {
          const ref = S.byId.get(id);
          const el = ref && ref.deref();
          if (!el || !el.isConnected) return null;
          return el;
        };

        function isHost(node) { return S.host && (node === S.host); }

        function installObserver() {
          if (S.observer) return;
          S.observer = new MutationObserver((records) => {
            let counted = 0;
            for (const r of records) {
              if (isHost(r.target)) continue;
              if (r.type === 'childList') {
                const nodes = [...r.addedNodes, ...r.removedNodes];
                if (nodes.length && nodes.every(isHost)) continue;
              }
              counted++;
            }
            if (counted) { S.mutations += counted; S.lastMutation = Date.now(); }
          });
          S.observer.observe(document, { subtree: true, childList: true, attributes: true, characterData: true });
        }
        installObserver();

        function styleOf(el) {
          const win = (el.ownerDocument && el.ownerDocument.defaultView) || window;
          try { return win.getComputedStyle(el); } catch (e) { return null; }
        }

        // Whether the subtree under el can render at all (display, visibility, opacity).
        function rendered(el) {
          if (typeof el.checkVisibility === 'function') {
            try { return el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true }); } catch (e) {}
          }
          const st = styleOf(el);
          if (!st) return true;
          return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
        }

        const NESTED_CONTROLS = 'a[href], button, input, select, textarea, [role="button"], [role="link"], [role="checkbox"], [role="tab"], [role="menuitem"], [role="option"], [role="switch"]';

        // Whether el occupies space. An inline link wrapping block children
        // can report an empty rect while its children are visible.
        function hasBox(el) {
          const r = el.getBoundingClientRect();
          if (r.width > 0 && r.height > 0) return true;
          for (const c of el.children) {
            const cr = c.getBoundingClientRect();
            if (cr.width > 0 && cr.height > 0) return true;
          }
          return false;
        }

        function roleOf(el) {
          const explicit = (el.getAttribute('role') || '').trim().split(/\s+/)[0].toLowerCase();
          if (explicit && explicit !== 'presentation' && explicit !== 'none' && explicit !== 'generic') return explicit;
          const tag = el.localName;
          if (tag === 'a' && el.hasAttribute('href')) return 'link';
          if (tag === 'button') return 'button';
          if (tag === 'input') {
            const t = (el.getAttribute('type') || 'text').toLowerCase();
            if (t === 'hidden') return null;
            return INPUT_ROLES[t] || 'textbox';
          }
          if (tag === 'select') return el.multiple ? 'listbox' : 'select';
          if (tag === 'textarea') return 'textbox';
          if (tag === 'summary') return 'button';
          if (/^h[1-6]$/.test(tag)) return 'heading';
          if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return 'textbox';
          return null;
        }

        function isPointerRoot(el) {
          const st = styleOf(el);
          if (!st || st.cursor !== 'pointer') return false;
          const parent = el.parentElement;
          if (!parent) return true;
          const ps = styleOf(parent);
          return !ps || ps.cursor !== 'pointer';
        }

        // The control role for el, or null when it isn't a control.
        function controlRole(el) {
          const role = roleOf(el);
          if (role && CONTROL_ROLES.has(role)) return role;
          if (role === 'heading') return null;
          const tag = el.localName;
          if (tag === 'label' || tag === 'body' || tag === 'html') return null;
          if (el.hasAttribute('onclick')) return 'clickable';
          const tabindex = el.getAttribute('tabindex');
          if (tabindex !== null && parseInt(tabindex, 10) >= 0 && clean(el.innerText || el.getAttribute('aria-label'), 2)) return 'clickable';
          if (isPointerRoot(el) && clean(el.innerText || el.getAttribute('aria-label') || el.getAttribute('title'), 2)) return 'clickable';
          return null;
        }

        // Text of a label, without the text of the control it wraps.
        function labelText(label, control) {
          let out = '';
          const walk = (n) => {
            for (const c of n.childNodes) {
              if (c === control) continue;
              if (c.nodeType === 3) out += c.textContent + ' ';
              else if (c.nodeType === 1 && !['select', 'option', 'script', 'style'].includes(c.localName)) walk(c);
            }
          };
          walk(label);
          return out;
        }

        function nameOf(el, role) {
          let n = '';
          const doc = el.ownerDocument || document;
          const labelledBy = el.getAttribute('aria-labelledby');
          if (labelledBy) {
            n = labelledBy.split(/\s+/).map((i) => { const t = doc.getElementById(i); return t ? t.textContent : ''; }).join(' ');
          }
          if (!clean(n)) n = el.getAttribute('aria-label') || '';
          if (!clean(n) && el.labels && el.labels.length) n = Array.from(el.labels).map((l) => labelText(l, el)).join(' ');
          const tag = el.localName;
          const type = (el.getAttribute('type') || '').toLowerCase();
          if (!clean(n) && tag === 'input' && ['button', 'submit', 'reset'].includes(type)) n = el.value || (type === 'submit' ? 'Submit' : type === 'reset' ? 'Reset' : '');
          if (!clean(n) && tag === 'input' && type === 'image') n = el.getAttribute('alt') || '';
          if (!clean(n) && !TEXT_ENTRY.has(role) && tag !== 'select') n = el.innerText || el.textContent || '';
          if (!clean(n)) { const img = el.querySelector && el.querySelector('img[alt]'); if (img) n = img.getAttribute('alt'); }
          if (!clean(n)) n = el.getAttribute('title') || el.getAttribute('placeholder') || '';
          if (!clean(n) && TEXT_ENTRY.has(role)) n = el.getAttribute('name') || '';
          return clean(n, 80);
        }

        function valueOf(el, role) {
          const tag = el.localName;
          if (role === 'password') return el.value ? '••••••' : '';
          if (tag === 'select') {
            return Array.from(el.selectedOptions || []).map((o) => clean(o.text, 60)).join(', ');
          }
          if (tag === 'input') {
            const t = (el.getAttribute('type') || 'text').toLowerCase();
            if (['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file'].includes(t)) return undefined;
            return clean(el.value, 200);
          }
          if (tag === 'textarea') return clean(el.value, 400);
          if (role === 'textbox' && el.isContentEditable) return clean(el.innerText, 400);
          const vt = el.getAttribute('aria-valuetext') || el.getAttribute('aria-valuenow');
          if (vt) return clean(vt, 60);
          return undefined;
        }

        function isDisabled(el) {
          try { if (el.matches(':disabled')) return true; } catch (e) {}
          return el.getAttribute('aria-disabled') === 'true';
        }

        function statesOf(el, role) {
          const s = [];
          const tag = el.localName;
          const type = (el.getAttribute('type') || '').toLowerCase();
          if (tag === 'input' && (type === 'checkbox' || type === 'radio')) {
            s.push(el.indeterminate ? 'mixed' : (el.checked ? 'checked' : 'unchecked'));
          } else if (['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio'].includes(role)) {
            const c = el.getAttribute('aria-checked');
            s.push(c === 'true' ? 'checked' : c === 'mixed' ? 'mixed' : 'unchecked');
          }
          if (isDisabled(el)) s.push('disabled');
          if (el.required || el.getAttribute('aria-required') === 'true') s.push('required');
          if (el.readOnly && TEXT_ENTRY.has(role)) s.push('readonly');
          const exp = el.getAttribute('aria-expanded');
          if (exp === 'true') s.push('expanded'); else if (exp === 'false') s.push('collapsed');
          if (el.getAttribute('aria-selected') === 'true' || el.getAttribute('aria-pressed') === 'true') s.push('selected');
          if (el.getAttribute('aria-current') && el.getAttribute('aria-current') !== 'false') s.push('current');
          let invalid = el.getAttribute('aria-invalid') === 'true';
          try { if (!invalid && el.willValidate && el.value && !el.validity.valid) invalid = true; } catch (e) {}
          if (invalid) s.push('invalid');
          if (deepActive() === el) s.push('focused');
          return s;
        }

        function deepActive() {
          let a = document.activeElement;
          while (a) {
            if (a.shadowRoot && a.shadowRoot.activeElement) { a = a.shadowRoot.activeElement; continue; }
            if (a.localName === 'iframe') {
              let d = null; try { d = a.contentDocument; } catch (e) {}
              if (d && d.activeElement && d.activeElement !== d.body) { a = d.activeElement; continue; }
            }
            break;
          }
          return a;
        }

        function shortHref(el) {
          const raw = el.getAttribute('href');
          if (!raw || raw.startsWith('javascript:')) return undefined;
          let href = el.href || raw;
          try {
            const u = new URL(href, location.href);
            href = u.host === location.host ? (u.pathname + u.search + u.hash) : u.href;
          } catch (e) {}
          return clean(href, 80);
        }

        function controlInfo(el, role) {
          const info = { t: 'c', id: idFor(el), role: role, name: nameOf(el, role), states: statesOf(el, role) };
          const v = valueOf(el, role);
          if (v !== undefined) info.value = v;
          if (el.localName === 'select') {
            const opts = Array.from(el.options).map((o) => clean(o.text, 40)).filter((t) => t.length);
            info.options = opts.slice(0, 10);
            info.more = Math.max(0, opts.length - 10);
          }
          if (role === 'link') { const h = shortHref(el); if (h) info.href = h; }
          return info;
        }

        // A hidden native checkbox/radio whose visible label stands in for it.
        function proxyLabel(el) {
          if (el.localName !== 'input' || !el.labels) return null;
          const t = (el.getAttribute('type') || '').toLowerCase();
          if (t !== 'checkbox' && t !== 'radio') return null;
          for (const l of el.labels) if (rendered(l) && hasBox(l)) return l;
          return null;
        }

        S.observe = (args) => {
          const maxItems = args.maxItems || 1500;
          const items = [];
          let buf = '';
          let visited = 0;
          let truncated = false;
          const seen = new Set();
          const flush = () => {
            const t = clean(buf);
            buf = '';
            if (!t) return;
            const last = items[items.length - 1];
            if (last && last.t === 'x' && last.text === t) return;
            items.push({ t: 'x', text: t });
          };
          const push = (item) => {
            if (items.length >= maxItems) { truncated = true; return; }
            items.push(item);
          };
          const walkChildren = (parent) => {
            const kids = parent.localName === 'slot' ? parent.assignedNodes({ flatten: true }) : parent.childNodes;
            for (const n of kids) { if (truncated) return; walk(n); }
          };
          const walk = (node) => {
            if (truncated) return;
            if (++visited > 40000) { truncated = true; return; }
            if (node.nodeType === 3) { buf += node.textContent; return; }
            if (node.nodeType !== 1) return;
            const el = node;
            if (isHost(el) || SKIP_TAGS.has(el.localName)) return;
            // Slots have no box of their own (display: contents).
            if (el.localName === 'slot') {
              if (el.assignedNodes({ flatten: true }).length) walkChildren(el);
              else for (const n of el.childNodes) walk(n);
              return;
            }
            if (!rendered(el)) {
              const proxy = proxyLabel(el);
              if (proxy && !seen.has(el)) {
                flush(); seen.add(el); push(controlInfo(el, roleOf(el)));
              }
              return;
            }
            const st = styleOf(el);
            const block = !st || !INLINE_DISPLAYS.has(st.display);
            let role = controlRole(el);
            // A custom listbox is a container; its options are the controls.
            if (role === 'listbox' && el.localName !== 'select') role = null;
            // A clickable card that holds real controls is a container too.
            if (role === 'clickable' && el.querySelector(NESTED_CONTROLS)) role = null;
            if (role) {
              if (!seen.has(el) && (hasBox(el) || proxyLabel(el))) {
                flush();
                seen.add(el);
                push(controlInfo(el, role));
              }
              return;
            }
            if (roleOf(el) === 'heading') {
              flush();
              const level = parseInt(el.getAttribute('aria-level') || (el.localName[1] || '2'), 10) || 2;
              const text = clean(el.innerText || el.textContent, 200);
              if (text) push({ t: 'h', level: level, text: text });
              return;
            }
            if (el.localName === 'label' && el.control) {
              // The label's text is the control's name; don't repeat it as page text.
              if (el.contains(el.control)) walk(el.control);
              return;
            }
            if (block) flush();
            if (el.localName === 'br') { flush(); return; }
            if (el.localName === 'iframe') {
              let doc = null;
              try { doc = el.contentDocument; } catch (e) { doc = null; }
              if (doc && doc.body) { flush(); walk(doc.body); flush(); }
              else if (el.src) { flush(); push({ t: 'f', src: clean(el.src, 120) }); }
              return;
            }
            if (el.localName === 'img') {
              const alt = clean(el.getAttribute('alt'), 80);
              if (alt && hasBox(el)) buf += ' ' + alt + ' ';
              return;
            }
            if (el.shadowRoot) walkChildren(el.shadowRoot); else walkChildren(el);
            if (block) flush();
          };
          if (document.body) walk(document.body);
          flush();
          const fresh = [];
          for (const it of items) {
            if (it.t !== 'c') continue;
            if (S.lastSeen && !S.lastSeen.has(it.id)) it.isNew = true;
            fresh.push(it.id);
          }
          S.lastSeen = new Set(fresh);
          const vh = window.innerHeight || 1;
          const scroller = document.scrollingElement || document.documentElement;
          const total = Math.max(scroller ? scroller.scrollHeight : vh, vh);
          return {
            url: location.href,
            title: document.title || '',
            screen: Math.min(Math.floor((window.scrollY || 0) / vh) + 1, Math.max(1, Math.ceil(total / vh))),
            screens: Math.max(1, Math.ceil(total / vh - 0.05)),
            items: items,
            truncated: truncated,
            nextId: S.nextId,
            ready: document.readyState
          };
        };

        function describe(el) {
          const role = controlRole(el) || roleOf(el) || el.localName;
          return { id: idFor(el), role: role, name: nameOf(el, role) };
        }

        S.describeId = (args) => {
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const d = describe(el);
          d.states = statesOf(el, d.role);
          const v = valueOf(el, d.role);
          if (v !== undefined) d.value = v;
          d.nextId = S.nextId;
          return d;
        };

        function closestControl(el) {
          let n = el;
          while (n && n.nodeType === 1) {
            if (controlRole(n)) return n;
            n = n.parentElement || (n.getRootNode && n.getRootNode().host) || null;
          }
          return null;
        }

        function composedContains(outer, inner) {
          let n = inner;
          while (n) {
            if (n === outer) return true;
            n = n.parentNode || (n.host || null);
          }
          return false;
        }

        function deepHit(doc, x, y) {
          let hit = doc.elementFromPoint(x, y);
          while (hit && hit.shadowRoot) {
            const inner = hit.shadowRoot.elementFromPoint(x, y);
            if (!inner || inner === hit) break;
            hit = inner;
          }
          return hit;
        }

        const nextFrame = () => new Promise((r) => requestAnimationFrame(() => r()));
        const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

        function line(d) { return '[' + d.id + '] ' + d.role + (d.name ? ' "' + d.name + '"' : ''); }

        // What sits on top of a click target, named so the model can act on
        // it: the covering control itself, or the controls inside the
        // fixed/sticky overlay (cookie banners, modals) that holds the hit.
        function coverDescription(hit) {
          const control = closestControl(hit);
          if (control) return line(describe(control));
          let overlay = null;
          for (let n = hit; n && n.nodeType === 1; n = n.parentElement || (n.getRootNode && n.getRootNode().host) || null) {
            const st = styleOf(n);
            if (st && (st.position === 'fixed' || st.position === 'sticky')) overlay = n;
            if (n.getAttribute('role') === 'dialog' || n.localName === 'dialog') overlay = n;
          }
          const scope = overlay || hit;
          const inner = Array.from(scope.querySelectorAll(NESTED_CONTROLS))
            .filter((c) => rendered(c) && hasBox(c) && !isDisabled(c)).slice(0, 3);
          if (inner.length) return 'an overlay with ' + inner.map((c) => line(describe(c))).join(', ');
          const text = clean(scope.innerText || scope.textContent, 60);
          return text ? 'an overlay showing "' + text + '"' : 'another element';
        }

        S.click = async (args) => {
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const role = controlRole(el) || roleOf(el) || el.localName;
          const name = nameOf(el, role);
          if (typeof args.expect === 'string' && args.expect !== name) {
            return { changed: true, role: role, name: name, nextId: S.nextId };
          }
          if (isDisabled(el)) return { error: 'disabled', nextId: S.nextId };
          const target = (!hasBox(el) || !rendered(el)) ? (proxyLabel(el) || el) : el;
          target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          await Promise.race([nextFrame(), sleep(50)]);
          const r = target.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0 || !rendered(target)) return { error: 'hidden', nextId: S.nextId };
          const doc = target.ownerDocument;
          const win = doc.defaultView || window;
          const x = r.left + Math.min(r.width / 2, Math.max(1, r.width - 1));
          const y = r.top + Math.min(r.height / 2, Math.max(1, r.height - 1));
          if (x < 0 || y < 0 || x > win.innerWidth || y > win.innerHeight) return { error: 'outside viewport', nextId: S.nextId };
          const hit = deepHit(doc, x, y);
          let eventTarget = target;
          if (hit) {
            const inside = composedContains(target, hit) || composedContains(hit, target);
            const ownLabel = hit.localName === 'label' && hit.control === el;
            if (!inside && !ownLabel) {
              return { error: 'covered', by: coverDescription(hit), nextId: S.nextId };
            }
            if (composedContains(target, hit)) eventTarget = hit;
          }
          if (args.native) {
            // The host sends a real mouse click here; map the point through
            // any same-origin frames to the top-level viewport.
            let px = x, py = y, w = win;
            while (w !== window && w.frameElement) {
              const fr = w.frameElement.getBoundingClientRect();
              px += fr.left + (w.frameElement.clientLeft || 0);
              py += fr.top + (w.frameElement.clientTop || 0);
              w = w.frameElement.ownerDocument.defaultView;
            }
            return { ok: true, role: role, name: name, point: [px, py], nextId: S.nextId };
          }
          const base = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: win, button: 0 };
          const pointer = Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, base);
          const fire = (type, Ctor, extra) => {
            try { eventTarget.dispatchEvent(new Ctor(type, Object.assign({}, Ctor === win.PointerEvent ? pointer : base, extra || {}))); } catch (e) {}
          };
          const P = win.PointerEvent || win.MouseEvent;
          fire('pointerover', P); fire('pointerenter', P, { bubbles: false });
          fire('mouseover', win.MouseEvent); fire('mouseenter', win.MouseEvent, { bubbles: false });
          fire('pointermove', P); fire('mousemove', win.MouseEvent);
          fire('pointerdown', P, { buttons: 1 }); fire('mousedown', win.MouseEvent, { buttons: 1 });
          let focusable = eventTarget;
          while (focusable && focusable.nodeType === 1 && !(focusable.tabIndex >= 0 || focusable.isContentEditable)) focusable = focusable.parentElement;
          if (focusable && focusable.focus) { try { focusable.focus({ preventScroll: true }); } catch (e) {} }
          fire('pointerup', P); fire('mouseup', win.MouseEvent);
          if (typeof eventTarget.click === 'function') eventTarget.click();
          else fire('click', win.MouseEvent, { detail: 1 });
          return { ok: true, role: role, name: name, nextId: S.nextId };
        };

        function setNativeValue(el, value) {
          const proto = el.localName === 'textarea' ? HTMLTextAreaElement.prototype
            : el.localName === 'select' ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
          const desc = Object.getOwnPropertyDescriptor(proto, 'value');
          if (desc && desc.set) desc.set.call(el, value); else el.value = value;
        }

        function editableValue(el) {
          return el.isContentEditable && el.localName !== 'input' && el.localName !== 'textarea' ? el.innerText : el.value;
        }

        S.type = async (args) => {
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const role = controlRole(el) || roleOf(el) || el.localName;
          if (role === 'password') return { error: 'password', nextId: S.nextId };
          if (el.localName === 'select') return S.select({ id: args.id, option: args.text });
          if (isDisabled(el)) return { error: 'disabled', nextId: S.nextId };
          if (el.readOnly) return { error: 'read-only', nextId: S.nextId };
          const tag = el.localName;
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          const isField = tag === 'textarea' || (tag === 'input' && !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'hidden'].includes(type));
          if (!isField && !el.isContentEditable) return { error: 'not a text field', nextId: S.nextId };
          const text = String(args.text);
          const clear = args.clear !== false;
          el.scrollIntoView({ block: 'center', behavior: 'instant' });
          try { el.focus({ preventScroll: true }); } catch (e) {}
          const segmented = ['date', 'datetime-local', 'month', 'week', 'time', 'color', 'range'].includes(type);
          if (args.native && !segmented) {
            // Focus and select here; the host types with real key events,
            // then calls typed() to finish.
            if (isField) {
              try {
                if (clear) el.select();
                else if (typeof el.setSelectionRange === 'function') el.setSelectionRange(el.value.length, el.value.length);
              } catch (e) {}
            } else {
              const sel = el.ownerDocument.getSelection();
              const range = el.ownerDocument.createRange();
              range.selectNodeContents(el);
              if (!clear) range.collapse(false);
              sel.removeAllRanges(); sel.addRange(range);
            }
            if (deepActive() !== el) return { error: 'not focusable', nextId: S.nextId };
            const multiline = tag === 'textarea' || !isField;
            return { ok: true, native: true, multiline: multiline, role: role, name: nameOf(el, role), nextId: S.nextId };
          }
          if (segmented) {
            setNativeValue(el, text);
            el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          } else if (!isField) {
            const sel = el.ownerDocument.getSelection();
            const range = el.ownerDocument.createRange();
            range.selectNodeContents(el);
            if (!clear) range.collapse(false);
            sel.removeAllRanges(); sel.addRange(range);
            let ok = false;
            try { ok = text.length ? el.ownerDocument.execCommand('insertText', false, text) : el.ownerDocument.execCommand('delete'); } catch (e) {}
            if (!ok) {
              el.textContent = clear ? text : (el.textContent + text);
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
            }
          } else {
            const before = el.value;
            try {
              if (clear) el.select();
              else if (typeof el.setSelectionRange === 'function') el.setSelectionRange(before.length, before.length);
            } catch (e) {}
            const expected = clear ? text : before + text;
            let ok = false;
            try {
              if (text.length) ok = el.ownerDocument.execCommand('insertText', false, text);
              else if (before.length && clear) ok = el.ownerDocument.execCommand('delete');
              else ok = true;
            } catch (e) {}
            if (!ok || el.value !== expected) {
              setNativeValue(el, expected);
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
            }
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          const value = clean(editableValue(el), 400);
          let submitted = false;
          if (args.submit) {
            const form = el.form || el.closest('form');
            if (form) {
              try { form.requestSubmit(); } catch (e) { form.submit(); }
              submitted = true;
            } else {
              await S.key({ key: 'Enter' });
              submitted = true;
            }
          }
          return { ok: true, role: role, name: nameOf(el, role), value: value, submitted: submitted, nextId: S.nextId };
        };

        // After native typing: commit like a blur would, and read back.
        S.typed = (args) => {
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const role = controlRole(el) || roleOf(el) || el.localName;
          if (args.commit) el.dispatchEvent(new Event('change', { bubbles: true }));
          return { ok: true, role: role, name: nameOf(el, role), value: clean(editableValue(el), 400), focused: deepActive() === el, nextId: S.nextId };
        };

        function norm(s) { return clean(s).toLowerCase(); }

        S.select = async (args) => {
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const role = controlRole(el) || roleOf(el) || el.localName;
          if (el.localName !== 'select') {
            return { error: 'not a select', role: role, name: nameOf(el, role), nextId: S.nextId };
          }
          if (isDisabled(el)) return { error: 'disabled', nextId: S.nextId };
          const opts = Array.from(el.options);
          const want = norm(args.option);
          const by = (f) => opts.filter(f);
          let matches = by((o) => o.text.trim() === String(args.option).trim() || o.value === String(args.option));
          if (!matches.length) matches = by((o) => norm(o.text) === want || norm(o.value) === want);
          if (!matches.length && want) matches = by((o) => norm(o.text).startsWith(want));
          if (!matches.length && want) matches = by((o) => norm(o.text).includes(want));
          const enabled = matches.filter((o) => !o.disabled);
          if (!enabled.length) {
            return { error: matches.length ? 'option disabled' : 'no such option', options: opts.map((o) => clean(o.text, 40)).filter((t) => t).slice(0, 40), nextId: S.nextId };
          }
          const pick = enabled[0];
          el.scrollIntoView({ block: 'center', behavior: 'instant' });
          try { el.focus({ preventScroll: true }); } catch (e) {}
          setNativeValue(el, pick.value);
          pick.selected = true;
          el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
          el.dispatchEvent(new Event('change', { bubbles: true }));
          return { ok: true, role: role, name: nameOf(el, role), value: clean(pick.text, 60), nextId: S.nextId };
        };

        const KEYS = {
          enter: ['Enter', 'Enter', 13], return: ['Enter', 'Enter', 13], escape: ['Escape', 'Escape', 27], esc: ['Escape', 'Escape', 27],
          tab: ['Tab', 'Tab', 9], backspace: ['Backspace', 'Backspace', 8], delete: ['Delete', 'Delete', 46],
          arrowup: ['ArrowUp', 'ArrowUp', 38], arrowdown: ['ArrowDown', 'ArrowDown', 40], arrowleft: ['ArrowLeft', 'ArrowLeft', 37],
          arrowright: ['ArrowRight', 'ArrowRight', 39], up: ['ArrowUp', 'ArrowUp', 38], down: ['ArrowDown', 'ArrowDown', 40],
          left: ['ArrowLeft', 'ArrowLeft', 37], right: ['ArrowRight', 'ArrowRight', 39], home: ['Home', 'Home', 36], end: ['End', 'End', 35],
          pageup: ['PageUp', 'PageUp', 33], pagedown: ['PageDown', 'PageDown', 34], space: [' ', 'Space', 32], ' ': [' ', 'Space', 32]
        };

        function isEditable(el) {
          if (!el) return false;
          if (el.isContentEditable) return true;
          if (el.localName === 'textarea') return true;
          if (el.localName === 'input') {
            const t = (el.getAttribute('type') || 'text').toLowerCase();
            return !['checkbox', 'radio', 'button', 'submit', 'reset', 'image', 'file', 'range', 'color'].includes(t);
          }
          return false;
        }

        function tabOrder() {
          const all = Array.from(document.querySelectorAll('a[href], button, input, select, textarea, summary, [tabindex], [contenteditable="true"]'));
          return all.filter((e) => e.tabIndex >= 0 && !isDisabled(e) && rendered(e) && hasBox(e))
            .sort((a, b) => (a.tabIndex || 0) === (b.tabIndex || 0) ? 0 : (a.tabIndex === 0 ? 1 : b.tabIndex === 0 ? -1 : a.tabIndex - b.tabIndex));
        }

        S.key = async (args) => {
          const parts = String(args.key).split('+').map((p) => p.trim()).filter((p) => p.length);
          const keyName = parts.pop() || '';
          const mods = new Set(parts.map((p) => p.toLowerCase()));
          const mapped = KEYS[keyName.toLowerCase()];
          const key = mapped ? mapped[0] : keyName;
          const code = mapped ? mapped[1] : (keyName.length === 1 ? (/[a-z]/i.test(keyName) ? 'Key' + keyName.toUpperCase() : (/[0-9]/.test(keyName) ? 'Digit' + keyName : '')) : keyName);
          const keyCode = mapped ? mapped[2] : (keyName.length === 1 ? keyName.toUpperCase().charCodeAt(0) : 0);
          const target = deepActive() || document.body;
          const win = (target.ownerDocument && target.ownerDocument.defaultView) || window;
          const opts = {
            key: key, code: code, keyCode: keyCode, which: keyCode, bubbles: true, cancelable: true, composed: true,
            ctrlKey: mods.has('ctrl') || mods.has('control'), shiftKey: mods.has('shift'),
            altKey: mods.has('alt') || mods.has('option'), metaKey: mods.has('meta') || mods.has('cmd') || mods.has('command')
          };
          const down = target.dispatchEvent(new win.KeyboardEvent('keydown', opts));
          const printable = key.length === 1 && !opts.ctrlKey && !opts.metaKey;
          let pressed = true;
          if (down && (printable || key === 'Enter')) pressed = target.dispatchEvent(new win.KeyboardEvent('keypress', opts));
          let action = null;
          if (down && pressed) {
            const doc = target.ownerDocument || document;
            if (key === 'Enter') {
              if (target.localName === 'textarea' || (target.isContentEditable && target.localName !== 'input')) {
                doc.execCommand('insertText', false, '\n'); action = 'newline';
              } else if (target.localName === 'input' && (target.form || target.closest('form'))) {
                const form = target.form || target.closest('form');
                try { form.requestSubmit(); } catch (e) { form.submit(); }
                action = 'submitted';
              } else if (target !== document.body && (target.localName === 'a' || target.localName === 'button' || controlRole(target))) {
                target.click(); action = 'activated';
              }
            } else if (key === 'Tab') {
              const order = tabOrder();
              const i = order.indexOf(target);
              const next = order.length ? order[(i + (opts.shiftKey ? -1 : 1) + order.length) % order.length] : null;
              if (next) { next.focus(); action = 'focus'; }
            } else if (key === 'Backspace' && isEditable(target)) {
              doc.execCommand('delete'); action = 'deleted';
            } else if (key === 'Delete' && isEditable(target)) {
              doc.execCommand('forwardDelete'); action = 'deleted';
            } else if (key === ' ' && !isEditable(target) && target !== document.body && controlRole(target)) {
              target.click(); action = 'activated';
            } else if (printable && isEditable(target)) {
              doc.execCommand('insertText', false, key); action = 'typed';
            } else if (!isEditable(target)) {
              const vh = window.innerHeight;
              const amounts = { PageDown: vh * 0.85, ' ': vh * 0.85, PageUp: -vh * 0.85, ArrowDown: 60, ArrowUp: -60 };
              if (key in amounts) { window.scrollBy({ top: amounts[key], behavior: 'instant' }); action = 'scrolled'; }
              else if (key === 'Home') { window.scrollTo({ top: 0, behavior: 'instant' }); action = 'scrolled'; }
              else if (key === 'End') { window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'instant' }); action = 'scrolled'; }
            }
          }
          target.dispatchEvent(new win.KeyboardEvent('keyup', opts));
          return { ok: true, prevented: !(down && pressed), action: action, nextId: S.nextId };
        };

        function scrollable(el) {
          const st = styleOf(el);
          if (!st) return false;
          return /(auto|scroll|overlay)/.test(st.overflowY + st.overflowX) && (el.scrollHeight > el.clientHeight + 4 || el.scrollWidth > el.clientWidth + 4);
        }

        S.scroll = async (args) => {
          const dir = String(args.direction || 'down').toLowerCase();
          let container = null;
          if (args.id) {
            let el = S.resolve(args.id);
            if (!el) return { error: 'gone', nextId: S.nextId };
            while (el && el.nodeType === 1 && !scrollable(el)) el = el.parentElement;
            container = el && el.nodeType === 1 && el !== document.body && el !== document.documentElement ? el : null;
          }
          const vertical = dir === 'up' || dir === 'down' || dir === 'top' || dir === 'bottom';
          const move = (c) => {
            const isWin = !c;
            const vh = isWin ? window.innerHeight : c.clientHeight;
            const vw = isWin ? window.innerWidth : c.clientWidth;
            const before = isWin ? [window.scrollX, window.scrollY] : [c.scrollLeft, c.scrollTop];
            const opts = { behavior: 'instant' };
            if (dir === 'top') Object.assign(opts, { top: 0 });
            else if (dir === 'bottom') Object.assign(opts, { top: 1e9 });
            const by = { down: [0, vh * 0.85], up: [0, -vh * 0.85], right: [vw * 0.85, 0], left: [-vw * 0.85, 0] }[dir];
            if (by) { if (isWin) window.scrollBy({ left: by[0], top: by[1], behavior: 'instant' }); else c.scrollBy({ left: by[0], top: by[1], behavior: 'instant' }); }
            else if (isWin) window.scrollTo(opts); else c.scrollTo(opts);
            const after = isWin ? [window.scrollX, window.scrollY] : [c.scrollLeft, c.scrollTop];
            return after[0] !== before[0] || after[1] !== before[1];
          };
          let moved = move(container);
          if (!moved && !container && vertical) {
            let best = null, bestArea = 0;
            for (const el of document.querySelectorAll('body *')) {
              if (el.scrollHeight <= el.clientHeight + 4 || !scrollable(el)) continue;
              const area = el.clientWidth * el.clientHeight;
              if (area > bestArea) { best = el; bestArea = area; }
            }
            if (best) { container = best; moved = move(best); }
          }
          return { ok: true, moved: moved, nextId: S.nextId };
        };

        S.quiet = () => ({
          ready: document.readyState,
          sinceMutation: Date.now() - S.lastMutation,
          mutations: S.mutations,
          nextId: S.nextId
        });

        S.highlight = (args) => {
          if (S.hlTimer) { clearTimeout(S.hlTimer); S.hlTimer = null; }
          if (!args.id) { if (S.host) { S.host.remove(); S.host = null; } return { ok: true, nextId: S.nextId }; }
          const el = S.resolve(args.id);
          if (!el) return { error: 'gone', nextId: S.nextId };
          const target = (!hasBox(el) && proxyLabel(el)) || el;
          let r = target.getBoundingClientRect();
          let frame = target.ownerDocument.defaultView && target.ownerDocument.defaultView.frameElement;
          while (frame) {
            const fr = frame.getBoundingClientRect();
            r = { left: r.left + fr.left, top: r.top + fr.top, width: r.width, height: r.height };
            frame = frame.ownerDocument.defaultView && frame.ownerDocument.defaultView.frameElement;
          }
          if (!S.host) {
            S.host = document.createElement('div');
            S.shadow = S.host.attachShadow({ mode: 'closed' });
            S.box = document.createElement('div');
            S.shadow.appendChild(S.box);
          }
          S.host.style.cssText = 'all: initial; position: fixed; inset: 0; pointer-events: none; z-index: 2147483647;';
          const pad = 3;
          S.box.style.cssText = 'position: fixed; box-sizing: border-box; border: 2px solid ' + (args.color || '#3b82f6') +
            '; border-radius: 5px; box-shadow: 0 0 0 4px rgba(59,130,246,0.25); pointer-events: none;' +
            'left:' + (r.left - pad) + 'px; top:' + (r.top - pad) + 'px; width:' + (r.width + pad * 2) + 'px; height:' + (r.height + pad * 2) + 'px;';
          if (!S.host.isConnected) document.documentElement.appendChild(S.host);
          const ms = args.ms === undefined ? 1200 : args.ms;
          if (ms > 0) S.hlTimer = setTimeout(() => { if (S.host) { S.host.remove(); S.host = null; } }, ms);
          return { ok: true, nextId: S.nextId };
        };

        S.findText = (args) => {
          const needle = String(args.text || '').toLowerCase();
          const body = document.body;
          if (!body) return { found: false, nextId: S.nextId };
          return { found: (body.innerText || '').toLowerCase().includes(needle), nextId: S.nextId };
        };
        """#
}
