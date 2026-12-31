// The /windows/ feature explorer (components/windows/FeatureSpotlight.astro).
// The page ships the examples as native disclosures. This script turns them into
// tabs with one example at a time. Only the visitor changes the example; its
// drawing then makes one short change, which CSS leaves out with reduced motion.
const LIST_KEYS = { ArrowDown: 1, ArrowRight: 1, ArrowUp: -1, ArrowLeft: -1 };
const CHIP_KEYS = { ArrowRight: 1, ArrowLeft: -1 };

function init(root) {
  const list = root.querySelector('[role="tablist"]');
  const tabs = [...list.children];
  const panels = [...root.querySelectorAll('.sp-panel')];
  const wide = matchMedia('(min-width: 1000px)');

  function show(index) {
    tabs.forEach((tab, i) => {
      tab.setAttribute('aria-selected', String(i === index));
      tab.tabIndex = i === index ? 0 : -1;
    });
    panels.forEach((panel, i) => panel.toggleAttribute('data-on', i === index));
  }

  function pick(index) {
    if (!panels[index].hasAttribute('data-on')) panels.forEach((panel, i) => panel.toggleAttribute('data-play', i === index));
    show(index);
  }

  tabs.forEach((tab, i) => {
    tab.addEventListener('click', () => pick(i));
    tab.addEventListener('keydown', (event) => {
      const keys = wide.matches ? LIST_KEYS : CHIP_KEYS;
      const next = { Home: 0, End: tabs.length - 1 }[event.key] ?? (event.key in keys ? (i + keys[event.key] + tabs.length) % tabs.length : -1);
      if (next < 0 || event.ctrlKey || event.altKey || event.metaKey) return;
      event.preventDefault();
      pick(next);
      tabs[next].focus();
    });
  });

  panels.forEach((panel, i) => {
    panel.setAttribute('role', 'tabpanel');
    panel.setAttribute('aria-labelledby', tabs[i].id);
    panel.tabIndex = 0;
    panel.closest('details').replaceWith(panel);
  });
  // The shared pill has no hooks for its words: in Live Preview they arrive one by one.
  root.querySelectorAll('.sp-pill p span').forEach((word, i) => {
    word.dataset.in = 'fade';
    word.style.setProperty('--d', (i * 0.09).toFixed(2));
  });
  const orient = () => list.setAttribute('aria-orientation', wide.matches ? 'vertical' : 'horizontal');
  wide.addEventListener('change', orient);
  orient();
  show(0);
  list.hidden = false;
  root.dataset.tabs = '';
}

for (const root of document.querySelectorAll('[data-windows-spot]')) {
  try {
    init(root);
  } catch (error) {
    console.error('The feature explorer stopped; the examples stay open to read.', error);
  }
}
