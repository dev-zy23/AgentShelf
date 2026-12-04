// SPDX-License-Identifier: GPL-3.0-only
// Authored for AgentShelf. This file also runs on published, browser-ready sites.
(() => {
  'use strict';
  if (window.__agentShelfUniversalRuntime) return;
  const bootstrapScript = document.currentScript;
  const forbidden = 'head,script,style,template,noscript,iframe,frame,object,embed,input,textarea,select,option,[data-agentshelf-editor-ui]';
  const fonts = { system: '-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif', sansSerif: 'Arial,Helvetica,sans-serif', serif: 'Georgia,"Times New Roman",serif', monospace: 'ui-monospace,SFMono-Regular,Menlo,monospace' };
  const clone = value => JSON.parse(JSON.stringify(value));
  const sameOrigin = (a, b) => a.protocol === b.protocol && a.host === b.host;
  const cssEscape = value => window.CSS?.escape ? CSS.escape(value) : value.replace(/[^a-zA-Z0-9_-]/g, character => '\\' + character.codePointAt(0).toString(16) + ' ');
  const keyFor = anchor => JSON.stringify([anchor?.selector, anchor?.tag, anchor?.textNodeIndex ?? null, anchor?.exact ?? null, anchor?.prefix ?? null, anchor?.suffix ?? null]);
  function routePath(value) {
    let path = String(value || '/');
    if (!path.startsWith('/')) path = '/' + path;
    const parts = path.match(/^([^?#]*)(.*)$/);
    let pathname = parts[1];
    try { pathname = decodeURI(pathname); } catch (_) { /* Preserve malformed encoding without guessing. */ }
    return (pathname.replace(/\/index\.html?$/i, '/') || '/') + parts[2];
  }
  function pageForLocation(baseURL, manifest) {
    const root = new URL('.', baseURL).pathname;
    // URL.pathname is percent encoded in WebKit. Strip the encoded site root
    // first, then decode only the remaining pathname via routePath().
    const encoded = value => value.replace(/%[\da-f]{2}/gi, escape => escape.toUpperCase());
    const path = encoded(location.pathname).startsWith(encoded(root)) ? '/' + location.pathname.slice(root.length) : location.pathname;
    const full = routePath(path + location.search + location.hash);
    if (manifest?.pages?.some(page => routePath(page.path) === full)) return full;
    // An explicitly registered hash route can use '/next' as its page ID. Do
    // not discard an outer query that might distinguish user/content entities.
    if (!location.search && location.hash.startsWith('#/')) {
      const hashRoute = routePath(location.hash.slice(1));
      if (manifest?.pages?.some(page => routePath(page.path) === hashRoute)) return hashRoute;
    }
    return full;
  }
  function allowedElement(element) {
    if (!(element instanceof Element) || element.closest(forbidden)) return false;
    const editable = element.closest('[contenteditable]:not([contenteditable="false"])');
    return !editable || editable.hasAttribute('data-agentshelf-field');
  }
  function visible(node) {
    const element = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
    if (!allowedElement(element) || element.closest('[hidden],[inert]')) return false;
    for (let current = element; current; current = current.parentElement) {
      const style = getComputedStyle(current);
      if (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse' || Number(style.opacity) === 0) return false;
    }
    if (node.nodeType !== Node.TEXT_NODE) return Array.from(element.getClientRects()).some(rect => rect.width > 0 && rect.height > 0);
    const range = document.createRange(); range.selectNodeContents(node);
    return Array.from(range.getClientRects()).some(rect => rect.width > 0 && rect.height > 0);
  }
  function selectorFor(element) {
    const insertionID = element.getAttribute('data-agentshelf-insertion');
    if (insertionID && /^[\da-f-]{36}$/i.test(insertionID)) return '[data-agentshelf-insertion="' + insertionID + '"]';
    const pieces = [];
    for (let current = element; current && current !== document.documentElement; current = current.parentElement) {
      if (current.id) {
        const selector = '#' + cssEscape(current.id);
        if (document.querySelectorAll(selector).length === 1) { pieces.unshift(selector); return pieces.join(' > '); }
      }
      const tag = current.localName;
      const siblings = current.parentElement ? Array.from(current.parentElement.children).filter(node => node.localName === tag) : [current];
      pieces.unshift(tag + (siblings.length > 1 ? ':nth-of-type(' + (siblings.indexOf(current) + 1) + ')' : ''));
    }
    return 'html > ' + pieces.join(' > ');
  }
  function anchorFor(node) {
    const element = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
    const anchor = { selector: selectorFor(element), tag: element.localName };
    if (node.nodeType === Node.TEXT_NODE) {
      // Count ALL directly contained Text nodes, including indentation/whitespace.
      anchor.textNodeIndex = Array.from(element.childNodes).filter(child => child.nodeType === Node.TEXT_NODE).indexOf(node);
      anchor.exact = node.nodeValue;
    } else if (element.localName === 'img') anchor.exact = imageIdentity(element);
    return anchor;
  }
  function pictureSources(image) {
    return image.parentElement?.localName === 'picture' ? Array.from(image.parentElement.children).filter(node => node.localName === 'source') : [];
  }
  function imageIdentity(image) {
    return JSON.stringify([image.getAttribute('src'), image.getAttribute('srcset'), pictureSources(image).map(source => source.getAttribute('srcset'))]);
  }
  function contextFor(node) {
    const siblings = Array.from(node.parentNode.childNodes);
    const index = siblings.indexOf(node);
    return { prefix: siblings.slice(0, index).map(child => child.textContent || '').join(''), suffix: siblings.slice(index + 1).map(child => child.textContent || '').join('') };
  }
  function resolve(anchor) {
    if (!anchor || typeof anchor.selector !== 'string' || anchor.selector.length > 4096 || typeof anchor.tag !== 'string') return { reason: 'unsupported' };
    let matches;
    try { matches = Array.from(document.querySelectorAll(anchor.selector)); } catch (_) { return { reason: 'unsupported' }; }
    if (!matches.length) return { reason: 'missing' };
    if (matches.length !== 1) return { reason: 'ambiguous' };
    const element = matches[0];
    if (!allowedElement(element) || element.localName !== anchor.tag) return { reason: 'changed' };
    if (anchor.textNodeIndex === undefined) {
      if (element.localName === 'img' && anchor.exact !== undefined && imageIdentity(element) !== anchor.exact) return { reason: 'changed' };
      return { element, node: element };
    }
    if (!Number.isInteger(anchor.textNodeIndex) || anchor.textNodeIndex < 0 || typeof anchor.exact !== 'string') return { reason: 'unsupported' };
    const node = Array.from(element.childNodes).filter(child => child.nodeType === Node.TEXT_NODE)[anchor.textNodeIndex];
    if (!node || node.nodeValue !== anchor.exact) return { reason: 'changed' };
    const context = contextFor(node);
    if ((anchor.prefix !== undefined && !context.prefix.endsWith(anchor.prefix)) || (anchor.suffix !== undefined && !context.suffix.startsWith(anchor.suffix))) return { reason: 'changed' };
    return { element, node };
  }
  function create(options) {
    let manifest = clone(options.document);
    let pagePath = routePath(options.pagePath || '/');
    const assetBaseURL = new URL(options.assetBaseURL || '.', location.href);
    const assetPreviews = new Map();
    const imageBoxes = new WeakMap();
    const insertionNodes = new Map();
    const inactiveInsertionNodes = new Map();
    let renderedInsertions = new Map();
    let effects = [], targets = [], documentChanged = true, destroyed = false, applying = false, scheduled = false, lastStatus = '', conflicts = [];
    let positionLayoutChanged = false;
    const observer = new MutationObserver(() => schedule());
    const positionContainers = new Map();
    const positionResizeObserver = typeof ResizeObserver === 'function' ? new ResizeObserver(entries => {
      if (destroyed) return;
      let changed = false;
      for (const entry of entries) {
        const previous = positionContainers.get(entry.target);
        if (!previous) continue;
        // Read the final live padding box, not an intermediate observer entry
        // from temporarily restoring our own width during source inspection.
        const size = [entry.target.clientWidth, entry.target.clientHeight];
        if (previous[0] !== size[0] || previous[1] !== size[1]) {
          positionContainers.set(entry.target, size); changed = true;
        }
      }
      if (changed) { positionLayoutChanged = true; documentChanged = true; schedule(); }
    }) : null;
    function trackPositionContainers(containers) {
      for (const container of positionContainers.keys()) if (!containers.has(container)) {
        positionResizeObserver?.unobserve(container); positionContainers.delete(container);
      }
      if (destroyed || options.observe === false) return;
      for (const container of containers) {
        const known = positionContainers.has(container);
        positionContainers.set(container, [container.clientWidth, container.clientHeight]);
        // Retain observations across applies. Re-observing every time would
        // generate a fresh initial notification and a permanent apply loop.
        if (!known) positionResizeObserver?.observe(container, { box: 'border-box' });
      }
    }
    function ownsImage(effect) {
      const sources = pictureSources(effect.node);
      return imageIdentity(effect.node) === effect.value && sources.length === effect.sources.length && sources.every((source, index) => source === effect.sources[index]);
    }
    function observe() {
      if (!destroyed && options.observe !== false) observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['id', 'class', 'hidden', 'style', 'src', 'srcset', 'aria-expanded'] });
    }
    function ownsStyle(effect) {
      return effect.node.style.getPropertyValue(effect.property) === effect.value && effect.node.style.getPropertyPriority(effect.property) === effect.appliedPriority;
    }
    function restoreStyle(effect) {
      if (!ownsStyle(effect)) return;
      if (effect.original) writeStyle(effect.node, effect.property, effect.original, effect.originalPriority, true);
      else effect.node.style.removeProperty(effect.property);
    }
    function restore() {
      for (const effect of effects.reverse()) {
        if (effect.kind === 'text') { if (effect.node.nodeValue === effect.value) effect.node.nodeValue = effect.original; }
        else if (effect.kind === 'style') {
          // Managed nodes retain their layout state between applies. Returning
          // an absolute insertion to flow even briefly would contaminate the
          // container geometry used to place its next edit.
          if (!effect.node.hasAttribute('data-agentshelf-insertion')) restoreStyle(effect);
        } else if (effect.kind === 'attribute') {
          if (effect.node.getAttribute(effect.name) === effect.value) {
            if (effect.original === null) effect.node.removeAttribute(effect.name); else effect.node.setAttribute(effect.name, effect.original);
          }
        } else if (effect.kind === 'image') {
          // Once the renderer changed the fallback src, never mix our prior
          // responsive sources into that new image. If only responsive sources
          // changed, remove the still-owned temporary fallback and preserve each
          // foreign attribute so discovery never persists a preview data URL.
          if (effect.node.getAttribute('src') === effect.src) for (const attribute of effect.attributes) {
            const node = attribute.sourceIndex === undefined ? effect.node : (pictureSources(effect.node).includes(attribute.node) ? attribute.node : pictureSources(effect.node)[attribute.sourceIndex]);
            if (!node || node.getAttribute(attribute.name) !== attribute.value) continue;
            if (attribute.original === null) node.removeAttribute(attribute.name);
            else node.setAttribute(attribute.name, attribute.original);
          }
        }
      }
      effects = [];
    }
    function writeStyle(node, property, value, priority, restoring = false) {
      // WebKit may merge a same-value priority restoration. Settle the removed
      // declaration before restoring a different priority, without forcing a
      // computed-style read for effects whose priority stays the same.
      if (node.style.getPropertyPriority(property) !== priority) {
        node.style.removeProperty(property);
        if (restoring) getComputedStyle(node).getPropertyValue(property);
      }
      node.style.setProperty(property, value, priority);
    }
    function setStyle(node, property, value, priority = '') {
      const original = node.style.getPropertyValue(property), originalPriority = node.style.getPropertyPriority(property);
      writeStyle(node, property, value, priority);
      effects.push({ kind: 'style', node, property, original, originalPriority, appliedPriority: node.style.getPropertyPriority(property), value: node.style.getPropertyValue(property) });
    }
    function setAttribute(node, name, value) {
      const original = node.getAttribute(name); node.setAttribute(name, value);
      effects.push({ kind: 'attribute', node, name, original, value });
    }
    function applyStyle(node, style) {
      if (!style || typeof style !== 'object') return;
      // Override only the validated typography properties; source declarations
      // and their priorities remain recorded for undo and document teardown.
      if (fonts[style.font]) setStyle(node, 'font-family', fonts[style.font], 'important');
      if (Number.isFinite(style.fontSize) && style.fontSize >= 8 && style.fontSize <= 200) setStyle(node, 'font-size', style.fontSize + 'px', 'important');
      if (/^#[\da-f]{6}([\da-f]{2})?$/i.test(style.color || '')) setStyle(node, 'color', style.color, 'important');
      if (['left', 'center', 'right', 'justify'].includes(style.alignment)) setStyle(node, 'text-align', style.alignment, 'important');
      if (Number.isInteger(style.weight) && style.weight >= 100 && style.weight <= 900 && style.weight % 100 === 0) setStyle(node, 'font-weight', String(style.weight), 'important');
    }
    function activePosition(position) {
      return position && position.coordinateSpace === 'relative' && position.breakpoint === currentBreakpoint();
    }
    function currentBreakpoint() { return matchMedia('(max-width: 640px)').matches ? 'compact' : 'base'; }
    function setPositionStyle(node, property, value) {
      setStyle(node, property, value, 'important'); effects[effects.length - 1].positionEffect = true;
    }
    function withSourcePositionStyles(read) {
      const owned = effects.filter(effect => effect.kind === 'style' && (effect.positionEffect || effect.insertionContainerEffect) && ownsStyle(effect));
      if (!owned.length) return read();
      if (!applying) {
        if (observer.takeRecords().length) { documentChanged = true; schedule(); }
        observer.disconnect();
      }
      for (const effect of owned.slice().reverse()) restoreStyle(effect);
      try { return read(); }
      finally {
        for (const effect of owned) writeStyle(effect.node, effect.property, effect.value, effect.appliedPriority);
        if (!applying) observe();
      }
    }
    function sourceScales(element) {
      let x = 1, y = 1, parentX = 1, parentY = 1;
      for (let current = element; current; current = current.parentElement) {
        if (!(current instanceof HTMLElement)) return { reason: 'unsupported-transform' };
        const style = getComputedStyle(current);
        if (['fixed', 'sticky'].includes(style.position)) return { reason: 'unsupported-position' };
        if (style.translate && style.translate !== 'none') return { reason: 'source-translate' };
        if ((style.rotate && style.rotate !== 'none' && !/^0(?:deg|rad|turn)?$/.test(style.rotate)) ||
            (style.perspective && style.perspective !== 'none')) return { reason: 'unsupported-transform' };
        let sx = 1, sy = 1;
        if (style.transform && style.transform !== 'none') {
          let matrix; try { matrix = new DOMMatrixReadOnly(style.transform); } catch (_) { return { reason: 'unsupported-transform' }; }
          if (style.transform.startsWith('matrix3d(') || !matrix.is2D || Math.abs(matrix.b) > 0.000001 || Math.abs(matrix.c) > 0.000001 || matrix.a <= 0 || matrix.d <= 0) return { reason: 'unsupported-transform' };
          sx *= matrix.a; sy *= matrix.d;
        }
        if (style.scale && style.scale !== 'none') {
          const scale = style.scale.trim().split(/\s+/).map(Number);
          if (scale.some(value => !Number.isFinite(value) || value <= 0) || scale.length > 2) return { reason: 'unsupported-transform' };
          sx *= scale[0]; sy *= scale[1] ?? scale[0];
        }
        const zoom = Number(style.zoom);
        if (Number.isFinite(zoom) && zoom > 0) { sx *= zoom; sy *= zoom; }
        x *= sx; y *= sy;
        if (current !== element) { parentX *= sx; parentY *= sy; }
      }
      return { x, y, parentX, parentY };
    }
    function movementElement(node) {
      if (!(node instanceof Node)) return null;
      let element = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
      // SVG viewBox coordinates are not CSS layout pixels. Keep SVG text
      // editable, but do not infer a movement box or move its HTML ancestor.
      if (!(element instanceof HTMLElement) || !allowedElement(element)) return null;
      if (element.localName !== 'img') {
        while (element.parentElement && ['inline', 'contents', 'ruby', 'ruby-text'].includes(getComputedStyle(element).display)) element = element.parentElement;
      }
      return !(element instanceof HTMLElement) || element === document.body || element === document.documentElement ? null : element;
    }
    function positionContainer(element) {
      let container = getComputedStyle(element).position === 'absolute' && element.offsetParent instanceof Element ? element.offsetParent : element.parentElement;
      for (; container; container = container.parentElement) {
        if (container !== element && container.contains(element) && allowedElement(container) && container.clientWidth > 0 && container.clientHeight > 0) return container;
      }
      return null;
    }
    function suggestedTextWidth(element, frame, box, scales) {
      if (!(element.localName === 'p' || /^h[1-6]$/.test(element.localName)) || element.children.length || !element.textContent.trim() || box.width < frame.width * 0.85) return undefined;
      const style = getComputedStyle(element);
      if (style.backgroundImage !== 'none' || !['transparent', 'rgba(0, 0, 0, 0)'].includes(style.backgroundColor)) return undefined;
      const border = ['borderLeftWidth', 'borderRightWidth', 'borderTopWidth', 'borderBottomWidth'].map(name => parseFloat(style[name]) || 0);
      if (border.some(value => value > 0)) return undefined;
      const range = document.createRange(); range.selectNodeContents(element);
      const rects = Array.from(range.getClientRects()).filter(rect => rect.width > 0 && rect.height > 0);
      if (!rects.length || rects.some(rect => Math.abs(rect.top - rects[0].top) > 1)) return undefined;
      const ink = range.getBoundingClientRect().width;
      const padding = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
      const width = Math.ceil((ink / scales.x) + padding + 2) * scales.x;
      return width > 0 && width < box.width - 1 && width <= frame.width ? width / frame.width : undefined;
    }
    function insertionContainerInfo(container) {
      const tags = ['body', 'main', 'section', 'article', 'aside', 'header', 'footer', 'nav', 'div', 'li', 'figure', 'figcaption', 'td', 'th', 'dd', 'dt'];
      if (!(container instanceof HTMLElement) || !container.isConnected || !allowedElement(container) ||
          !tags.includes(container.localName) || container.closest('[data-agentshelf-insertion],a,button,[role="button"]')) return { supported: false, reason: 'unsafe-container' };
      const source = withSourcePositionStyles(() => {
        const scales = sourceScales(container), style = getComputedStyle(container);
        if (scales.reason) return { reason: scales.reason };
        if (style.display === 'none' || style.display === 'contents') return { reason: 'unsafe-container' };
        for (let parent = container; parent; parent = parent.parentElement) {
          const clipping = getComputedStyle(parent);
          if ([clipping.overflowX, clipping.overflowY].some(value => value === 'hidden' || value === 'clip')) return { reason: 'insertion-clipped' };
          if (parent.scrollLeft || (parent !== document.body && parent !== document.documentElement && parent.scrollTop)) return { reason: 'scrolled-container' };
        }
        const descendants = Array.from(container.querySelectorAll('*')).filter(node => !node.closest('[data-agentshelf-insertion],[data-agentshelf-editor-ui]'));
        if (style.position === 'static') {
          if (['left', 'top', 'right', 'bottom'].some(property => !['auto', '0px'].includes(style[property]))) return { reason: 'unsafe-container' };
          if (descendants.some(node => getComputedStyle(node).position === 'absolute' &&
              (!container.contains(node.offsetParent) || node.offsetParent === container))) return { reason: 'unsafe-container' };
        }
        const grow = container === document.body && ['block', 'flow-root'].includes(style.display) &&
          !descendants.some(node => ['absolute', 'fixed'].includes(getComputedStyle(node).position));
        return { scales, grow };
      });
      if (source.reason) return { supported: false, reason: source.reason };
      const rect = container.getBoundingClientRect(), scales = source.scales;
      const frame = { left: rect.left + container.clientLeft * scales.x, top: rect.top + container.clientTop * scales.y,
        width: container.clientWidth * scales.x, height: container.clientHeight * scales.y };
      if (source.grow) {
        const bottom = (parseFloat(getComputedStyle(container).marginBottom) || 0) * scales.y;
        frame.height = Math.max(frame.height, (document.documentElement.clientHeight || innerHeight) - (frame.top + scrollY) - bottom);
      }
      if (![...Object.values(frame)].every(Number.isFinite) || frame.width <= 0 || frame.height <= 0) return { supported: false, reason: 'empty-box' };
      const result = { supported: true, container, containerAnchor: anchorFor(container), frame, breakpoint: currentBreakpoint() };
      Object.defineProperty(result, '_source', { value: source });
      return result;
    }
    function insertionInfoAtPoint(x, y) {
      if (![x, y].every(Number.isFinite) || x < 0 || y < 0 || x > innerWidth || y > innerHeight) return { supported: false, reason: 'outside-viewport' };
      const candidates = [], seen = new Set();
      for (const hit of document.elementsFromPoint(x, y)) {
        if (hit.closest('[data-agentshelf-editor-ui]')) continue;
        let element = hit.closest('[data-agentshelf-insertion]')?.parentElement || hit;
        for (; element; element = element.parentElement) if (!seen.has(element)) { seen.add(element); candidates.push(element); }
      }
      if (document.body && !seen.has(document.body)) candidates.push(document.body);
      let reason = 'unsafe-container';
      for (const container of candidates) {
        const info = insertionContainerInfo(container);
        if (!info.supported) { reason = info.reason; continue; }
        if (x < info.frame.left - 1 || x > info.frame.left + info.frame.width + 1 || y < info.frame.top - 1 || y > info.frame.top + info.frame.height + 1) {
          reason = 'outside-container'; continue;
        }
        return { ...info, x: Math.max(0, Math.min(1, (x - info.frame.left) / info.frame.width)),
          y: Math.max(0, Math.min(1, (y - info.frame.top) / info.frame.height)) };
      }
      return { supported: false, reason };
    }
    function insertionNode(id) { return insertionNodes.get(id) || null; }
    function removeInactiveInsertions(ids) {
      for (const [id, node] of insertionNodes) {
        if (ids.has(id)) { inactiveInsertionNodes.delete(id); continue; }
        const connected = node.isConnected;
        node.remove();
        if (connected || !inactiveInsertionNodes.has(id)) {
          inactiveInsertionNodes.delete(id); inactiveInsertionNodes.set(id, node);
        }
      }
      // Preserve recent undo references without letting repeated create/delete
      // sessions retain an unbounded detached DOM beyond the manifest limit.
      while (inactiveInsertionNodes.size > 100) {
        const id = inactiveInsertionNodes.keys().next().value;
        inactiveInsertionNodes.delete(id); insertionNodes.delete(id);
      }
    }
    function setInsertionContainerStyle(container, property, value) {
      const existing = effects.find(effect => effect.kind === 'style' && effect.insertionContainerEffect && effect.node === container && effect.property === property);
      if (existing && ownsStyle(existing) && existing.value === value) return;
      setStyle(container, property, value, 'important'); effects[effects.length - 1].insertionContainerEffect = true;
    }
    function renderInsertion(insertion, container) {
      const positioned = currentBreakpoint() === 'base' && insertion.position.breakpoint === 'base';
      let node = insertionNodes.get(insertion.id);
      if (!node) {
        node = document.createElement('agentshelf-text'); node.dataset.agentshelfInsertion = insertion.id;
        insertionNodes.set(insertion.id, node);
      }
      if (positioned) node.style.setProperty('position', 'absolute', 'important');
      const info = insertionContainerInfo(container);
      if (!info.supported) { node.remove(); return { reason: info.reason }; }
      // A site renderer can replace the containing subtree. Reattach the same
      // owned node, retaining native/bridge focus references across the rerender.
      for (const copy of document.querySelectorAll('[data-agentshelf-insertion="' + insertion.id + '"]')) if (copy !== node) copy.remove();
      if (node.parentElement !== container) container.append(node);
      if (node.childNodes.length === 1 && node.firstChild.nodeType === Node.TEXT_NODE) {
        if (node.firstChild.nodeValue !== insertion.text) node.firstChild.nodeValue = insertion.text;
      } else node.replaceChildren(document.createTextNode(insertion.text));
      setStyle(node, 'display', 'block'); setStyle(node, 'white-space', 'pre-wrap'); setStyle(node, 'overflow-wrap', 'anywhere');
      setStyle(node, 'min-height', '1em'); setStyle(node, 'margin', '0px');
      for (const [field, property] of Object.entries({ font: 'font-family', fontSize: 'font-size', color: 'color', alignment: 'text-align', weight: 'font-weight' })) {
        if (insertion.style?.[field] === undefined) node.style.removeProperty(property);
      }
      applyStyle(node, insertion.style);
      if (positioned) {
        if (getComputedStyle(container).position === 'static') setInsertionContainerStyle(container, 'position', 'relative');
        // The viewport floor makes an otherwise empty body placeable. Longer
        // text deliberately overflows visibly instead of repeatedly growing the
        // frame and moving its own saved percentage origin farther down.
        if (info._source.grow && info.frame.height > container.clientHeight * info._source.scales.y) {
          const style = getComputedStyle(container), padding = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
          const border = (parseFloat(style.borderTopWidth) || 0) + (parseFloat(style.borderBottomWidth) || 0);
          const height = info.frame.height / info._source.scales.y + (style.boxSizing === 'border-box' ? border : -padding);
          setInsertionContainerStyle(container, 'min-height', Math.max(0, height) + 'px');
        }
        setStyle(node, 'position', 'absolute', 'important');
        setStyle(node, 'left', insertion.position.x * container.clientWidth + 'px', 'important');
        setStyle(node, 'top', insertion.position.y * container.clientHeight + 'px', 'important');
        const width = insertion.position.width ?? Math.min(1 - insertion.position.x, 320 / Math.max(1, container.clientWidth));
        setStyle(node, 'box-sizing', 'border-box'); setStyle(node, 'min-width', '0px'); setStyle(node, 'max-width', 'none');
        setStyle(node, 'width', Math.max(1, width * container.clientWidth) + 'px', 'important');
      } else {
        for (const property of ['left', 'top', 'width', 'min-width', 'box-sizing']) node.style.removeProperty(property);
        setStyle(node, 'position', 'static', 'important'); setStyle(node, 'max-width', '100%');
      }
      renderedInsertions.set(insertion.id, { node, container, text: insertion.text });
      return { node, positioned };
    }
    function positionGeometry(node, preferredAnchor, requestedContainer) {
      const element = movementElement(node);
      if (!element || !element.isConnected || !visible(element)) return { supported: false, reason: 'unsupported-element' };
      const insertionID = element.getAttribute('data-agentshelf-insertion');
      const insertion = insertionID ? manifest.insertions.find(value => value.id === insertionID && routePath(value.pagePath) === pagePath) : null;
      const insertionTarget = insertion ? resolve(insertion.position.container) : null;
      if (insertionTarget?.reason) return { supported: false, reason: insertionTarget.reason, element };
      const container = requestedContainer || insertionTarget?.element || positionContainer(element);
      if (!(container instanceof Element) || container === element || !container.contains(element)) return { supported: false, reason: 'invalid-container', element };
      const metrics = withSourcePositionStyles(() => ({ element: sourceScales(element), container: sourceScales(container) }));
      if (metrics.element.reason || metrics.container.reason) return { supported: false, reason: metrics.element.reason || metrics.container.reason, element, container };
      const rect = element.getBoundingClientRect(), parent = container.getBoundingClientRect();
      const box = { left: rect.left, top: rect.top, width: rect.width, height: rect.height };
      const frame = { left: parent.left + container.clientLeft * metrics.container.x, top: parent.top + container.clientTop * metrics.container.y,
        width: container.clientWidth * metrics.container.x, height: container.clientHeight * metrics.container.y };
      if (![...Object.values(box), ...Object.values(frame)].every(Number.isFinite) || box.width <= 0 || box.height <= 0 || frame.width <= 0 || frame.height <= 0) return { supported: false, reason: 'empty-box', element, container };
      const legacy = element.closest('[data-agentshelf-field]');
      const image = effects.find(effect => effect.kind === 'image' && effect.node === element && ownsImage(effect));
      const text = effects.find(effect => effect.kind === 'text' && effect.node === node && effect.value === node.nodeValue);
      const preferredText = preferredAnchor?.textNodeIndex !== undefined ? preferredAnchor : null;
      const anchor = insertion ? anchorFor(element) : image ? clone(image.anchor) :
        (node.nodeType === Node.TEXT_NODE && node.parentElement === element && !legacy ? clone(text?.anchor || preferredText || anchorFor(node)) : anchorFor(element));
      const result = { supported: true, element, anchor, container, containerAnchor: anchorFor(container), box, frame,
        x: (box.left - frame.left) / frame.width, y: (box.top - frame.top) / frame.height,
        width: box.width / frame.width, height: box.height / frame.height, breakpoint: currentBreakpoint() };
      result.suggestedWidth = suggestedTextWidth(element, frame, box, metrics.element);
      if (insertion) result.insertionID = insertion.id;
      Object.defineProperty(result, '_metrics', { value: metrics.element });
      return result;
    }
    function positionInfo(node, preferredAnchor) { return positionGeometry(node, preferredAnchor); }
    function applyPosition(node, position, container, preferredAnchor, phase) {
      if (!activePosition(position)) return null;
      if (![position.x, position.y].every(value => Number.isFinite(value) && value >= 0 && value <= 1)) return 'unsupported';
      let geometry = positionGeometry(node, preferredAnchor, container);
      if (!geometry.supported) return geometry.reason;
      const element = geometry.element;
      if (phase !== 'translate' && position.width !== undefined) {
        if (!Number.isFinite(position.width) || position.width <= 0 || position.width + position.x > 1) return 'unsupported';
        setPositionStyle(element, 'box-sizing', 'border-box');
        setPositionStyle(element, 'min-width', '0px'); setPositionStyle(element, 'max-width', 'none');
        setPositionStyle(element, 'width', position.width * geometry.frame.width / geometry._metrics.x + 'px');
        geometry = positionGeometry(node, preferredAnchor, container);
        if (!geometry.supported) return geometry.reason;
      }
      if (phase === 'width') return null;
      // Independent translate preserves the source position, offsets, transform,
      // DOM ancestry and the original flow slot. CSS pixels are converted from
      // viewport geometry using only the ancestor scale, not the element's own.
      const dx = (geometry.frame.left + position.x * geometry.frame.width - geometry.box.left) / geometry._metrics.parentX;
      const dy = (geometry.frame.top + position.y * geometry.frame.height - geometry.box.top) / geometry._metrics.parentY;
      setPositionStyle(element, 'translate', dx + 'px ' + dy + 'px');
      return null;
    }
    function apply() {
      if (destroyed) return conflicts;
      const actualPage = pageForLocation(assetBaseURL, manifest);
      if (options.followLocation) pagePath = actualPage;
      const locationMatches = options.routeMode === 'declared' || actualPage === pagePath;
      // Avoid rewriting already-applied text for every unrelated clock/menu
      // mutation. Framework nodes are checked by identity and current contents.
      if (locationMatches && !documentChanged && conflicts.length === 0 && effects.every(effect => {
        if (!effect.node.isConnected) return false;
        if (effect.kind === 'text') return effect.node.nodeValue === effect.value;
        if (effect.kind === 'style') return effect.node.style.getPropertyValue(effect.property) === effect.value && effect.node.style.getPropertyPriority(effect.property) === effect.appliedPriority;
        if (effect.kind === 'attribute') return effect.node.getAttribute(effect.name) === effect.value;
        if (effect.kind === 'image') return ownsImage(effect);
        return true;
      }) && Array.from(renderedInsertions.values()).every(value => value.node.isConnected && value.node.parentElement === value.container && value.node.textContent === value.text) && targets.every(target => {
        let nodes; try { nodes = document.querySelectorAll(target.anchor.selector); } catch (_) { return false; }
        return nodes.length === 1 && nodes[0] === target.element && target.element.innerHTML === target.html;
      })) return conflicts;
      applying = true; observer.disconnect(); restore(); conflicts = [];
      const activePositionContainers = new Set();
      renderedInsertions = new Map();
      documentChanged = false; targets = [];
      try {
        if (!locationMatches) { removeInactiveInsertions(new Set()); conflicts.push({ id: '', reason: 'route-changed' }); return conflicts; }
        if (!manifest || manifest.formatVersion !== 1 || manifest.runtimeVersion !== 1 || !Array.isArray(manifest.patches) || !Array.isArray(manifest.insertions) || !Array.isArray(manifest.assets)) {
          removeInactiveInsertions(new Set()); conflicts.push({ id: '', reason: 'unsupported' }); return conflicts;
        }
        const pageInsertions = manifest.insertions.filter(item => routePath(item.pagePath) === pagePath);
        removeInactiveInsertions(new Set(pageInsertions.map(item => item.id)));
        // Resolve against the unmodified DOM before changing any adjacent text.
        const pending = manifest.patches.filter(patch => routePath(patch.pagePath) === pagePath &&
          (patch.text !== undefined || patch.style || patch.imageAsset !== undefined || activePosition(patch.position)))
          .map(patch => ({ patch, target: resolve(patch.anchor), container: activePosition(patch.position) ? resolve(patch.position.container) : null }));
        const positions = new Map(), ambiguousPositions = new Set();
        for (const { patch, target, container } of pending) {
          if (target.reason) { conflicts.push({ id: patch.id, reason: target.reason }); continue; }
          if (target.element.closest('[data-agentshelf-insertion]')) { conflicts.push({ id: patch.id, reason: 'unsupported' }); continue; }
          if (patch.text !== undefined) {
            if (target.node.nodeType !== Node.TEXT_NODE || typeof patch.text !== 'string') { conflicts.push({ id: patch.id, reason: 'unsupported' }); continue; }
            const original = target.node.nodeValue; target.node.nodeValue = patch.text;
            effects.push({ kind: 'text', node: target.node, original, value: patch.text, anchor: clone(patch.anchor) });
          }
          applyStyle(target.element, patch.style);
          if (patch.imageAsset !== undefined) {
            const asset = manifest.assets.find(value => value.id === patch.imageAsset);
            const path = asset?.path;
            if (target.element.localName !== 'img' || typeof path !== 'string' || !path || path.startsWith('/') || path.split('/').some(part => part === '..' || part === '.') || /[\\\u0000-\u001f?#]/.test(path)) { conflicts.push({ id: patch.id, reason: 'unsupported' }); continue; }
            const url = new URL(path, assetBaseURL);
            if (!sameOrigin(url, assetBaseURL) || !/^image\/(png|jpeg|webp)$/i.test(asset.mimeType || '')) { conflicts.push({ id: patch.id, reason: 'unsupported' }); continue; }
            const box = target.element.getBoundingClientRect();
            if (!imageBoxes.has(target.element)) imageBoxes.set(target.element, new Map());
            const boxes = imageBoxes.get(target.element), identity = keyFor(patch.anchor);
            if (!boxes.has(identity) && box.width > 0 && box.height > 0) boxes.set(identity, box.width + ' / ' + box.height);
            if (boxes.has(identity)) setStyle(target.element, 'aspect-ratio', boxes.get(identity));
            const sources = pictureSources(target.element), attributes = [
              { node: target.element, name: 'src', original: target.element.getAttribute('src') },
              { node: target.element, name: 'srcset', original: target.element.getAttribute('srcset') },
              ...sources.map((node, sourceIndex) => ({ node, sourceIndex, name: 'srcset', original: node.getAttribute('srcset') }))
            ];
            target.element.setAttribute('src', assetPreviews.get(asset.id) || url.href); target.element.setAttribute('srcset', '');
            for (const source of sources) source.setAttribute('srcset', '');
            for (const attribute of attributes) attribute.value = attribute.node.getAttribute(attribute.name);
            effects.push({ kind: 'image', node: target.element, sources, attributes, anchor: clone(patch.anchor), src: target.element.getAttribute('src'), value: imageIdentity(target.element) });
          }
          if (activePosition(patch.position)) {
            if (container?.reason) conflicts.push({ id: patch.id, reason: container.reason });
            else {
              const element = movementElement(target.node), previous = positions.get(element);
              if (previous && JSON.stringify(previous.patch.position) !== JSON.stringify(patch.position)) ambiguousPositions.add(element);
              // Identical declarations are coalesced by a stable ID; conflicting
              // same-breakpoint positions are rejected, never last-array-wins.
              if (!previous || patch.id < previous.patch.id) positions.set(element, { patch, target, container });
            }
          }
        }
        const positionRequests = [];
        for (const [element, value] of positions) {
          if (ambiguousPositions.has(element)) { conflicts.push({ id: value.patch.id, reason: 'ambiguous-position' }); continue; }
          positionRequests.push({ id: value.patch.id, node: value.target.node, position: value.patch.position,
            container: value.container.element, anchor: value.patch.anchor });
        }
        const positionedInsertions = [];
        for (const insertion of pageInsertions) {
          if (typeof insertion.text !== 'string' || !insertion.position) { conflicts.push({ id: insertion.id, reason: 'unsupported' }); continue; }
          const target = resolve(insertion.position.container);
          if (target.reason) { insertionNodes.get(insertion.id)?.remove(); conflicts.push({ id: insertion.id, reason: target.reason }); continue; }
          const result = renderInsertion(insertion, target.element);
          if (result.reason) { conflicts.push({ id: insertion.id, reason: result.reason }); continue; }
          if (result.positioned) {
            activePositionContainers.add(target.element);
            positionedInsertions.push({ insertion, container: target.element });
          }
        }
        // Width changes may reflow text and increase a shared container's
        // height. Finish all normal-flow widths before deriving translations
        // from the resulting padding boxes, independent of patch array order.
        const depth = request => { let count = 0; for (let node = movementElement(request.node); node; node = node.parentElement) count += 1; return count; };
        positionRequests.sort((a, b) => depth(a) - depth(b) || a.id.localeCompare(b.id));
        for (const request of positionRequests) {
          request.failure = applyPosition(request.node, request.position, request.container, request.anchor, 'width');
          if (request.failure) conflicts.push({ id: request.id, reason: request.failure });
        }
        for (const value of positionedInsertions) {
          const result = renderInsertion(value.insertion, value.container);
          if (result.reason) conflicts.push({ id: value.insertion.id, reason: result.reason });
        }
        for (const request of positionRequests) {
          if (request.failure) continue;
          const reason = applyPosition(request.node, request.position, request.container, request.anchor, 'translate');
          if (reason) conflicts.push({ id: request.id, reason });
          else activePositionContainers.add(request.container);
        }
        targets = pending.filter(item => !item.target.reason).map(item => ({ anchor: item.patch.anchor, element: item.target.element, html: item.target.element.innerHTML }));
        return conflicts;
      } finally {
        trackPositionContainers(activePositionContainers);
        applying = false;
        observe();
        const status = JSON.stringify(conflicts);
        if (status !== lastStatus) { lastStatus = status; options.onStatus?.(clone(conflicts)); }
        if (positionLayoutChanged && !destroyed) {
          positionLayoutChanged = false;
          // A source-driven container resize moved the rendered target. Let
          // editor chrome follow it without creating another manifest edit.
          options.onLayout?.();
        }
      }
    }
    function schedule() {
      if (scheduled || destroyed) return;
      scheduled = true;
      // WebKit pauses animation frames for background/occluded web views. A
      // finite timer also lets pending edits settle before a native flush.
      let frame, timer;
      const run = () => { if (!scheduled) return; scheduled = false; cancelAnimationFrame(frame); clearTimeout(timer); apply(); };
      frame = requestAnimationFrame(run); timer = setTimeout(run, 50);
    }
    function discoverText() {
      const result = [], walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node; node = walker.nextNode()) {
        if (!node.nodeValue.trim() || !visible(node) || node.parentElement.closest('[data-agentshelf-insertion]')) continue;
        const range = document.createRange(); range.selectNodeContents(node); const rect = range.getBoundingClientRect();
        // Return the source identity for our own still-applied value. A dynamic
        // renderer that reuses this Text node for another value gets a new exact
        // identity instead; selecting it must never overwrite the prior item.
        const effect = effects.find(effect => effect.kind === 'text' && effect.node === node && effect.value === node.nodeValue);
        result.push({ node, anchor: effect ? clone(effect.anchor) : anchorFor(node), value: node.nodeValue, rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height } });
      }
      return result;
    }
    const resize = () => { documentChanged = true; schedule(); }; window.addEventListener('resize', resize);
    const routeChanged = () => { if (options.followLocation) pagePath = pageForLocation(assetBaseURL, manifest); documentChanged = true; schedule(); };
    window.addEventListener('hashchange', routeChanged); window.addEventListener('popstate', routeChanged);
    apply();
    return Object.freeze({
      apply, resolve, keyFor, positionInfo, insertionInfoAtPoint, insertionNode,
      setDocument(value) { manifest = clone(value); documentChanged = true; return apply(); },
      setAssetPreview(id, dataURL) {
        if (!/^[\da-f]{64}$/.test(id) || typeof dataURL !== 'string' || dataURL.length > 7 * 1024 * 1024 || !/^data:image\/(png|jpeg|webp);base64,[A-Za-z0-9+/]+={0,2}$/.test(dataURL)) return false;
        assetPreviews.set(id, dataURL); documentChanged = true; return true;
      },
      discoverText,
      discoverImages() {
        if (effects.some(effect => effect.kind === 'image' && !ownsImage(effect))) apply();
        return Array.from(document.images).filter(visible).map(node => {
          const effect = effects.find(effect => effect.kind === 'image' && effect.node === node && ownsImage(effect));
          return { node, anchor: effect ? clone(effect.anchor) : anchorFor(node), src: node.currentSrc || node.src, alt: node.alt };
        });
      },
      status() { return clone(conflicts); },
      destroy() { if (destroyed) return; destroyed = true; observer.disconnect(); positionResizeObserver?.disconnect(); positionContainers.clear(); window.removeEventListener('resize', resize); window.removeEventListener('hashchange', routeChanged); window.removeEventListener('popstate', routeChanged); restore(); removeInactiveInsertions(new Set()); insertionNodes.clear(); inactiveInsertionNodes.clear(); renderedInsertions.clear(); }
    });
  }
  const api = Object.freeze({ version: 1, create, resolve, keyFor, routePath, pageForLocation });
  Object.defineProperty(window, '__agentShelfUniversalRuntime', { value: api, configurable: true });
  // WKUserScript injection has no currentScript; it only installs the shared
  // factory. A published external script bootstraps its portable manifest.
  if (bootstrapScript?.src && !bootstrapScript.hasAttribute('data-agentshelf-no-bootstrap')) {
    const base = new URL('.', bootstrapScript.src);
    const start = async () => {
      try {
        const path = bootstrapScript.dataset.manifest || 'agentshelf.design.json';
        if (path.startsWith('/') || /[\\\u0000-\u001f?#]/.test(path) || path.split('/').some(part => part === '..' || part === '.')) throw new Error('Invalid manifest path');
        const url = new URL(path, base);
        if (!sameOrigin(url, base)) throw new Error('Invalid manifest origin');
        const response = await fetch(url, { credentials: 'same-origin', redirect: 'error', cache: 'no-cache' });
        if (!response.ok) throw new Error('Manifest unavailable');
        const content = await response.json(), key = bootstrapScript.dataset.manifestKey;
        const manifest = key ? (Object.prototype.hasOwnProperty.call(content, key) ? content[key] : null) : content;
        const instance = create({ document: manifest, pagePath: pageForLocation(base, manifest), assetBaseURL: base, followLocation: true, onStatus: conflicts => window.dispatchEvent(new CustomEvent('agentshelf:status', { detail: { conflicts } })) });
        window.addEventListener('pagehide', event => { if (!event.persisted) instance.destroy(); });
        window.addEventListener('pageshow', () => instance.apply());
      } catch (_) { window.dispatchEvent(new CustomEvent('agentshelf:status', { detail: { error: 'manifest-unavailable' } })); }
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true }); else start();
  }
})();
