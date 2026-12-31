// Plays the clipboard story of /windows/ (components/windows/ClipboardStory.astro)
// once: a dictation lands in a chat and the copied link returns to the clipboard.
// Then it stops and the visitor pastes the link. One pure frame function of story
// time. The page ships the finished picture; this script plays only when motion is
// allowed, and waits while the figure is off screen, the tab is hidden, or the
// visitor pauses it.
const PRESS = 0.8;
const RELEASE = 3.8; // the keys come up
const LANDS = 4.5; // the finished message is in the chat
const BACK = 5.5; // the link returns to the clipboard
const REST = 6.1; // the story waits for the visitor
const END = 6.8; // the link is pasted

// 0 before `from`, 1 after `to`, easing out.
function between(t, from, to) {
  const v = Math.min(1, Math.max(0, (t - from) / (to - from)));
  return 1 - (1 - v) ** 3;
}

// Syllables about six a second, with a breath after the first sentence.
function voice(t) {
  const at = t - PRESS - 0.2;
  if (at < 0 || t > RELEASE) return 0;
  const phrase = at % 1.5;
  const envelope = Math.min(phrase * 6, 1) * Math.min(Math.max(0, 1.4 - phrase) * 6, 1);
  return (0.6 + 0.4 * Math.sin(phrase * 33)) * envelope;
}

export function storyFrame(t) {
  return {
    talking: t >= PRESS && t < RELEASE,
    pill: between(t, PRESS, PRESS + 0.3) * (1 - between(t, RELEASE, RELEASE + 0.18)),
    polish: between(t, RELEASE + 0.12, RELEASE + 0.32) * (1 - between(t, LANDS, LANDS + 0.2)),
    said: (t - PRESS - 0.2) / 0.24,
    seconds: Math.max(0, Math.floor(Math.min(t, RELEASE) - PRESS)),
    draft: between(t, LANDS, LANDS + 0.3),
    glow: t < LANDS ? 0 : 1 - between(t, LANDS + 0.2, REST),
    away: between(t, LANDS - 0.2, LANDS + 0.15) * (1 - between(t, BACK, BACK + 0.45)),
    saved: between(t, BACK + 0.2, BACK + 0.5),
    pasteKeys: between(t, BACK + 0.25, BACK + 0.5),
    pasting: t > REST && t < REST + 0.45,
    flight: Math.min(1, Math.max(0, (t - REST - 0.05) / 0.4)),
    caret: t < LANDS ? 'draft' : t < REST + 0.45 ? 'line' : 'none',
  };
}

// This runs on every frame, so a button's text is written only when it changes.
function say(button, text) {
  if (button.textContent === text) return false;
  button.textContent = text;
  return true;
}

