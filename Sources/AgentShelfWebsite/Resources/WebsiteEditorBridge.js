(() => {
  'use strict';
  const config = __AGENTSHELF_EDITOR_CONFIG__;
  const fields = new Map(config.fields.map(field => [field.id, field]));
  const nodes = new Map();
  const lastValues = new Map(config.fields.map(field => [field.id, field.value]));
  const editedValues = new Map();
  const content = JSON.parse(document.querySelector('#site-content').textContent);
  const navigation = content.site.navigation;
  const works = Array.isArray(content.pages?.works?.entries) ? content.pages.works.entries : [];
  let recentBinding = null;
  const byteCount = value => new TextEncoder().encode(value).length;
  const handler = () => window.webkit?.messageHandlers?.agentShelfEditor;
  function plainText(element) {
    // contenteditable represents lines with DIV/P containers and a final BR
    // used only to position the caret. innerText adds H1/layout spacing, so
    // serialize these line containers without inventing paragraph-end breaks.
    const lines = [];
    let inline = '', hasInline = false;
    const children = Array.from(element.childNodes);
    for (const [index, child] of children.entries()) {
      if (child.nodeType === Node.TEXT_NODE && child.nodeValue) { inline += child.nodeValue; hasInline = true; }
      else if (child.nodeType === Node.ELEMENT_NODE) {
        if (child.tagName === 'DIV' || child.tagName === 'P') {
          if (hasInline) { lines.push(inline); inline = ''; hasInline = false; }
          lines.push(plainText(child));
        } else if (child.tagName === 'BR') {
          if (index !== children.length - 1) { inline += '\n'; hasInline = true; }
        } else {
          inline += plainText(child); hasInline = true;
        }
      }
    }
    if (hasInline) lines.push(inline);
    return lines.join('\n');
  }
  const text = node => {
    // WebKit reports innerText as empty inside a closed details element.
    // Keep the last authored value, including newlines, until it is opened again.
    const closed = node.closest('details:not([open])');
    if (closed && !closed.querySelector('summary')?.contains(node)) return lastValues.get(nodes.get(node)) ?? node.textContent ?? '';
    return plainText(node).replace(/\r\n?/g, '\n');
  };
  function send(node) {
    const id = nodes.get(node);
    if (!id || !config.editing) return;
    const value = text(node);
    if (byteCount(value) > config.maximumBytes) {
      node.textContent = lastValues.get(id);
      handler()?.postMessage({ nonce: config.nonce, kind: 'limit' });
      return;
    }
    const changed = lastValues.get(id) !== value;
    lastValues.set(id, value);
    for (const [other, otherID] of nodes) if (other !== node && otherID === id && text(other) !== value) other.textContent = value;
    if (changed) {
      editedValues.set(id, value);
      handler()?.postMessage({ nonce: config.nonce, id, value });
    }
  }
  function bind(node, id, renderedValue = fields.get(id)?.value, restoreLatest = false) {
    const field = fields.get(id);
    if (!node || !field || nodes.has(node)) return;
    // A rendered fallback such as “更多内容待补充” is not authored content.
    // Never serialize a placeholder or a derived duplicate back into a field.
    if (node.textContent !== renderedValue && (!restoreLatest || node.textContent !== lastValues.get(id))) return;
    nodes.set(node, id);
    if (restoreLatest && node.textContent !== lastValues.get(id)) node.textContent = lastValues.get(id);
    if (!config.editing) return;
    node.dataset.agentshelfField = id;
    node.contentEditable = 'plaintext-only';
    node.setAttribute('role', 'textbox');
    node.setAttribute('aria-label', field.label);
    node.setAttribute('aria-multiline', 'true');
    node.spellcheck = true;
  }
  function unbindRecent() {
    if (!recentBinding) return;
    for (const node of [recentBinding.title, recentBinding.description]) {
      if (!node || !nodes.has(node)) continue;
      nodes.delete(node);
      node.removeAttribute('data-agentshelf-field');
      node.removeAttribute('contenteditable');
      node.removeAttribute('role');
      node.removeAttribute('aria-label');
      node.removeAttribute('aria-multiline');
    }
    recentBinding = null;
  }
  function recentIndex(pane) {
    const steps = Array.from(pane.querySelectorAll('.page-step[data-position]'));
    const active = steps.filter(node => node.getAttribute('aria-current') === 'true');
    if (active.length === 0 && works.length === 1 && steps.length === 0) return 0;
    if (active.length !== 1) return null;
    const raw = active[0].dataset.position;
    if (!/^(0|[1-9]\d*)$/.test(raw)) return null;
    const index = Number(raw);
    return Number.isSafeInteger(index) && index < works.length ? index : null;
  }
  function mapRecent() {
    if (config.pageID !== 'home') return;
    const pane = document.querySelector('main .recent');
    const index = pane ? recentIndex(pane) : null;
    if (!pane || index === null) { unbindRecent(); return; }
    const title = pane.querySelector('.recent-name');
    const description = pane.querySelector('.recent-description');
    if (recentBinding?.pane === pane && recentBinding.index === index &&
        recentBinding.title === title && recentBinding.description === description) return;
    // paint() has already replaced these nodes' text with the NEW item. The
    // old item's authored values were flushed before a manual navigation event
    // or by input; never read the new DOM under an old item's field ID.
    unbindRecent();
    const entry = '/pages/works/entries/' + index + '/';
    const source = works[index];
    const body = lastValues.get(entry + 'body');
    const descriptionKey = body ? 'body' : 'meta';
    recentBinding = { pane, index, title, description };
    bind(title, entry + 'title', source.title, true);
    bind(description, entry + descriptionKey, source.body || source.meta, true);
    if (config.editing) {
      const playback = pane.querySelector('.play-mode');
      if (playback) {
        playback.disabled = true;
        playback.setAttribute('aria-label', '编辑时暂停自动切换');
        playback.title = '编辑时暂停自动切换';
      }
    }
  }
  function flushRecentBeforeNavigation(event) {
    if (!(event.target instanceof Element) || !event.target.closest('main .recent .page-step, main .recent .flip')) return;
    if (!recentBinding || recentIndex(recentBinding.pane) !== recentBinding.index) return;
    for (const node of [recentBinding.title, recentBinding.description]) if (node?.isConnected) send(node);
  }
  function mapFields() {
    for (const field of config.fields) {
      if (field.id.startsWith('/site/navigation/') && field.key === 'label') {
        const index = Number(field.id.split('/')[3]);
        const destination = navigation[index];
        document.querySelectorAll('nav a[data-page]').forEach(node => { if (node.dataset.page === destination?.page) bind(node, field.id); });
        if (destination?.page === config.pageID && config.pageID !== 'home' && config.pageID !== 'about') bind(document.querySelector('#page-title'), field.id);
      }
    }
    const root = '/pages/' + config.pageID + '/';
    if (config.pageID === 'home') {
      bind(document.querySelector('main #page-title'), root + 'title');
      document.querySelectorAll('main [data-field]').forEach(node => bind(node, root + node.dataset.field));
      mapRecent();
    } else if (config.pageID === 'about') {
      bind(document.querySelector('.about-intro'), root + 'intro');
      const visibleCapabilities = ['applications', 'workflows', 'prototypes'].filter(key => fields.get(root + key)?.value.trim());
      document.querySelectorAll('.about-capability p').forEach((node, index) => bind(node, root + visibleCapabilities[index]));
      const contacts = { '邮件': 'email', '电报群': 'telegram', 'X': 'x', 'GitHub': 'github' };
      document.querySelectorAll('.about-contact-list > div').forEach(row => bind(row.querySelector('dd'), root + contacts[row.querySelector('dt')?.textContent]));
    } else {
      bind(document.querySelector('.page-intro > p'), root + 'intro');
      document.querySelectorAll('main .folio-item').forEach((item, index) => {
        const entry = root + 'entries/' + index + '/';
        for (const [selector, key] of [['.work-name', 'title'], ['.work-theme', 'meta'], ['.work-tagline', 'body'], ['.work-intro', 'description'], ['.work-detail-copy', 'detail']]) bind(item.querySelector(selector), entry + key);
        if (config.pageID === 'notes' && !fields.has(entry + 'description')) bind(item.querySelector('.work-intro'), entry + 'body');
      });
    }
  }
  function editableTarget(event) {
    return event.target instanceof Element ? event.target.closest('[data-agentshelf-field]') : null;
  }
  function install() {
    if (config.editing) {
      const style = document.createElement('style');
      style.textContent = '[data-agentshelf-field]{outline:1px dashed #2d8bb577;outline-offset:4px;border-radius:2px;cursor:text;white-space:pre-wrap!important;overflow-wrap:anywhere}[data-agentshelf-field]:focus{outline:2px solid #1485b2;background:#1485b20c}[data-agentshelf-field]:hover{outline-color:#1485b2}';
      document.head.append(style);
      document.documentElement.dataset.agentshelfEditing = 'true';
      for (const type of ['pointerover', 'pointerdown', 'click', 'keydown']) {
        document.addEventListener(type, flushRecentBeforeNavigation, true);
      }
      document.addEventListener('input', event => { const node = editableTarget(event); if (node) send(node); }, true);
      document.addEventListener('paste', event => {
        const node = editableTarget(event);
        if (!node) return;
        event.preventDefault(); event.stopPropagation();
        const value = event.clipboardData?.getData('text/plain') ?? '';
        if (byteCount(text(node)) + byteCount(value) > config.maximumBytes) { handler()?.postMessage({ nonce: config.nonce, kind: 'limit' }); return; }
        document.execCommand('insertText', false, value);
        send(node);
      }, true);
      document.addEventListener('drop', event => { if (editableTarget(event)) { event.preventDefault(); event.stopPropagation(); } }, true);
      document.addEventListener('click', event => {
        if (editableTarget(event)) { event.preventDefault(); event.stopPropagation(); }
      }, true);
      document.addEventListener('keydown', event => { if (editableTarget(event)) event.stopPropagation(); }, true);
    }
    mapFields();
    const main = document.querySelector('main');
    if (main) new MutationObserver(mapFields).observe(main, {
      childList: true, subtree: true, attributes: true, attributeFilter: ['aria-current']
    });
  }
  Object.defineProperty(window, '__agentShelfEditor', { value: Object.freeze({
    collect() {
      if (!config.editing) return [];
      mapFields();
      const edits = new Map(Array.from(editedValues, ([id, value]) => [id, { id, value, nonce: config.nonce }]));
      for (const [node, id] of nodes) {
        if (!node.isConnected) continue;
        const value = text(node);
        if (byteCount(value) > config.maximumBytes) throw new Error('Text exceeds editing limit');
        if (lastValues.get(id) !== value) editedValues.set(id, value);
        lastValues.set(id, value);
        edits.set(id, { id, value, nonce: config.nonce });
      }
      return Array.from(edits.values());
    }
  }), writable: false, configurable: false });
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', install, { once: true });
  else install();
})();
