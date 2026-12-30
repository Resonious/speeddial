/// Preload script injected into browser tabs via
/// `Page.addScriptToEvaluateOnNewDocument` + `Runtime.addBinding('__sdFocus')`.
///
/// Reports focused text-editable elements so mobile clients can pop a native
/// keyboard / IME / password-autofill bar. Password inputs NEVER echo their
/// current value back over the wire (only `hasValue: true/false`).
library;

/// Name of the CDP `Runtime.addBinding` callback invoked by the focus hook.
const String kBrowserFocusBindingName = '__sdFocus';

/// Self-contained, idempotent JS focus observer.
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
})();
''';
