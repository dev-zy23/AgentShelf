// SPDX-License-Identifier: GPL-3.0-only
(() => {
  'use strict';
  const config = __AGENTSHELF_UNIVERSAL_CONFIG__;
  const shared = window.__agentShelfUniversalRuntime;
  if (!shared) throw new Error('Universal runtime must be installed before the editor');
  let manifest = JSON.parse(JSON.stringify(config.document));
  const editing = config.editing === true;
  const canText = editing && config.capabilities?.text !== false;
  const canTypography = editing && config.capabilities?.typography === true;
  const canImages = editing && config.capabilities?.images === true;
  const canPositioning = editing && config.capabilities?.positioning === true;
  const canInsertion = editing && config.capabilities?.insertion === true;
  const maximumBytes = config.maximumTextBytes || 1024 * 1024;
  const encode = value => new TextEncoder().encode(value).length;
  const serialise = () => JSON.stringify(manifest);
  const history = [], future = [];
  const assetRegistry = new Map(manifest.assets.map(asset => [asset.id, asset]));
  const pendingAssets = new Map();
  let active = null, panel = null, textarea = null, outline = null, message = null, host = null, typography = null, imageTools = null, imageInput = null, undoButton = null, redoButton = null;
  let positionTools = null, positionToggle = null, positionWidth = null, positionHint = null, moveHandle = null, widthHandle = null, positionMode = false, gesture = null, layoutTimer = null;
  let insertionMode = false, insertionButton = null, insertionHint = null, removeInsertionButton = null;
  let lastPosted = serialise(), lastHistoryKey = '', lastHistoryTime = 0, destroyed = false;
  let baseline = serialise();
  const assetBaseURL = config.assetBaseURL || new URL(config.assetRootPath || './', document.baseURI).href;
  let lastUnresolvedCount = 0;
  function reportStatus(conflicts) {
    const count = new Set(conflicts.filter(conflict => conflict.reason !== 'route-changed').map(conflict => conflict.id)).size;
    if (count === lastUnresolvedCount) return;
    lastUnresolvedCount = count;
    window.webkit?.messageHandlers?.agentShelfEditor?.postMessage({ nonce: config.nonce, kind: 'universalStatus', count });
  }
  function layoutChanged() {
    if (!canPositioning || destroyed || layoutTimer !== null) return;
    layoutTimer = setTimeout(() => {
      layoutTimer = null; if (destroyed || !active) return;
      if (gesture?.mode === 'move') cancelGesture(); else reposition();
    }, 0);
  }
  const runtime = shared.create({ document: manifest, pagePath: config.pagePath, assetBaseURL, routeMode: config.routeMode, onStatus: reportStatus, onLayout: layoutChanged });
  let routePaused = false, reportedRoute = null;
  function checkRoute() {
    if (destroyed) return false;
    if (config.routeMode === 'declared') return true;
    const path = shared.pageForLocation(assetBaseURL, manifest);
    if (!routePaused && path === shared.routePath(config.pagePath)) return true;
    routePaused = true;
    cancelTextInsertion();
    cancelGesture(false, false);
    syncHistoryControls();
    // Keep already-posted old-page edits; do not read a newly rendered DOM into
    // the old page's selection. Native validates/remounts the new route.
    active = null; if (panel) panel.hidden = true; if (outline) outline.hidden = true;
    runtime.apply();
    if (reportedRoute !== path) {
      reportedRoute = path;
      window.webkit?.messageHandlers?.agentShelfEditor?.postMessage({ nonce: config.nonce, kind: 'universalRoute', path });
    }
    return false;
  }
  const routeTimer = config.routeMode !== 'declared' ? setInterval(checkRoute, 100) : null;
  window.addEventListener('hashchange', checkRoute); window.addEventListener('popstate', checkRoute);
  const patchKey = anchor => shared.keyFor(anchor);
  function uuid() {
    if (crypto.randomUUID) return crypto.randomUUID();
    const bytes = crypto.getRandomValues(new Uint8Array(16)); bytes[6] = (bytes[6] & 15) | 64; bytes[8] = (bytes[8] & 63) | 128;
    const hex = Array.from(bytes, value => value.toString(16).padStart(2, '0')).join('');
    return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join('-');
  }
  function existingPatch(anchor) {
    return manifest.patches.find(patch => shared.routePath(patch.pagePath) === shared.routePath(config.pagePath) && patchKey(patch.anchor) === patchKey(anchor));
  }
  function retainRegisteredAssets(value) { value.assets = Array.from(assetRegistry.values()); return value; }
  function selectedInsertion(document = manifest) { return active?.insertionID ? document.insertions.find(item => item.id === active.insertionID && shared.routePath(item.pagePath) === shared.routePath(config.pagePath)) : null; }
  function syncManagedSelection() {
    if (removeInsertionButton) { removeInsertionButton.hidden = !active?.insertionID; removeInsertionButton.disabled = !selectedInsertion(); }
    if (!active?.insertionID) return;
    const node = runtime.insertionNode(active.insertionID); if (node) active.node = node;
    const missing = !selectedInsertion() || !active.node?.isConnected;
    textarea.disabled = missing;
    for (const control of typography.querySelectorAll('input,select')) control.disabled = missing;
    if (missing) { if (positionToggle) positionToggle.disabled = true; if (positionWidth) positionWidth.disabled = true; if (moveHandle) moveHandle.hidden = true; if (widthHandle) widthHandle.hidden = true; }
  }
  function syncHistoryControls() {
    if (!undoButton || !redoButton) return;
    const unavailable = !editing || destroyed || routePaused;
    undoButton.disabled = unavailable || history.length === 0;
    redoButton.disabled = unavailable || future.length === 0;
  }
  function post() {
    syncHistoryControls(); syncManagedSelection();
    const value = serialise();
    if (value === lastPosted || !editing || destroyed) return;
    lastPosted = value;
    window.webkit?.messageHandlers?.agentShelfEditor?.postMessage({ nonce: config.nonce, id: '/__universal/document', value });
  }
  function checkpoint(key) {
    const now = performance.now();
    if (key !== lastHistoryKey || now - lastHistoryTime > 750) {
      history.push(serialise()); if (history.length > 100) history.shift();
    }
    lastHistoryKey = key; lastHistoryTime = now; future.length = 0;
  }
  function checkpointState() { return { value: serialise(), history: history.slice(), future: future.slice(), key: lastHistoryKey, time: lastHistoryTime }; }
  function budgetAllowsChange(previous) {
    const keyCount = value => value && typeof value === 'object' ? Object.keys(value).length + Object.values(value).reduce((sum, child) => sum + keyCount(child), 0) : 0;
    // Native uses pretty-printed JSON with an extra space around separators.
    // Reserve that overhead; Native remains the final authoritative validator.
    if (encode(JSON.stringify(manifest, null, 2)) + 2 * keyCount(manifest) + 1 <= (config.maximumManifestBytes || 1024 * 1024)) return true;
    manifest = retainRegisteredAssets(JSON.parse(previous.value)); history.splice(0, history.length, ...previous.history); future.splice(0, future.length, ...previous.future);
    lastHistoryKey = previous.key; lastHistoryTime = previous.time;
    syncHistoryControls();
    message.textContent = '本页修改已达到草稿大小上限'; return false;
  }
  function currentValue() {
    if (!active?.textEnabled) return '';
    if (active.insertionID) return selectedInsertion()?.text ?? '';
    return existingPatch(active.anchor)?.text ?? active.anchor.exact;
  }
  function input() {
    if (!checkRoute() || !active?.textEnabled || !textarea || (active.insertionID ? !canInsertion : !canText)) return;
    const value = textarea.value;
    if (encode(value) > maximumBytes || value.includes('\0')) { textarea.value = currentValue(); message.textContent = '文字超出大小限制或包含不支持的空字符'; return; }
    if (value === currentValue()) return;
    if (active.insertionID) {
      const insertion = selectedInsertion(); if (!insertion) return;
      const previous = checkpointState(); checkpoint('insertion-text:' + active.insertionID); insertion.text = value;
      if (!budgetAllowsChange(previous)) { textarea.value = currentValue(); return; }
      runtime.setDocument(manifest); message.textContent = '新增文字已保留在草稿'; post(); reposition(); return;
    }
    const previous = checkpointState(); checkpoint(patchKey(active.anchor));
    let patch = existingPatch(active.anchor);
    if (!patch) {
      patch = { id: uuid(), pagePath: config.pagePath, anchor: JSON.parse(JSON.stringify(active.anchor)) };
      manifest.patches.push(patch);
    }
    if (value === patch.anchor.exact) {
      delete patch.text;
      if (!patch.style && !patch.imageAsset && !patch.position) manifest.patches = manifest.patches.filter(item => item !== patch);
    } else patch.text = value;
    if (!budgetAllowsChange(previous)) { textarea.value = currentValue(); return; }
    message.textContent = '文字修改已保留在草稿'; runtime.setDocument(manifest); post(); reposition();
  }
  function close() { if (gesture) finishGesture(true); if (active) input(); active = null; positionMode = false; if (panel) panel.hidden = true; if (outline) outline.hidden = true; if (moveHandle) moveHandle.hidden = true; if (widthHandle) widthHandle.hidden = true; }
  function reposition() {
    if (!active || !panel) return;
    // The selected node may have been replaced by a framework render. Keep the
    // textarea and draft alive; never serialize unrelated replacement content.
    const info = canPositioning ? positionInfo() : null;
    if (!active) return;
    const node = positionMode && info?.supported ? info.element : active.node;
    if (!node?.isConnected) { outline.hidden = true; if (moveHandle) moveHandle.hidden = true; if (widthHandle) widthHandle.hidden = true; return; }
    let rect;
    if (node.nodeType === Node.ELEMENT_NODE) rect = node.getBoundingClientRect();
    else { const range = document.createRange(); range.selectNodeContents(node); rect = range.getBoundingClientRect(); }
    outline.hidden = false; Object.assign(outline.style, { left: rect.left - 3 + 'px', top: rect.top - 3 + 'px', width: Math.max(1, rect.width) + 6 + 'px', height: Math.max(1, rect.height) + 6 + 'px' });
    const width = Math.min(400, Math.max(260, innerWidth - 24)); panel.style.width = width + 'px';
    if (positionTools) {
      positionTools.hidden = !canPositioning;
      positionToggle.disabled = !info?.supported;
      positionToggle.textContent = positionMode ? '结束移动' : '移动/调整宽度';
      positionWidth.disabled = !info?.supported;
      if (info?.supported) { positionWidth.value = String(Math.round(info.width * 100)); positionWidth.max = String(Math.max(1, Math.floor((1 - info.x) * 100))); }
      positionHint.textContent = info?.supported ? ((info.breakpoint === 'compact' ? '紧凑布局' : '宽屏布局') + ' · 移动整个选中块') : (info?.reason || '请先选择可移动内容');
      moveHandle.hidden = widthHandle.hidden = !positionMode || !info?.supported;
      if (positionMode && info?.supported) {
        Object.assign(moveHandle.style, { left: Math.max(2, rect.left) + 'px', top: Math.max(2, rect.top - 29) + 'px' });
        Object.assign(widthHandle.style, { left: rect.right - 7 + 'px', top: rect.top + rect.height / 2 - 12 + 'px' });
      }
    }
    const top = Math.max(12, Math.min(rect.bottom + 10, innerHeight - panel.offsetHeight - 12));
    Object.assign(panel.style, { left: Math.max(12, Math.min(rect.left, innerWidth - width - 12)) + 'px', top: top + 'px' });
  }
  function updateInsertionMode() {
    if (insertionButton) { insertionButton.textContent = insertionMode ? '取消插入' : '插入文字'; insertionButton.setAttribute('aria-pressed', String(insertionMode)); }
    if (insertionHint) { insertionHint.textContent = insertionMode ? '点击页面内容区放置文字，按 Esc 取消' : ''; insertionHint.hidden = !insertionMode; }
  }
  function cancelTextInsertion() { const wasActive = insertionMode; insertionMode = false; updateInsertionMode(); return wasActive; }
  function beginTextInsertion() {
    if (!canInsertion || !checkRoute()) return false;
    close(); insertionMode = true; updateInsertionMode(); return true;
  }
  function selectInsertion(id) {
    if (!canInsertion || !checkRoute() || typeof id !== 'string') return false;
    const insertion = manifest.insertions.find(item => item.id === id && shared.routePath(item.pagePath) === shared.routePath(config.pagePath)), node = runtime.insertionNode(id);
    if (!insertion || !node?.isConnected) return false;
    close(); cancelTextInsertion();
    active = { insertionID: id, anchor: { selector: '[data-agentshelf-insertion="' + id + '"]', tag: node.localName }, node, textEnabled: true, isImage: false, token: uuid() };
    textarea.disabled = false; textarea.hidden = false; textarea.value = insertion.text; textarea.placeholder = '输入文字，可保留多行与空行';
    typography.hidden = !canTypography; imageTools.hidden = true;
    panel.querySelector('.head span').textContent = '编辑新增文字'; panel.hidden = false;
    message.textContent = '文字自动保留；可修改样式，或删除这段新增文字';
    syncManagedSelection(); syncTypography(); syncHistoryControls(); reposition(); textarea.focus(); textarea.setSelectionRange(textarea.value.length, textarea.value.length);
    lastHistoryKey = ''; return true;
  }
  function insertTextAt(values) {
    if (!canInsertion || !checkRoute() || !values || typeof values !== 'object' || Object.keys(values).some(key => !['x', 'y', 'text'].includes(key)) || ![values.x, values.y].every(Number.isFinite)) return false;
    const text = values.text === undefined ? '' : values.text;
    if (typeof text !== 'string' || text.includes('\0') || encode(text) > maximumBytes) return false;
    const info = runtime.insertionInfoAtPoint(values.x, values.y);
    if (!info.supported) { if (insertionHint) { insertionHint.hidden = false; insertionHint.textContent = '请选择普通内容区域，避开表单、裁切或特殊变换区域'; } return false; }
    close();
    const width = Math.min(0.4, Math.max(24 / info.frame.width, 1 - info.x));
    const x = Math.max(0, Math.min(info.x, 1 - width)), y = Math.max(0, Math.min(info.y, 1));
    const insertion = { id: uuid(), pagePath: config.pagePath, text, position: { container: JSON.parse(JSON.stringify(info.containerAnchor)), x, y, width, coordinateSpace: 'relative', breakpoint: 'base' } };
    const saved = checkpointState(); lastHistoryKey = ''; checkpoint('insert:' + insertion.id); manifest.insertions.push(insertion);
    if (!budgetAllowsChange(saved)) return false;
    runtime.setDocument(manifest); cancelTextInsertion(); post(); return selectInsertion(insertion.id);
  }
  function placeInsertionClick(event) {
    if (!insertionMode || event.composedPath().includes(host)) return;
    event.preventDefault(); event.stopImmediatePropagation(); insertTextAt({ x: event.clientX, y: event.clientY });
  }
  function removeSelectedInsertion() {
    if (!canInsertion || !checkRoute() || !selectedInsertion()) return false;
    if (gesture) finishGesture(true);
    input(); const id = active.insertionID, saved = checkpointState(); lastHistoryKey = ''; checkpoint('remove-insertion:' + id);
    manifest.insertions = manifest.insertions.filter(item => item.id !== id);
    if (!budgetAllowsChange(saved)) return false;
    runtime.setDocument(manifest); syncManagedSelection(); message.textContent = '已删除新增文字，可撤销恢复'; post(); reposition(); return true;
  }
  function selectionState() {
    if (!active) return null;
    return active.insertionID ? { kind: 'insertion', insertionID: active.insertionID } : { kind: active.isImage ? 'image' : 'text', anchor: JSON.parse(JSON.stringify(active.anchor)) };
  }
  function positionInfo() {
    if (!canPositioning || !active || !checkRoute()) return { supported: false, reason: '请先选择一段独立文字或图片' };
    if (gesture) return { ...(gesture.pendingInfo || gesture.info), ...(gesture.pending?.values || {}), box: gesture.info.element.getBoundingClientRect() };
    if (active.insertionID && !selectedInsertion()) return { supported: false, reason: '这段新增文字已撤销，可重做恢复' };
    if (active.insertionID && matchMedia('(max-width:640px)').matches) return { supported: false, reason: '紧凑布局按正文顺序显示，宽屏可调整位置' };
    const info = runtime.positionInfo(active.node, active.anchor);
    if (info.supported) return info;
    const reasons = { 'unsupported-position': '固定或吸附的内容暂不支持移动', 'source-translate': '此内容已有独立位移，暂不支持移动', 'unsupported-transform': '此区域存在旋转或立体变换，暂不支持移动', 'invalid-container': '找不到可用的内容区域', 'empty-box': '内容区域太小，无法移动', 'unsupported-element': '请选择一段独立文字或图片' };
    return { ...info, reason: reasons[info.reason] || '此内容暂不支持移动' };
  }
  function positionState() {
    const info = positionInfo();
    if (!info.supported) return { supported: false, reason: info.reason || '此内容暂不支持移动' };
    return { supported: true, anchor: info.anchor, container: info.containerAnchor, x: info.x, y: info.y, width: info.width, height: info.height, breakpoint: info.breakpoint,
      ...(Number.isFinite(info.suggestedWidth) ? { suggestedWidth: info.suggestedWidth } : {}) };
  }
  function positionPatch(document, anchor, breakpoint) {
    if (active?.insertionID) { const record = document.insertions.find(item => item.id === active.insertionID); return record && record.position.breakpoint === breakpoint ? record : null; }
    return document.patches.find(patch => shared.routePath(patch.pagePath) === shared.routePath(config.pagePath) && patchKey(patch.anchor) === patchKey(anchor) && patch.position?.breakpoint === breakpoint);
  }
  function positionCandidate(values, info, id) {
    if (!info.supported || !values || typeof values !== 'object' || Object.keys(values).some(key => !['x', 'y', 'width', 'breakpoint'].includes(key))) return null;
    const breakpoint = values.breakpoint || info.breakpoint;
    if (breakpoint !== info.breakpoint || ![values.x, values.y].every(value => Number.isFinite(value) && value >= 0 && value <= 1)) return null;
    const old = positionPatch(manifest, info.anchor, breakpoint);
    let width = values.width ?? old?.position.width;
    if (width === undefined && Math.abs(values.x - info.x) * info.frame.width >= 2 && Number.isFinite(info.suggestedWidth) && info.suggestedWidth < info.width) width = info.suggestedWidth;
    if (width !== undefined && (!Number.isFinite(width) || width <= 0 || width > 1 || values.x + width > 1 + 1e-9)) return null;
    if (values.x + (width ?? info.width) > 1 + 1e-9 || (!active?.insertionID && values.y + info.height > 1 + 1e-9)) return null;
    const document = JSON.parse(serialise());
    if (active?.insertionID) {
      const insertion = selectedInsertion(document); if (!insertion) return null;
      insertion.position = { container: JSON.parse(JSON.stringify(info.containerAnchor)), x: values.x, y: values.y, coordinateSpace: 'relative', breakpoint: 'base', ...(width !== undefined ? { width } : {}) };
      return { document, values: { x: values.x, y: values.y, breakpoint: 'base', ...(width !== undefined ? { width } : {}) }, id: insertion.id };
    }
    let patch = positionPatch(document, info.anchor, breakpoint);
    if (!patch) patch = document.patches.find(patch => shared.routePath(patch.pagePath) === shared.routePath(config.pagePath) && patchKey(patch.anchor) === patchKey(info.anchor) && !patch.position);
    if (!patch) { patch = { id: id || uuid(), pagePath: config.pagePath, anchor: JSON.parse(JSON.stringify(info.anchor)) }; document.patches.push(patch); }
    patch.position = { container: JSON.parse(JSON.stringify(info.containerAnchor)), x: values.x, y: values.y, coordinateSpace: 'relative', breakpoint, ...(width !== undefined ? { width } : {}) };
    return { document, values: { x: values.x, y: values.y, breakpoint, ...(width !== undefined ? { width } : {}) }, id: patch.id };
  }
  function commitPosition(values, info, id) {
    const candidate = positionCandidate(values, info, id);
    if (!candidate) { if (message) message.textContent = '位置或宽度超出当前内容区域，请先缩窄内容后移动'; return false; }
    if (JSON.stringify(candidate.document) !== serialise()) {
      const saved = checkpointState(); lastHistoryKey = ''; checkpoint('position:' + patchKey(info.anchor));
      manifest = candidate.document;
      if (!budgetAllowsChange(saved)) { runtime.setDocument(manifest); return false; }
      runtime.setDocument(manifest); post();
    }
    positionMode = true; message.textContent = '位置和宽度修改已保留在草稿'; reposition(); return true;
  }
  function positionSelection(values) {
    if (!canPositioning || !checkRoute() || !active) return false;
    if (gesture) finishGesture(true);
    if (!currentSelectionMatches()) { message.textContent = '内容已变化，请重新选择后移动'; return false; }
    input(); return commitPosition(values, positionInfo());
  }
  function widthAtOrigin(width, info, id) {
    const initial = positionCandidate({ x: info.x, y: info.y, width, breakpoint: info.breakpoint }, info, id);
    if (!initial) return null;
    runtime.setDocument(initial.document);
    const resized = runtime.positionInfo(active.node, active.anchor);
    if (!resized.supported) return null;
    const x = Math.max(0, Math.min(1 - width, (info.box.left - resized.frame.left) / resized.frame.width));
    const y = Math.max(0, Math.min(active?.insertionID ? 1 : Math.max(0, 1 - resized.height), (info.box.top - resized.frame.top) / resized.frame.height));
    const candidate = positionCandidate({ x, y, width, breakpoint: info.breakpoint }, resized, initial.id);
    return candidate ? { candidate, info: resized } : null;
  }
  function setWidthFromControl() {
    if (!canPositioning || !active || !checkRoute() || !currentSelectionMatches()) return;
    if (gesture) finishGesture(true);
    input(); const info = positionInfo(), width = Number(positionWidth.value) / 100;
    if (!info.supported) return;
    const result = widthAtOrigin(width, info);
    if (result) commitPosition(result.candidate.values, result.info, result.candidate.id);
    else { runtime.setDocument(manifest); message.textContent = '当前内容区域无法使用该宽度'; reposition(); }
  }
  function currentSelectionMatches() {
    if (!active?.node.isConnected) return false;
    if (active.insertionID) return !!selectedInsertion() && runtime.insertionNode(active.insertionID) === active.node;
    if (active.node.parentElement?.closest('[data-agentshelf-field]')) return true;
    const current = (active.isImage ? runtime.discoverImages() : runtime.discoverText()).find(item => item.node === active.node);
    return current && patchKey(current.anchor) === patchKey(active.anchor);
  }
  function beginGesture(event, mode) {
    if (!canPositioning || event.button !== 0 || !active || !checkRoute()) return;
    input(); const info = positionInfo();
    if (!info.supported) { message.textContent = info.reason || '此内容暂不支持移动'; return; }
    positionMode = true;
    gesture = { info, mode, pointerID: event.pointerId, handle: event.currentTarget, startX: event.clientX, startY: event.clientY, id: positionPatch(manifest, info.anchor, info.breakpoint)?.id || uuid(), pending: null };
    try { event.currentTarget.setPointerCapture(event.pointerId); } catch (_) {}
    event.preventDefault(); event.stopPropagation(); reposition();
  }
  function previewGesture(event) {
    if (!gesture || event.pointerId !== gesture.pointerID) return;
    if (!currentSelectionMatches()) { cancelGesture(); message.textContent = '内容已变化，请重新选择后移动'; return; }
    const state = gesture.info, pixelX = event.clientX - gesture.startX, pixelY = event.clientY - gesture.startY;
    if ((gesture.mode === 'width' ? Math.abs(pixelX) : Math.hypot(pixelX, pixelY)) < 2) {
      if (gesture.pending) { gesture.pending = null; gesture.pendingInfo = null; runtime.setDocument(manifest); reposition(); }
      event.preventDefault(); event.stopPropagation(); return;
    }
    const deltaX = pixelX / state.frame.width, deltaY = pixelY / state.frame.height;
    const old = positionPatch(manifest, state.anchor, state.breakpoint);
    const suggestedWidth = gesture.mode === 'move' && Math.abs(pixelX) >= 2 ? state.suggestedWidth : undefined;
    const initialWidth = gesture.mode === 'move' ? (old?.position.width ?? suggestedWidth ?? state.width) : state.width;
    const maximumWidth = gesture.mode === 'width' ? 1 - Math.max(0, state.x) : 1;
    const width = Math.min(maximumWidth, Math.max(Math.min(24 / state.frame.width, maximumWidth), initialWidth + (gesture.mode === 'width' ? deltaX : 0)));
    const x = Math.max(0, Math.min(1 - width, state.x + (gesture.mode === 'move' ? deltaX : 0)));
    const height = state.element.getBoundingClientRect().height / state.frame.height;
    const y = Math.max(0, Math.min(active?.insertionID ? 1 : Math.max(0, 1 - height), state.y + (gesture.mode === 'move' ? deltaY : 0)));
    const values = { x, y, breakpoint: state.breakpoint, ...(gesture.mode === 'width' || old?.position.width !== undefined || suggestedWidth !== undefined ? { width: Math.min(width, 1 - x) } : {}) };
    let candidate, updatedInfo = { ...state, height };
    if (gesture.mode === 'width') {
      const result = widthAtOrigin(values.width, state, gesture.id);
      candidate = result?.candidate; if (result) updatedInfo = result.info;
    } else candidate = positionCandidate(values, updatedInfo, gesture.id);
    if (candidate) { gesture.pending = candidate; gesture.pendingInfo = updatedInfo; runtime.setDocument(candidate.document); reposition(); }
    else { runtime.setDocument(gesture.pending?.document || manifest); }
    event.preventDefault(); event.stopPropagation();
  }
  function releaseGesture(value) { try { value.handle.releasePointerCapture(value.pointerID); } catch (_) {} }
  function finishGesture(commit) {
    const value = gesture; if (!value) return false;
    gesture = null; releaseGesture(value);
    if (commit && value.pending && checkRoute() && currentSelectionMatches()) return commitPosition(value.pending.values, value.pendingInfo || value.info, value.id);
    runtime.setDocument(manifest); reposition(); return false;
  }
  function cancelGesture(notify = true, repositionNow = true) {
    if (!gesture) return false;
    const value = gesture; gesture = null; releaseGesture(value); runtime.setDocument(manifest);
    if (notify && message) message.textContent = '已取消本次移动和宽度调整';
    if (repositionNow) reposition(); return true;
  }
  function endPointerGesture(event) { if (gesture && event.pointerId === gesture.pointerID) { previewGesture(event); finishGesture(true); event.preventDefault(); event.stopPropagation(); } }
  function cancelPointerGesture(event) { if (gesture && event.pointerId === gesture.pointerID) { cancelGesture(); event.preventDefault(); event.stopPropagation(); } }
  function scrollOrResize() { if (gesture) cancelGesture(); reposition(); }
  function elementAnchor() { return active ? { selector: active.anchor.selector, tag: active.anchor.tag } : null; }
  function syncTypography() {
    if (!typography || !active) return;
    const style = (active.insertionID ? selectedInsertion()?.style : existingPatch(elementAnchor())?.style) || {};
    for (const control of typography.querySelectorAll('[data-property]')) {
      const key = control.dataset.property;
      control.value = style[key] === undefined ? (key === 'color' ? '#111111' : '') : String(style[key]);
    }
  }
  function styleInput(event) {
    if (!checkRoute() || !canTypography || !active || active.isImage) return;
    const property = event.target.dataset.property;
    if (!['font', 'fontSize', 'color', 'alignment', 'weight'].includes(property)) return;
    const anchor = elementAnchor(), previous = active.insertionID ? selectedInsertion() : existingPatch(anchor);
    if (active.insertionID && !previous) return;
    const style = { ...(previous?.style || {}) }, value = event.target.value;
    if (!value) delete style[property];
    else if (property === 'fontSize' || property === 'weight') {
      const number = Number(value);
      if (!Number.isFinite(number) || (property === 'fontSize' && (number < 8 || number > 200)) || (property === 'weight' && (number < 100 || number > 900 || number % 100 !== 0))) return;
      style[property] = number;
    } else {
      if (property === 'font' && !['system', 'sansSerif', 'serif', 'monospace'].includes(value)) return;
      if (property === 'alignment' && !['left', 'center', 'right', 'justify'].includes(value)) return;
      if (property === 'color' && !/^#[\da-f]{6}([\da-f]{2})?$/i.test(value)) return;
      style[property] = value;
    }
    const saved = checkpointState(); checkpoint(active.insertionID ? 'insertion-style:' + active.insertionID : 'style:' + patchKey(anchor));
    if (active.insertionID) {
      if (Object.keys(style).length) previous.style = style; else delete previous.style;
      if (!budgetAllowsChange(saved)) { syncTypography(); return; }
      runtime.setDocument(manifest); message.textContent = '新增文字样式已保留在草稿'; post(); reposition(); return;
    }
    let patch = previous;
    if (!patch && Object.keys(style).length) { patch = { id: uuid(), pagePath: config.pagePath, anchor }; manifest.patches.push(patch); }
    if (patch) {
      if (Object.keys(style).length) patch.style = style;
      else { delete patch.style; if (patch.text === undefined && !patch.imageAsset && !patch.position) manifest.patches = manifest.patches.filter(item => item !== patch); }
    }
    if (!budgetAllowsChange(saved)) { syncTypography(); return; }
    runtime.setDocument(manifest); message.textContent = '样式修改已保留在草稿'; post(); reposition();
  }
  function open(anchor, node, styleOnly = false) {
    if (!checkRoute() || !editing || !node?.isConnected) return false;
    const legacy = node.parentElement?.closest('[data-agentshelf-field]');
    const isImage = node.nodeType === Node.ELEMENT_NODE && node.localName === 'img';
    const textEnabled = canText && node.nodeType === Node.TEXT_NODE && !styleOnly && !legacy;
    if (isImage ? (!canImages && !canPositioning) : (!textEnabled && !canTypography && !canPositioning)) return false;
    close();
    textarea.disabled = false; for (const control of typography.querySelectorAll('input,select')) control.disabled = false;
    const patch = existingPatch(anchor);
    active = { anchor: JSON.parse(JSON.stringify(patch?.anchor || anchor)), node, textEnabled, isImage, token: uuid() };
    panel.querySelector('.head span').textContent = isImage ? '替换图片' : (canTypography ? '编辑文字与样式' : '编辑文字');
    textarea.hidden = !textEnabled; typography.hidden = !canTypography || isImage; imageTools.hidden = !isImage || !canImages;
    textarea.value = currentValue(); message.textContent = isImage ? '支持 PNG、JPEG、WebP；保留替代文字，宽度可在下方调整' : (textEnabled ? '修改自动保留；字体和样式作用于此文字所在元素' : '字体和样式作用于此文字所在元素'); panel.hidden = false; syncTypography(); reposition();
    if (textEnabled) { textarea.focus(); textarea.setSelectionRange(textarea.value.length, textarea.value.length); }
    lastHistoryKey = ''; syncHistoryControls(); syncManagedSelection(); return true;
  }
  function textAtEvent(event) {
    const range = document.caretRangeFromPoint?.(event.clientX, event.clientY);
    const node = range?.startContainer;
    const candidates = runtime.discoverText();
    return candidates.find(item => item.node === node) || candidates.find(item => event.target === item.node.parentElement && candidates.filter(other => other.node.parentElement === event.target).length === 1);
  }
  function handleDoubleClick(event) {
    if (host?.contains(event.target)) return;
    const insertion = event.target instanceof Element ? event.target.closest('[data-agentshelf-insertion]') : null;
    if (insertion && selectInsertion(insertion.dataset.agentshelfInsertion)) { event.preventDefault(); event.stopPropagation(); return; }
    if (event.target instanceof Element && event.target.closest('[data-agentshelf-field]')) return;
    const target = textAtEvent(event);
    if (target && open(target.anchor, target.node)) { event.preventDefault(); event.stopPropagation(); }
  }
  function selectLegacyStyle(event) {
    if ((!canTypography && !canPositioning) || !(event.target instanceof Element) || !event.target.closest('[data-agentshelf-field]')) return;
    const target = textAtEvent(event);
    if (target) open(target.anchor, target.node, true);
  }
  function selectLinkText(event) {
    if (!editing || !(event.target instanceof Element) || !event.target.closest('a') || event.target.closest('img,[data-agentshelf-field]')) return;
    const target = textAtEvent(event);
    if (!target || !event.target.closest('a').contains(target.node)) return;
    const range = document.createRange(); range.selectNodeContents(target.node);
    const hit = Array.from(range.getClientRects()).some(rect => event.clientX >= rect.left && event.clientX <= rect.right && event.clientY >= rect.top && event.clientY <= rect.bottom);
    if (hit && open(target.anchor, target.node)) { event.preventDefault(); event.stopPropagation(); }
  }
  function selectImage(event) {
    if ((!canImages && !canPositioning) || !(event.target instanceof Element)) return;
    const node = event.target.closest('img'), target = runtime.discoverImages().find(item => item.node === node);
    if (target && open(target.anchor, target.node)) { event.preventDefault(); event.stopPropagation(); }
  }
  function imageData(dataURL) {
    if (typeof dataURL !== 'string') return null;
    const match = dataURL.match(/^data:(image\/(?:png|jpeg|webp));base64,([A-Za-z0-9+/]+={0,2})$/);
    if (!match || match[2].length % 4 !== 0) return null;
    const bytes = match[2].length / 4 * 3 - (match[2].endsWith('==') ? 2 : match[2].endsWith('=') ? 1 : 0);
    return bytes > 0 && bytes <= (config.maximumAssetBytes || 5 * 1024 * 1024) ? { mimeType: match[1], byteCount: bytes } : null;
  }
  function requestImage(dataURL) {
    if (!checkRoute() || !canImages || !active?.isImage || !imageData(dataURL)) { if (message) message.textContent = '请选择不超过 5 MiB 的 PNG、JPEG 或 WebP 图片'; return null; }
    if (pendingAssets.size >= 8) { message.textContent = '请等待正在导入的图片'; return null; }
    const current = runtime.discoverImages().find(item => item.node === active.node);
    if (!current || patchKey(current.anchor) !== patchKey(active.anchor)) { message.textContent = '图片内容已变化，请重新选择后替换'; return null; }
    const requestID = uuid();
    pendingAssets.set(requestID, { anchor: JSON.parse(JSON.stringify(active.anchor)), node: active.node, token: active.token, pagePath: config.pagePath });
    active.latestImageRequest = requestID; message.textContent = '正在验证并导入图片…';
    window.webkit?.messageHandlers?.agentShelfEditor?.postMessage({ nonce: config.nonce, kind: 'universalAsset', requestID, dataURL });
    return requestID;
  }
  function readImage() {
    const file = imageInput.files?.[0]; imageInput.value = '';
    if (!file || !active?.isImage) return;
    const extensions = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', webp: 'image/webp' };
    const mimeType = file.type || extensions[file.name.split('.').pop().toLowerCase()];
    if (!['image/png', 'image/jpeg', 'image/webp'].includes(mimeType) || file.size <= 0 || file.size > (config.maximumAssetBytes || 5 * 1024 * 1024)) { message.textContent = '请选择不超过 5 MiB 的 PNG、JPEG 或 WebP 图片'; return; }
    const token = active.token, reader = new FileReader();
    reader.onload = () => { if (active?.token === token) requestImage(reader.result); };
    reader.onerror = () => { if (active?.token === token) message.textContent = '无法读取图片，原图保持不变'; };
    reader.readAsDataURL(file.type ? file : new Blob([file], { type: mimeType }));
  }
  function receiveAsset(requestID, descriptor, dataURL) {
    const request = pendingAssets.get(requestID);
    if (!request || !descriptor || !imageData(dataURL)) return false;
    const mime = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/webp': 'webp' }, data = imageData(dataURL);
    if (!/^[\da-f]{64}$/.test(descriptor.id) || descriptor.path !== 'agentshelf-assets/' + descriptor.id + '.' + mime[descriptor.mimeType] || descriptor.mimeType !== data.mimeType || descriptor.byteCount !== data.byteCount || ![descriptor.width, descriptor.height, descriptor.byteCount].every(Number.isInteger) || descriptor.width < 1 || descriptor.height < 1 || descriptor.width > 8192 || descriptor.height > 8192 || descriptor.width * descriptor.height > 16000000) return false;
    const asset = { id: descriptor.id, path: descriptor.path, mimeType: descriptor.mimeType, width: descriptor.width, height: descriptor.height, byteCount: descriptor.byteCount };
    const known = assetRegistry.get(asset.id);
    if (known && Object.keys(asset).some(key => known[key] !== asset[key])) return false;
    if (!known && (assetRegistry.size >= 128 || Array.from(assetRegistry.values()).reduce((sum, value) => sum + value.byteCount, asset.byteCount) > 32 * 1024 * 1024)) return false;
    pendingAssets.delete(requestID); assetRegistry.set(asset.id, asset); retainRegisteredAssets(manifest);
    // Native has already registered this descriptor. Keep that registry even if
    // the user's selection has moved, but never apply a stale replacement.
    if (!checkRoute() || !active?.isImage || active.token !== request.token || active.latestImageRequest !== requestID || active.node !== request.node || !request.node.isConnected || patchKey(active.anchor) !== patchKey(request.anchor)) return false;
    const current = runtime.discoverImages().find(item => item.node === request.node);
    if (!current || patchKey(current.anchor) !== patchKey(request.anchor)) { message.textContent = '图片已切换，未替换当前图片'; return false; }
    const saved = checkpointState(); lastHistoryKey = ''; checkpoint('image:' + patchKey(request.anchor));
    let patch = existingPatch(request.anchor);
    if (!patch) { patch = { id: uuid(), pagePath: request.pagePath, anchor: request.anchor }; manifest.patches.push(patch); }
    patch.imageAsset = asset.id;
    if (!budgetAllowsChange(saved)) return false;
    runtime.setAssetPreview(asset.id, dataURL); runtime.setDocument(manifest); message.textContent = '图片替换已保留在草稿'; post(); reposition(); return true;
  }
  function receiveAssetFailure(requestID, reason) {
    const request = pendingAssets.get(requestID); if (!request) return false;
    pendingAssets.delete(requestID);
    if (active?.token === request.token && active.latestImageRequest === requestID && message) message.textContent = typeof reason === 'string' && reason.length <= 1024 ? reason : '图片导入失败，原图保持不变';
    return true;
  }
  function undo() {
    if (gesture) return cancelGesture();
    if (!checkRoute() || !editing || !history.length) return false;
    future.push(serialise()); manifest = retainRegisteredAssets(JSON.parse(history.pop())); lastHistoryKey = ''; runtime.setDocument(manifest);
    if (active) { syncManagedSelection(); textarea.value = currentValue(); syncTypography(); } message.textContent = '已撤销上一步修改'; post(); reposition(); return true;
  }
  function redo() {
    if (gesture) return cancelGesture();
    if (!checkRoute() || !editing || !future.length) return false;
    history.push(serialise()); manifest = retainRegisteredAssets(JSON.parse(future.pop())); lastHistoryKey = ''; runtime.setDocument(manifest);
    if (active) { syncManagedSelection(); textarea.value = currentValue(); syncTypography(); } message.textContent = '已重做上一步修改'; post(); reposition(); return true;
  }
  function historyKeydown(event) {
    if (!editing || destroyed || event.isComposing) return;
    const inside = host && event.composedPath().includes(host);
    if (event.key === 'Escape' && insertionMode) { cancelTextInsertion(); event.preventDefault(); event.stopImmediatePropagation(); return; }
    if (event.key === 'Escape' && gesture) { cancelGesture(); event.preventDefault(); event.stopImmediatePropagation(); return; }
    if (event.key === 'Escape' && inside && active) { close(); event.preventDefault(); event.stopImmediatePropagation(); return; }
    if (!(event.metaKey || event.ctrlKey) || event.altKey || (event.key || '').toLowerCase() !== 'z') return;
    const target = event.target instanceof Element ? event.target : event.target?.parentElement;
    if (!inside && target?.closest('input,textarea,select,[contenteditable]:not([contenteditable="false"])')) return;
    if (gesture) { cancelGesture(); event.preventDefault(); event.stopImmediatePropagation(); return; }
    if (!(event.shiftKey ? future.length : history.length) || !checkRoute()) return;
    event.preventDefault(); event.stopImmediatePropagation();
    event.shiftKey ? redo() : undo();
  }
  function install() {
    if (!editing || destroyed) return;
    host = document.createElement('div'); host.dataset.agentshelfEditorUi = 'true';
    host.style.cssText = 'position:fixed;inset:0;z-index:2147483647;pointer-events:none;';
    const shadow = host.attachShadow({ mode: 'closed' });
    // Static chrome only: website/user text is assigned via textarea.value.
    shadow.innerHTML = `<style>:host{all:initial;font:13px -apple-system,BlinkMacSystemFont,sans-serif;color:#111}*{box-sizing:border-box}input::placeholder{color:#111;opacity:1}[hidden]{display:none!important}.outline{position:fixed;border:2px solid #087ea4;border-radius:3px;pointer-events:none}.panel{position:fixed;pointer-events:auto;background:white;border:1px solid #b7c1c8;border-radius:10px;padding:12px;box-shadow:0 8px 28px #0003;max-height:calc(100vh - 24px);overflow:auto}.head{display:flex;align-items:center;justify-content:space-between;margin-bottom:8px;font-weight:600}button,select,input{font:inherit;color:#111;background:#f2f5f7;border:1px solid #a8b0b8;border-radius:5px;padding:4px 6px}button{cursor:pointer}textarea{display:block;width:100%;min-height:110px;resize:vertical;color:#111;background:white;font:14px/1.5 -apple-system,BlinkMacSystemFont,sans-serif;padding:8px;border:1px solid #8a959e;border-radius:5px;white-space:pre-wrap}.typography{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-top:10px}.typography label{display:flex;flex-direction:column;gap:3px}.typography input,.typography select{width:100%;min-height:28px}.message{margin-top:8px;line-height:1.4;color:#111}</style><div class="outline" hidden></div><section class="panel" hidden aria-label="AgentShelf 文字编辑"><div class="head"><span>编辑文字与样式</span><button type="button">完成</button></div><textarea aria-label="文字内容" spellcheck="true"></textarea><div class="typography" hidden><label>字体<select data-property="font"><option value="">原字体</option><option value="system">系统字体</option><option value="sansSerif">无衬线</option><option value="serif">衬线</option><option value="monospace">等宽</option></select></label><label>字号（px）<input data-property="fontSize" type="number" min="8" max="200" step="1" placeholder="原字号"></label><label>文字颜色<input data-property="color" type="color" value="#111111"></label><label>对齐<select data-property="alignment"><option value="">原对齐</option><option value="left">左对齐</option><option value="center">居中</option><option value="right">右对齐</option><option value="justify">两端对齐</option></select></label><label>粗细<select data-property="weight"><option value="">原粗细</option><option value="100">100</option><option value="200">200</option><option value="300">300</option><option value="400">400 正常</option><option value="500">500</option><option value="600">600</option><option value="700">700 粗体</option><option value="800">800</option><option value="900">900</option></select></label></div><div class="message" role="status"></div></section>`;
    panel = shadow.querySelector('.panel'); textarea = shadow.querySelector('textarea'); outline = shadow.querySelector('.outline'); message = shadow.querySelector('.message'); typography = shadow.querySelector('.typography');
    shadow.querySelector('style').textContent += '.history-actions{display:flex;gap:4px}.head{gap:8px}button:disabled{cursor:default;opacity:.45}';
    const doneButton = shadow.querySelector('.head > button'), actions = document.createElement('div'); actions.className = 'history-actions';
    actions.innerHTML = '<button type="button" data-history="undo" title="撤销上一步修改（⌘Z）">撤销</button><button type="button" data-history="redo" title="重做上一步修改（⇧⌘Z）">重做</button>';
    undoButton = actions.querySelector('[data-history="undo"]'); redoButton = actions.querySelector('[data-history="redo"]');
    undoButton.addEventListener('click', undo); redoButton.addEventListener('click', redo); doneButton.addEventListener('click', close);
    shadow.querySelector('.head').append(actions); actions.append(doneButton); syncHistoryControls();
    imageTools = document.createElement('div'); imageTools.hidden = true;
    imageTools.innerHTML = '<button type="button">替换图片…</button><input type="file" accept="image/png,image/jpeg,image/webp,.png,.jpg,.jpeg,.webp" hidden>';
    imageInput = imageTools.querySelector('input'); imageTools.querySelector('button').addEventListener('click', () => imageInput.click()); imageInput.addEventListener('change', readImage);
    panel.insertBefore(imageTools, typography);
    removeInsertionButton = document.createElement('button'); removeInsertionButton.type = 'button'; removeInsertionButton.dataset.removeInsertion = 'true'; removeInsertionButton.textContent = '删除新增文字'; removeInsertionButton.hidden = true;
    removeInsertionButton.addEventListener('click', removeSelectedInsertion); panel.insertBefore(removeInsertionButton, message);
    const globalTools = document.createElement('div'); globalTools.className = 'global-tools'; globalTools.hidden = !canInsertion;
    globalTools.innerHTML = '<button type="button" data-insert-mode aria-pressed="false">插入文字</button><span class="insertion-hint" hidden></span>';
    insertionButton = globalTools.querySelector('[data-insert-mode]'); insertionHint = globalTools.querySelector('.insertion-hint');
    insertionButton.addEventListener('click', () => { if (insertionMode) cancelTextInsertion(); else beginTextInsertion(); }); shadow.append(globalTools);
    positionTools = document.createElement('div'); positionTools.className = 'position-tools'; positionTools.hidden = !canPositioning;
    positionTools.innerHTML = '<div class="position-row"><button type="button" data-position-toggle>移动/调整宽度</button><label>宽度（%）<input type="number" min="1" max="100" step="1" data-position-width aria-label="块宽度百分比"></label></div><p class="position-hint"></p>';
    positionToggle = positionTools.querySelector('[data-position-toggle]'); positionWidth = positionTools.querySelector('[data-position-width]'); positionHint = positionTools.querySelector('.position-hint');
    positionToggle.addEventListener('click', () => {
      if (gesture) finishGesture(true);
      const info = positionInfo(); if (!info.supported) { message.textContent = info.reason || '此内容暂不支持移动'; return; }
      positionMode = !positionMode; message.textContent = positionMode ? '拖动移动柄；右侧方块调整宽度；按 Esc 取消本次拖动' : '已结束移动，可继续编辑文字'; reposition();
    });
    positionWidth.addEventListener('change', setWidthFromControl); panel.insertBefore(positionTools, message);
    moveHandle = document.createElement('button'); moveHandle.type = 'button'; moveHandle.className = 'move-handle'; moveHandle.textContent = '移动'; moveHandle.setAttribute('aria-label', '拖动选中块'); moveHandle.hidden = true;
    widthHandle = document.createElement('button'); widthHandle.type = 'button'; widthHandle.className = 'width-handle'; widthHandle.setAttribute('aria-label', '拖动调整宽度'); widthHandle.hidden = true;
    moveHandle.addEventListener('pointerdown', event => beginGesture(event, 'move')); widthHandle.addEventListener('pointerdown', event => beginGesture(event, 'width'));
    shadow.append(moveHandle, widthHandle);
    shadow.querySelector('style').textContent += '.position-tools{margin-top:10px;border-top:1px solid #cbd5dd;padding-top:10px}.position-row{display:flex;align-items:center;gap:8px}.position-row label{display:flex;align-items:center;gap:4px}.position-row input{width:60px}.position-hint{margin:6px 0 0;line-height:1.4;color:#111}.move-handle{position:fixed;pointer-events:auto;cursor:move;touch-action:none;background:#e9f8ff;border-color:#087ea4;padding:3px 6px}.width-handle{position:fixed;width:14px;height:24px;padding:0;pointer-events:auto;cursor:ew-resize;touch-action:none;background:#087ea4;border-color:white;border-radius:3px}';
    shadow.querySelector('.head span').textContent = canTypography ? '编辑文字与样式' : '编辑文字';
    shadow.querySelector('style').textContent += '.global-tools{position:fixed;left:12px;top:12px;display:flex;align-items:center;gap:8px;max-width:calc(100vw - 24px);padding:6px;background:white;border:1px solid #b7c1c8;border-radius:8px;pointer-events:auto;box-shadow:0 3px 14px #0002}.insertion-hint{color:#111;font-size:12px;line-height:1.4}[data-remove-insertion]{margin-top:10px;color:#a51d25;border-color:#bc6065}textarea::placeholder{color:#111;opacity:1}';
    typography.addEventListener('input', styleInput);
    textarea.addEventListener('input', input);
    shadow.addEventListener('keydown', event => event.stopPropagation());
    document.documentElement.append(host);
    document.addEventListener('dblclick', handleDoubleClick, true);
    document.addEventListener('click', placeInsertionClick, true);
    document.addEventListener('click', selectLegacyStyle, true);
    document.addEventListener('click', selectLinkText, true);
    document.addEventListener('click', selectImage, true);
    document.addEventListener('pointerdown', outside, true);
    document.addEventListener('keydown', historyKeydown, true);
    document.addEventListener('pointermove', previewGesture, true); document.addEventListener('pointerup', endPointerGesture, true); document.addEventListener('pointercancel', cancelPointerGesture, true);
    window.addEventListener('scroll', scrollOrResize, true); window.addEventListener('resize', scrollOrResize);
  }
  function outside(event) { if (active && !event.composedPath().includes(host)) close(); }
  const api = Object.freeze({
    collect(includeBaseline = false) { if (!checkRoute() || !editing) return []; if (gesture) finishGesture(true); if (active) input(); const value = serialise(); return !includeBaseline && value === baseline ? [] : [{ id: '/__universal/document', value, nonce: config.nonce }]; },
    discover() { return runtime.discoverText().map(({ anchor, value, rect }) => ({ anchor, value, rect })); },
    discoverImages() { return runtime.discoverImages().map(({ anchor, src, alt }) => ({ anchor, src, alt })); },
    select(anchor) {
      const candidate = runtime.discoverText().find(item => patchKey(item.anchor) === patchKey(anchor)) || (canImages || canPositioning ? runtime.discoverImages().find(item => patchKey(item.anchor) === patchKey(anchor)) : null);
      return candidate ? open(candidate.anchor, candidate.node) : false;
    },
    undo, redo, requestImage, receiveAsset, receiveAssetFailure, positionState, positionSelection, beginTextInsertion, insertTextAt, selectInsertion, selectionState, removeSelectedInsertion,
    setTypography(value) {
      if (!canTypography || !active || active.isImage || !value || typeof value !== 'object') return false;
      for (const property of ['font', 'fontSize', 'color', 'alignment', 'weight']) {
        if (Object.prototype.hasOwnProperty.call(value, property)) styleInput({ target: { dataset: { property }, value: value[property] == null ? '' : String(value[property]) } });
      }
      syncTypography(); return true;
    },
    capabilities() { return { text: canText, typography: canTypography, images: canImages, positioning: canPositioning, insertion: canInsertion }; },
    status() { return runtime.status(); },
    // Native uses this after accepting/undoing an independently validated model.
    replaceDocument(value) { close(); for (const asset of value.assets) assetRegistry.set(asset.id, asset); manifest = retainRegisteredAssets(JSON.parse(JSON.stringify(value))); history.length = 0; future.length = 0; lastHistoryKey = ''; lastPosted = serialise(); baseline = serialise(); runtime.setDocument(manifest); syncHistoryControls(); },
    destroy() {
      close(); cancelTextInsertion(); destroyed = true; syncHistoryControls(); runtime.destroy(); host?.remove();
      clearInterval(routeTimer); window.removeEventListener('hashchange', checkRoute); window.removeEventListener('popstate', checkRoute);
      clearTimeout(layoutTimer); layoutTimer = null;
      pendingAssets.clear();
      document.removeEventListener('dblclick', handleDoubleClick, true); document.removeEventListener('click', placeInsertionClick, true); document.removeEventListener('click', selectLegacyStyle, true); document.removeEventListener('click', selectLinkText, true); document.removeEventListener('click', selectImage, true); document.removeEventListener('pointerdown', outside, true); document.removeEventListener('keydown', historyKeydown, true);
      document.removeEventListener('pointermove', previewGesture, true); document.removeEventListener('pointerup', endPointerGesture, true); document.removeEventListener('pointercancel', cancelPointerGesture, true);
      window.removeEventListener('scroll', scrollOrResize, true); window.removeEventListener('resize', scrollOrResize);
    }
  });
  Object.defineProperty(window, '__agentShelfUniversalEditor', { value: api, configurable: true });
  if (!window.__agentShelfEditor) Object.defineProperty(window, '__agentShelfEditor', { value: api, configurable: true });
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', install, { once: true }); else install();
})();
