// /windows/ questions. The page ships one panel of native <details>. On wide
// screens this moves each answer beside a list of tabs, and moves it back on
// narrow ones, so the text exists once and the chosen question survives a resize.
const box = document.querySelector('.wn-faq-box');

if (box) {
  const wide = matchMedia('(min-width: 800px)');
  const tabList = box.querySelector('.wn-faq-tabs');
  const tabs = [...tabList.querySelectorAll('[role="tab"]')];
  const panelBox = box.querySelector('.wn-faq-panels');
  const panels = [...panelBox.querySelectorAll('[role="tabpanel"]')];
  const list = box.querySelector('.wn-faq-list');
  const items = [...list.querySelectorAll('details')];
  const answers = items.map((item) => item.querySelector('.wn-faq-a'));
  let current = Math.max(0, items.findIndex((item) => item.open));

  const select = (index) => {
    current = index;
    tabs.forEach((tab, i) => {
      tab.setAttribute('aria-selected', String(i === index));
      tab.tabIndex = i === index ? 0 : -1;
      panels[i].toggleAttribute('data-on', i === index);
    });
  };

  const layout = () => {
    const split = wide.matches;
    const hadFocus = box.contains(document.activeElement);
    answers.forEach((answer, i) => (split ? panels : items)[i].append(answer));
    tabList.hidden = panelBox.hidden = !split;
    list.hidden = split;
    box.toggleAttribute('data-split', split);
    if (split) select(current);
    else {
      items.forEach((item, i) => (item.open = i === current));
    }
    if (hadFocus) (split ? tabs[current] : items[current].querySelector('summary')).focus({ preventScroll: true });
  };

  tabs.forEach((tab, i) => {
    tab.addEventListener('click', () => select(i));
    tab.addEventListener('keydown', (event) => {
      const next = { ArrowDown: i + 1, ArrowRight: i + 1, ArrowUp: i - 1, ArrowLeft: i - 1, Home: 0, End: tabs.length - 1 }[event.key];
      if (next === undefined || event.altKey || event.ctrlKey || event.metaKey) return;
      event.preventDefault();
      select((next + tabs.length) % tabs.length);
      tabs[current].focus();
    });
  });
  items.forEach((item, i) => item.addEventListener('toggle', () => {
    if (item.open && !wide.matches) current = i;
  }));
  wide.addEventListener('change', layout);
  layout();
}
