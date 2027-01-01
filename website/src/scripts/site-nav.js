// Shared header behaviour (#2816): dynamic [data-nav-parent] drop-downs and
// the phone menu.
//
// The header is server-rendered as plain links and visible panels. This
// module validates every node it needs BEFORE touching the DOM, builds the
// replacement buttons detached, applies the swap in one pass, and stamps
// data-nav-ready only after every binding succeeded. If anything throws the
// mutations are rolled back, so a failure leaves the no-script header exactly
// as it was delivered.
//
// An inline script in SiteHead.astro stamps html[data-nav-js] before first
// paint so the stylesheet draws the collapsed header from the first frame.
// Every path that does not end in data-nav-ready removes that flag, which
// returns the header to its visible-lists layout.
export function install(doc = document, win = typeof window !== 'undefined' ? window : globalThis) {
  const header = doc?.querySelector?.('.chrome-header');
  if (!header || header.dataset.navReady) return Boolean(header);

  // 1. Query and validate. Nothing is mutated in this phase.
  const nav = header.querySelector('.main-nav');
  const mobileLink = header.querySelector('[data-nav-mobile-trigger]');
  const parents = [...header.querySelectorAll('[data-nav-parent]')];
  if (!nav || !nav.id || !mobileLink || parents.length < 1) return false;
  const groups = parents.map((parent) => {
    const link = parent.querySelector('[data-nav-trigger]');
    const panel = parent.querySelector('[data-nav-panel]');
    if (!link || !panel || !panel.id || !link.id) throw new Error('site-nav: incomplete menu group');
    return { parent, link, panel };
  });

  // 2. Build replacements detached.
  const makeButton = (source, label) => {
    const button = doc.createElement('button');
    button.type = 'button';
    button.className = source.className;
    if (source.id) button.id = source.id;
    if (label) button.setAttribute('aria-label', label);
    button.setAttribute('aria-expanded', 'false');
    button.append(...[...source.childNodes].map((node) => node.cloneNode(true)));
    return button;
  };
  for (const group of groups) {
    group.button = makeButton(group.link);
    group.button.setAttribute('aria-controls', group.panel.id);
  }
  const mobile = makeButton(mobileLink, 'Open navigation');
  mobile.setAttribute('aria-controls', nav.id);
  const controller = new AbortController();
  const { signal } = controller;

  function setPanel(group, open) {
    group.button.setAttribute('aria-expanded', String(open));
    group.panel.hidden = !open;
  }
  function closeAllPanels(except = null) {
    for (const group of groups) {
      if (group !== except) setPanel(group, false);
    }
  }
  function setMobile(open, returnFocus = false) {
    nav.classList.toggle('open', open);
    mobile.setAttribute('aria-expanded', String(open));
    mobile.setAttribute('aria-label', open ? 'Close navigation' : 'Open navigation');
    if (!open) closeAllPanels();
    if (returnFocus) mobile.focus();
  }

  // 3. Apply. Any throw from here rolls every mutation back.
  const applied = [];
  try {
    for (const group of groups) {
      group.link.replaceWith(group.button);
      applied.push(() => group.button.replaceWith(group.link));
      group.panel.hidden = true;
      applied.push(() => {
        group.panel.hidden = false;
      });
    }
    mobileLink.replaceWith(mobile);
    applied.push(() => mobile.replaceWith(mobileLink));

    for (const group of groups) {
      group.button.addEventListener(
        'click',
        () => {
          const shouldOpen = group.panel.hidden;
          closeAllPanels(group);
          setPanel(group, shouldOpen);
        },
        { signal },
      );
    }
    mobile.addEventListener('click', () => setMobile(!nav.classList.contains('open')), { signal });
    // A chosen destination closes whatever was open.
    nav.addEventListener(
      'click',
      (event) => {
        if (event.target?.closest?.('a[href]')) {
          closeAllPanels();
          setMobile(false);
        }
      },
      { signal },
    );
    doc.addEventListener(
      'click',
      (event) => {
        if (!event.target?.closest?.('[data-nav-parent]')) closeAllPanels();
        if (nav.classList.contains('open') && !header.contains(event.target)) setMobile(false);
      },
      { signal },
    );
    // Escape closes the innermost thing first: any open dropdown panel, then the phone menu.
    doc.addEventListener(
      'keydown',
      (event) => {
        if (event.key !== 'Escape') return;
        const openGroup = groups.find((group) => !group.panel.hidden);
        if (openGroup) {
          setPanel(openGroup, false);
          openGroup.button.focus();
        } else if (nav.classList.contains('open')) {
          setMobile(false, true);
        }
      },
      { signal },
    );
    const desktop = win?.matchMedia?.('(min-width: 1000px)');
    desktop?.addEventListener?.(
      'change',
      () => {
        if (desktop.matches) setMobile(false);
      },
      { signal },
    );
    header.dataset.navReady = 'true';
    return true;
  } catch (error) {
    controller.abort();
    for (const undo of applied.reverse()) undo();
    nav.classList.remove('open');
    delete header.dataset.navReady;
    throw error;
  }
}

export function bootstrap(doc = document, win = typeof window !== 'undefined' ? window : globalThis) {
  let installed = false;
  try {
    installed = install(doc, win);
  } catch (error) {
    console.error('Site navigation enhancement unavailable; plain links remain.', error);
  }
  if (!installed && doc?.documentElement?.dataset) delete doc.documentElement.dataset.navJs;
  return installed;
}

if (typeof document !== 'undefined') {
  bootstrap();
}
