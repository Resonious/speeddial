/// Preload script injected into browser tabs via
/// `Page.addScriptToEvaluateOnNewDocument` + `Runtime.addBinding('__sdFocus')`.
///
/// Reports focused text-editable elements so mobile clients can pop a native
/// keyboard / IME / password-autofill bar. Password inputs NEVER echo their
/// current value back over the wire (only `hasValue: true/false`).
library;

/// Name of the CDP `Runtime.addBinding` callback invoked by the focus hook.
const String kBrowserFocusBindingName = '__sdFocus';

/// Name of the CDP `Runtime.addBinding` callback invoked when a `<select>`
/// popup dropdown is intercepted so clients can render a native picker sheet.
const String kBrowserSelectBindingName = '__sdSelect';

/// Self-contained, idempotent JS focus + `<select>` dropdown observer.
const String kBrowserFocusHookScript = r'''
(() => {
  if (window.__sdFocusHookInstalled) return;
  window.__sdFocusHookInstalled = true;

  const EDITABLE_TYPES = new Set([
    'text', 'search', 'url', 'tel', 'email', 'password', 'number', ''
  ]);

  function deepActiveElement(root) {
    let el = root && root.activeElement;
    while (el && el.shadowRoot && el.shadowRoot.activeElement) {
      el = el.shadowRoot.activeElement;
    }
    return el || null;
  }

  function classify(el) {
    if (!el || el.nodeType !== 1) return null;
    const tag = el.tagName ? el.tagName.toUpperCase() : '';
    if (tag === 'TEXTAREA') {
      return {
        inputType: 'textarea',
        autocomplete: el.getAttribute('autocomplete') || null,
        placeholder: el.getAttribute('placeholder') || null,
        value: typeof el.value === 'string' ? el.value : '',
        hasValue: typeof el.value === 'string' && el.value.length > 0,
        selectionStart: typeof el.selectionStart === 'number' ? el.selectionStart : null,
        selectionEnd: typeof el.selectionEnd === 'number' ? el.selectionEnd : null,
      };
    }
    if (tag === 'INPUT') {
      const rawType = (el.getAttribute('type') || 'text').toLowerCase();
      if (!EDITABLE_TYPES.has(rawType)) return null;
      const isPassword = rawType === 'password';
      const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
      const inputType = ac === 'one-time-code' ? 'one-time-code' : (rawType || 'text');
      const val = typeof el.value === 'string' ? el.value : '';
      return {
        inputType,
        autocomplete: el.getAttribute('autocomplete') || null,
        placeholder: el.getAttribute('placeholder') || null,
        value: isPassword ? '' : val,
        hasValue: val.length > 0,
        selectionStart: isPassword ? null : (typeof el.selectionStart === 'number' ? el.selectionStart : null),
        selectionEnd: isPassword ? null : (typeof el.selectionEnd === 'number' ? el.selectionEnd : null),
      };
    }
    if (el.isContentEditable) {
      const val = (el.innerText || el.textContent || '').slice(0, 4000);
      return {
        inputType: 'textarea',
        autocomplete: null,
        placeholder: el.getAttribute('aria-placeholder') || el.getAttribute('placeholder') || null,
        value: val,
        hasValue: val.length > 0,
        selectionStart: null,
        selectionEnd: null,
      };
    }
    return null;
  }

  let timer = null;
  function report(delayMs) {
    if (typeof window.__sdFocus !== 'function') return;
    const send = () => {
      timer = null;
      try {
        const el = deepActiveElement(document);
        const info = classify(el);
        if (!info) {
          window.__sdFocus(JSON.stringify({ focused: false }));
          return;
        }
        window.__sdFocus(JSON.stringify({ focused: true, ...info }));
      } catch (_) {}
    };
    if (timer) clearTimeout(timer);
    if (delayMs > 0) {
      timer = setTimeout(send, delayMs);
    } else {
      send();
    }
  }

  document.addEventListener('focusin', () => report(0), true);
  document.addEventListener('focusout', () => report(150), true);
  document.addEventListener('input', () => report(60), true);
  document.addEventListener('change', () => report(0), true);
  if (deepActiveElement(document)) report(0);

  // Intercept popup <select> dropdowns so Chromium does not open an off-screen
  // native X11 menu window that the remote client cannot see or tap.
  const activeSelects = new Map();
  let nextSelectId = 1;
  let lastSelectOpenAt = 0;
  let lastSelectEl = null;

  function isPopupSelect(el) {
    if (!el || el.nodeType !== 1) return false;
    if (!el.tagName || el.tagName.toUpperCase() !== 'SELECT') return false;
    if (el.disabled) return false;
    if (typeof el.size === 'number' && el.size > 1) return false;
    return true;
  }

  function findSelectFromEvent(event) {
    if (typeof event.composedPath === 'function') {
      const path = event.composedPath();
      for (let i = 0; i < path.length; i++) {
        if (isPopupSelect(path[i])) return path[i];
      }
    }
    let cur = event.target;
    while (cur && cur.nodeType === 1) {
      if (isPopupSelect(cur)) return cur;
      cur = cur.parentElement;
    }
    return null;
  }

  function labelForSelect(el) {
    const aria = (el.getAttribute('aria-label') || '').trim();
    if (aria) return aria;
    const labelledBy = (el.getAttribute('aria-labelledby') || '').trim();
    if (labelledBy) {
      const parts = labelledBy.split(/\s+/).map((id) => {
        const ref = document.getElementById(id);
        return ref ? (ref.textContent || '').trim() : '';
      }).filter(Boolean);
      if (parts.length) return parts.join(' ');
    }
    if (el.labels && el.labels.length > 0) {
      const lbl = el.labels[0];
      const clone = lbl.cloneNode(true);
      clone.querySelectorAll('select,option').forEach((n) => n.remove());
      const txt = (clone.textContent || '').trim();
      if (txt) return txt;
    }
    return (el.getAttribute('title') || el.getAttribute('name') || '').trim() || null;
  }

  function openNativeSelect(el, event) {
    if (typeof window.__sdSelect !== 'function') return;
    event.preventDefault();
    const now = Date.now();
    if (el === lastSelectEl && now - lastSelectOpenAt < 300) {
      return;
    }
    lastSelectEl = el;
    lastSelectOpenAt = now;
    try { el.focus(); } catch (_) {}

    const selectId = nextSelectId++;
    activeSelects.set(selectId, el);
    while (activeSelects.size > 16) {
      const oldestKey = activeSelects.keys().next().value;
      activeSelects.delete(oldestKey);
    }

    const opts = [];
    const list = el.options || [];
    const limit = Math.min(list.length, 500);
    for (let i = 0; i < limit; i++) {
      const opt = list[i];
      const parent = opt.parentElement;
      const inGroup = parent && parent.tagName && parent.tagName.toUpperCase() === 'OPTGROUP';
      const group = inGroup ? ((parent.label || '').trim() || null) : null;
      const disabled = Boolean(opt.disabled || (inGroup && parent.disabled));
      const label = (opt.label || opt.textContent || '').trim();
      opts.push({
        index: i,
        label,
        value: typeof opt.value === 'string' ? opt.value : '',
        group,
        disabled,
        selected: Boolean(opt.selected),
      });
    }

    try {
      window.__sdSelect(JSON.stringify({
        selectId,
        label: labelForSelect(el),
        multiple: Boolean(el.multiple),
        options: opts,
      }));
    } catch (_) {}
  }

  document.addEventListener('mousedown', (event) => {
    if (event.button !== 0) return;
    const sel = findSelectFromEvent(event);
    if (sel) openNativeSelect(sel, event);
  }, true);

  document.addEventListener('click', (event) => {
    const sel = findSelectFromEvent(event);
    if (sel) openNativeSelect(sel, event);
  }, true);

  document.addEventListener('keydown', (event) => {
    if (event.ctrlKey || event.altKey || event.metaKey) return;
    if (event.key !== ' ' && event.key !== 'Enter' &&
        event.key !== 'ArrowDown' && event.key !== 'ArrowUp') {
      return;
    }
    const sel = findSelectFromEvent(event);
    if (sel) openNativeSelect(sel, event);
  }, true);

  window.__sdResolveSelect = (selectId, selectedIndices) => {
    const el = activeSelects.get(selectId);
    activeSelects.delete(selectId);
    if (!el || !el.isConnected || selectedIndices == null) return false;
    const list = el.options || [];
    if (el.multiple) {
      const chosen = new Set(selectedIndices);
      for (let i = 0; i < list.length; i++) {
        if (!list[i].disabled) {
          list[i].selected = chosen.has(i);
        }
      }
    } else if (Array.isArray(selectedIndices) && selectedIndices.length > 0) {
      const idx = selectedIndices[0];
      if (idx >= 0 && idx < list.length && !list[idx].disabled) {
        const nextVal = list[idx].value;
        el.selectedIndex = idx;
        const desc = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value');
        if (desc && typeof desc.set === 'function') {
          desc.set.call(el, nextVal);
        }
      } else {
        return false;
      }
    } else {
      return false;
    }
    el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    el.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
    return true;
  };
})();
''';