function init(root) {
  const find = (selector) => root.querySelector(selector);
  const art = find('.wn-clip-art');
  const pill = find('.wn-pill');
  const clock = find('.wn-clock');
  const words = [...root.querySelectorAll('.wn-pill p span')];
  const meter = [...root.querySelectorAll('.wn-meter i')];
  const polish = find('.wn-polishing');
  const wheel = find('.wn-wheel');
  const talkKeys = find('.wn-clip-talk-keys');
  const pasteKeys = find('.wn-clip-paste-keys');
  const draft = find('.wn-clip-draft span');
  const line = find('.wn-clip-line span');
  const slip = find('.wn-clip-slip');
  const copied = find('.wn-clip-paper strong');
  const [before, after] = root.querySelectorAll('.wn-clip-label em');
  const path = find('.wn-clip-path');
  const ghost = find('.wn-clip-ghost');
  const action = find('[data-clip-action]');
  const toggle = find('[data-clip-toggle]');
  const moved = [pill, polish, wheel, talkKeys, pasteKeys, draft, line, slip, before, after, path, ghost];
  const shipped = { clock: clock.textContent, levels: meter.map((bar) => bar.style.getPropertyValue('--level')) };
  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  let visible = false;
  let asked = false; // the visitor pressed the button, so any part on screen is enough
  let paused = false;
  let failed = false;
  let pasted = false;
  let raf = 0;
  let last = 0;
  let elapsed = 0;

  // The copied link travels from the slip of paper to its line in the chat.
  function fly(progress) {
    ghost.style.opacity = progress > 0 && progress < 1 ? 1 : 0;
    if (progress <= 0 || progress >= 1) return;
    const [box, from, to] = [art, copied, line].map((el) => el.getBoundingClientRect());
    // Down to the height of its line first, then along it, so it never covers the message.
    const x = from.left + (to.left - from.left) * between(progress, 0, 1) - box.left;
    const y = from.top + (to.top - from.top) * between(progress, 0, 0.4) - box.top;
    ghost.style.transform = `translate(${x}px, ${y}px)`;
  }

  function draw(t) {
    const f = storyFrame(t);
    root.dataset.live = '';
    root.dataset.caret = f.caret;
    talkKeys.toggleAttribute('data-pressed', f.talking);
    talkKeys.style.opacity = 1 - f.pasteKeys;
    pasteKeys.toggleAttribute('data-pressed', f.pasting);
    pasteKeys.style.opacity = f.pasteKeys;
    pill.style.opacity = f.pill;
    pill.style.transform = `scale(${0.92 + 0.08 * f.pill})`;
    polish.style.opacity = f.polish;
    polish.style.transform = `scale(${0.92 + 0.08 * f.polish})`;
    wheel.style.transform = `rotate(${Math.floor(t * 12) * 30}deg)`;
    clock.textContent = `0:0${f.seconds}`;
    words.forEach((word, i) => (word.hidden = i > f.said));
    meter.forEach((bar, i) => bar.style.setProperty('--level', 0.14 + 0.86 * voice(t - (meter.length - 1 - i) * 0.04)));
    draft.style.opacity = f.draft;
    draft.style.transform = `translateY(${8 * (1 - f.draft)}px)`;
    draft.style.setProperty('--glow', f.glow);
    slip.style.opacity = 1 - f.away;
    slip.style.transform = `translate(${20 * f.away}px, ${-34 * f.away}px) rotate(${6 * f.away}deg)`;
    before.style.opacity = 1 - f.saved;
    after.style.opacity = f.saved;
    after.style.setProperty('--pop', f.saved);
    path.style.opacity = 0.3 + 0.7 * f.saved;
    // The arrow points at the caret, then makes room for the link.
    const reach = path.getBoundingClientRect().left - line.getBoundingClientRect().left - 14;
    path.style.setProperty('--reach', `${Math.max(0, reach) * (1 - between(f.flight, 0.3, 1))}px`);
    line.style.opacity = f.flight >= 1 ? 1 : 0;
    fly(f.flight);
  }

  // The finished picture the page ships.
  function finish() {
    delete root.dataset.live;
    root.dataset.caret = 'none';
    for (const el of moved) {
      for (const name of ['opacity', 'transform', '--glow', '--pop', '--reach']) el.style.removeProperty(name);
      el.removeAttribute('data-pressed');
    }
    words.forEach((word) => (word.hidden = false));
    clock.textContent = shipped.clock;
    meter.forEach((bar, i) => bar.style.setProperty('--level', shipped.levels[i]));
  }

  const still = () => failed || reduced.matches;
  const goal = () => (pasted ? END : REST);
  const running = () => !still() && visible && !paused && !document.hidden && elapsed < goal();

  function tick(now) {
    raf = 0;
    if (!running()) return;
    if (last) elapsed = Math.min(goal(), elapsed + Math.min(now - last, 100) / 1000);
    last = now;
    show();
  }

  function show() {
    try {
      if (!still()) draw(elapsed);
    } catch (error) {
      // A drawing error leaves the finished picture, never a half-drawn one.
      failed = true;
      console.error('Clipboard story stopped; the finished picture remains.', error);
    }
    update();
  }

  function update() {
    if (still()) finish();
    if (running()) {
      if (!raf) raf = requestAnimationFrame(tick);
    } else {
      cancelAnimationFrame(raf);
      raf = 0;
      last = 0;
    }
    const waiting = !still() && elapsed >= REST;
    const playing = !still() && !waiting;
    const held = document.activeElement;
    action.hidden = !waiting;
    say(action, elapsed >= END ? 'Replay' : 'Paste the link');
    action.toggleAttribute('data-done', elapsed >= END);
    toggle.hidden = still();
    toggle.toggleAttribute('data-idle', !playing); // keeps its room, so nothing moves
    if (say(toggle, paused ? 'Play' : 'Pause')) toggle.setAttribute('aria-label', `${toggle.textContent} the demonstration`);
    // A keyboard visitor keeps their place when one control replaces the other.
    if (held === toggle && waiting) action.focus({ preventScroll: true });
    if (held === action && playing) toggle.focus({ preventScroll: true });
  }

  action.addEventListener('click', () => {
    asked = visible = true;
    if (pasted && elapsed < END) return;
    if (pasted) elapsed = 0;
    pasted = !pasted;
    paused = false;
    update();
  });
  toggle.addEventListener('click', () => {
    paused = !paused;
    if (!paused) asked = visible = true;
    update();
  });
  reduced.addEventListener('change', () => {
    elapsed = 0;
    pasted = false;
    show();
  });
  document.addEventListener('visibilitychange', update);
  new IntersectionObserver(
    (entries) => {
      const { isIntersecting, intersectionRatio } = entries.at(-1);
      visible = isIntersecting && (asked || intersectionRatio >= 0.4);
      update();
    },
    { threshold: [0, 0.4] },
  ).observe(art);
  show();
}

for (const root of document.querySelectorAll('[data-clip-story]')) {
  try {
    init(root);
  } catch (error) {
    console.error('Clipboard story stopped; the finished picture remains.', error);
  }
}
