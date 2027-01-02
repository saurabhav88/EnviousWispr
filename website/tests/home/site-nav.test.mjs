import test from 'node:test';
import assert from 'node:assert/strict';
import { install, bootstrap } from '../../src/scripts/site-nav.js';

class MockClassList {
  constructor(initial = '') {
    this.set = new Set(initial.split(/\s+/).filter(Boolean));
  }
  contains(name) {
    return this.set.has(name);
  }
  add(...names) {
    for (const n of names) this.set.add(n);
  }
  remove(...names) {
    for (const n of names) this.set.delete(n);
  }
  toggle(name, force) {
    const next = force === undefined ? !this.set.has(name) : Boolean(force);
    if (next) this.set.add(name);
    else this.set.delete(name);
    return next;
  }
  toString() {
    return [...this.set].join(' ');
  }
}

class MockNode extends EventTarget {
  constructor(tagName = 'div', attrs = {}, doc = null) {
    super();
    this.tagName = tagName.toLowerCase();
    this.ownerDocument = doc;
    this.dataset = {};
    this.attrs = {};
    this.classList = new MockClassList(attrs.class ?? '');
    this.childNodes = [];
    this.parentNode = null;
    this.hidden = false;
    this.focused = false;
    for (const [k, v] of Object.entries(attrs)) {
      if (k !== 'class') this.setAttribute(k, v);
    }
  }
  get className() {
    return this.classList.toString();
  }
  set className(value) {
    this.classList = new MockClassList(String(value ?? ''));
  }
  get id() {
    return this.attrs.id ?? '';
  }
  set id(value) {
    this.attrs.id = String(value);
  }
  setAttribute(name, value) {
    this.attrs[name] = String(value);
  }
  getAttribute(name) {
    return this.attrs[name] ?? null;
  }
  append(...nodes) {
    for (const node of nodes) {
      if (node.parentNode) {
        node.parentNode.childNodes = node.parentNode.childNodes.filter((n) => n !== node);
      }
      node.parentNode = this;
      this.childNodes.push(node);
    }
  }
  cloneNode(deep = false) {
    const copy = new MockNode(this.tagName, { ...this.attrs, class: this.className }, this.ownerDocument);
    copy.dataset = { ...this.dataset };
    copy.textContent = this.textContent;
    if (deep) {
      for (const child of this.childNodes) copy.append(child.cloneNode(true));
    }
    return copy;
  }
  replaceWith(next) {
    if (!this.parentNode) return;
    const siblings = this.parentNode.childNodes;
    const idx = siblings.indexOf(this);
    if (idx >= 0) {
      siblings[idx] = next;
      next.parentNode = this.parentNode;
      this.parentNode = null;
    }
  }
  focus() {
    if (this.ownerDocument) this.ownerDocument.activeElement = this;
    this.focused = true;
  }
  contains(target) {
    if (!target) return false;
    let cur = target;
    while (cur) {
      if (cur === this) return true;
      cur = cur.parentNode;
    }
    return false;
  }
  closest(selector) {
    let cur = this;
    while (cur) {
      if (matchesSelector(cur, selector)) return cur;
      cur = cur.parentNode;
    }
    return null;
  }
  querySelector(selector) {
    return this.querySelectorAll(selector)[0] ?? null;
  }
  querySelectorAll(selector) {
    const out = [];
    const walk = (node) => {
      for (const child of node.childNodes) {
        if (matchesSelector(child, selector)) out.push(child);
        walk(child);
      }
    };
    walk(this);
    return out;
  }
}

function matchesSelector(node, selector) {
  if (!node || !selector) return false;
  if (selector.startsWith('.')) return node.classList.contains(selector.slice(1));
  if (selector === '[data-nav-mobile-trigger]') return 'navMobileTrigger' in node.dataset;
  if (selector === '[data-nav-parent]') return 'navParent' in node.dataset;
  if (selector === '[data-nav-trigger]') return 'navTrigger' in node.dataset;
  if (selector === '[data-nav-panel]') return 'navPanel' in node.dataset;
  const attrMatch = selector.match(/^\[([a-z0-9-]+)="([^"]+)"\]$/i);
  if (attrMatch) return node.getAttribute(attrMatch[1]) === attrMatch[2];
  if (selector === 'a[href]') return node.tagName === 'a' && typeof node.attrs.href === 'string';
  return false;
}

function createFixture(groupCount, { incompleteIndex = -1, omitMobile = false, omitNav = false } = {}) {
  const doc = new EventTarget();
  const html = new MockNode('html', {}, doc);
  html.dataset.navJs = '';
  const body = new MockNode('body', {}, doc);
  html.append(body);

  const header = new MockNode('header', { class: 'site-chrome chrome-header' }, doc);
  body.append(header);

  let mobileLink = null;
  if (!omitMobile) {
    mobileLink = new MockNode('a', { class: 'chrome-mobile-trigger', href: '#site-navigation' }, doc);
    mobileLink.dataset.navMobileTrigger = '';
    header.append(mobileLink);
  }

  let nav = null;
  if (!omitNav) {
    nav = new MockNode('nav', { class: 'main-nav', id: 'site-navigation' }, doc);
    header.append(nav);
  }

  const groups = [];
  for (let i = 0; i < groupCount; i++) {
    const parent = new MockNode('div', { class: 'menu-parent' }, doc);
    parent.dataset.navParent = '';
    const link = new MockNode('a', { class: 'nav-trigger', id: `group-${i}-trigger`, href: `/g${i}/` }, doc);
    link.dataset.navTrigger = '';
    const label = new MockNode('span', {}, doc);
    label.textContent = `Group ${i}`;
    link.append(label);
    const panel = new MockNode('div', { class: 'menu-panel', id: `group-${i}-menu` }, doc);
    if (i !== incompleteIndex) {
      panel.dataset.navPanel = '';
    }
    const item = new MockNode('a', { href: `/g${i}/item/` }, doc);
    panel.append(item);
    parent.append(link, panel);
    (nav ?? header).append(parent);
    groups.push({ parent, link, panel, item });
  }

  const outside = new MockNode('main', {}, doc);
  body.append(outside);

  const media = new EventTarget();
  media.matches = false;
  const win = { matchMedia: () => media };

  Object.assign(doc, {
    documentElement: html,
    body,
    activeElement: null,
    createElement: (tag) => new MockNode(tag, {}, doc),
    querySelector: (selector) => html.querySelector(selector),
    querySelectorAll: (selector) => html.querySelectorAll(selector),
  });

  const emit = (target, type, props = {}) => {
    const event = new Event(type);
    for (const [k, v] of Object.entries(props)) {
      Object.defineProperty(event, k, { value: v, configurable: true });
    }
    target.dispatchEvent(event);
    return event;
  };

  return { doc, win, media, header, nav, mobileLink, groups, outside, emit };
}

for (const count of [2, 3, 5]) {
  test(`site-nav wires ${count} dynamic groups with single-open, outside click, link click, and Escape`, () => {
    const f = createFixture(count);
    assert.equal(install(f.doc, f.win), true);
    assert.equal(f.header.dataset.navReady, 'true');

    const buttons = f.groups.map((g) => g.parent.querySelector('.nav-trigger'));
    for (let i = 0; i < count; i++) {
      assert.equal(buttons[i].tagName, 'button');
      assert.equal(buttons[i].getAttribute('aria-expanded'), 'false');
      assert.equal(buttons[i].getAttribute('aria-controls'), f.groups[i].panel.id);
      assert.equal(f.groups[i].panel.hidden, true);
    }

    // Open first, switch to last -> first closes, last opens.
    f.emit(buttons[0], 'click');
    assert.equal(f.groups[0].panel.hidden, false);
    assert.equal(buttons[0].getAttribute('aria-expanded'), 'true');

    f.emit(buttons[count - 1], 'click');
    assert.equal(f.groups[0].panel.hidden, true);
    assert.equal(buttons[0].getAttribute('aria-expanded'), 'false');
    assert.equal(f.groups[count - 1].panel.hidden, false);
    assert.equal(buttons[count - 1].getAttribute('aria-expanded'), 'true');

    // Escape closes active dropdown and returns focus to its button.
    f.emit(f.doc, 'keydown', { key: 'Escape' });
    assert.equal(f.groups[count - 1].panel.hidden, true);
    assert.equal(buttons[count - 1].getAttribute('aria-expanded'), 'false');
    assert.equal(f.doc.activeElement, buttons[count - 1]);

    // Clicking a middle group opens it; clicking outside closes it.
    f.emit(buttons[1], 'click');
    assert.equal(f.groups[1].panel.hidden, false);
    f.emit(f.doc, 'click', { target: f.outside });
    for (const g of f.groups) assert.equal(g.panel.hidden, true);

    // Clicking a trigger twice toggles it closed.
    f.emit(buttons[1], 'click');
    assert.equal(f.groups[1].panel.hidden, false);
    f.emit(buttons[1], 'click');
    assert.equal(f.groups[1].panel.hidden, true);
  });
}

test('site-nav closes innermost open dropdown before closing mobile drawer on Escape, and closes all on nav link click', () => {
  const f = createFixture(3);
  assert.equal(install(f.doc, f.win), true);
  const mobileBtn = f.header.querySelector('[aria-controls="site-navigation"]');
  const firstBtn = f.groups[0].parent.querySelector('.nav-trigger');

  f.emit(mobileBtn, 'click');
  assert.equal(f.nav.classList.contains('open'), true);
  assert.equal(mobileBtn.getAttribute('aria-label'), 'Close navigation');

  f.emit(firstBtn, 'click');
  assert.equal(f.groups[0].panel.hidden, false);

  // First Escape closes dropdown only.
  f.emit(f.doc, 'keydown', { key: 'Escape' });
  assert.equal(f.groups[0].panel.hidden, true);
  assert.equal(f.nav.classList.contains('open'), true);
  assert.equal(f.doc.activeElement, firstBtn);

  // Second Escape closes mobile menu and focuses mobile button.
  f.emit(f.doc, 'keydown', { key: 'Escape' });
  assert.equal(f.nav.classList.contains('open'), false);
  assert.equal(f.doc.activeElement, mobileBtn);

  // Clicking a destination link inside nav closes open dropdown and mobile menu.
  f.emit(mobileBtn, 'click');
  f.emit(firstBtn, 'click');
  f.emit(f.nav, 'click', { target: f.groups[0].item });
  assert.equal(f.groups[0].panel.hidden, true);
  assert.equal(f.nav.classList.contains('open'), false);

  // Desktop breakpoint resets open mobile menu.
  f.emit(mobileBtn, 'click');
  assert.equal(f.nav.classList.contains('open'), true);
  f.media.matches = true;
  f.emit(f.media, 'change');
  assert.equal(f.nav.classList.contains('open'), false);
});

test('site-nav fails closed without stamping data-nav-ready when required DOM nodes are missing', () => {
  for (const opts of [{ omitMobile: true }, { omitNav: true }]) {
    const f = createFixture(3, opts);
    assert.equal(bootstrap(f.doc, f.win), false);
    assert.equal(f.header.dataset.navReady, undefined);
    assert.equal('navJs' in f.doc.documentElement.dataset, false);
  }

  const zeroParents = createFixture(0);
  assert.equal(bootstrap(zeroParents.doc, zeroParents.win), false);
  assert.equal(zeroParents.header.dataset.navReady, undefined);
  assert.equal('navJs' in zeroParents.doc.documentElement.dataset, false);
});

test('site-nav rolls back partial DOM mutations and clears navJs if a group is incomplete or wiring throws', () => {
  const originalConsoleError = console.error;
  console.error = () => {};
  try {
    const incomplete = createFixture(3, { incompleteIndex: 1 });
    assert.equal(bootstrap(incomplete.doc, incomplete.win), false);
    assert.equal(incomplete.header.dataset.navReady, undefined);
    assert.equal('navJs' in incomplete.doc.documentElement.dataset, false);

    // Force an error mid-phase-3 after groups have already been replaced.
    const f = createFixture(3);
    f.groups[2].buttonAddBlocked = true;
    const origReplace = f.mobileLink.replaceWith.bind(f.mobileLink);
    f.mobileLink.replaceWith = () => {
      throw new Error('simulated DOM failure');
    };
    assert.equal(bootstrap(f.doc, f.win), false);
    assert.equal(f.header.dataset.navReady, undefined);
    assert.equal('navJs' in f.doc.documentElement.dataset, false);
    for (const g of f.groups) {
      assert.equal(g.panel.hidden, false);
      assert.equal(g.parent.querySelector('.nav-trigger'), g.link);
    }
    f.mobileLink.replaceWith = origReplace;
  } finally {
    console.error = originalConsoleError;
  }
});
