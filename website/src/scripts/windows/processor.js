// Lights up the processor on /windows/ (components/windows/ProcessorArt.astro)
// once, when it comes into view: the voice runs along the wave, the chip lights,
// the writing appears line by line, and the graphics card lights last. 2.5
// seconds, then it rests. The page ships the finished picture; this script dims
// it only while it is still off screen and motion is allowed. A hidden tab pauses
// it; scrolling away, reduced motion or an error leaves the finished picture.
const LENGTH = 2.5;

// 0 before `from`, 1 after `to`, easing out between.
function between(t, from, to) {
  const v = Math.min(1, Math.max(0, (t - from) / (to - from)));
  return 1 - (1 - v) ** 3;
}

function init(art) {
  const all = (selector) => [...art.querySelectorAll(selector)];
  // [element, its opacity at rest, when it starts, when it is done, how much of it shows before]
  const steps = [];
  const add = (elements, from, to, dim, gap = 0) => elements.forEach((el, i) => steps.push([el, Number(getComputedStyle(el).opacity), from + i * gap, to + i * gap, dim]));
  const waves = all('.wn-bars').map((group) => [...group.children]);
  add(all('.wn-bars-glow'), 0.2, 0.9, 0);
  add(all('.wn-strands'), 0.35, 0.9, 0.2);
  add(all('.wn-lit, .wn-lips-glow'), 0.9, 1.3, 0);
  add(all('.wn-lips-mark'), 0.9, 1.3, 0.3);
  all('.wn-write').forEach((lines) => add([...lines.children], 1.3, 1.6, 0.15, 0.09));
  add(all('.wn-word, .wn-caret'), 1.45, 1.7, 0, 0.08);
  add(all('.wn-gpu'), 2, LENGTH, 0.4);

  function draw(t) {
    for (const [el, full, from, to, dim] of steps) el.style.opacity = full * (dim + (1 - dim) * between(t, from, to));
    for (const bars of waves)
      bars.forEach((bar, i) => {
        const at = (i / bars.length) * 0.7;
        const on = between(t, at, at + 0.2);
        bar.style.opacity = 0.25 + 0.75 * on;
        bar.style.transform = `scaleY(${0.25 + 0.75 * on})`;
      });
  }
  // The finished picture the page ships.
  function rest() {
    for (const [el] of steps) el.style.opacity = '';
    for (const bar of waves.flat()) bar.style.opacity = bar.style.transform = '';
  }

  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  let state = 'new'; // then 'waiting' off screen, 'playing', 'done'
  let raf = 0;
  let last = 0;
  let elapsed = 0;

  function finish() {
    state = 'done';
    cancelAnimationFrame(raf);
    rest();
    watcher.disconnect();
    reduced.removeEventListener('change', update);
    document.removeEventListener('visibilitychange', update);
  }
  function tick(now) {
    raf = 0;
    if (last) elapsed += Math.min(now - last, 100) / 1000;
    last = now;
    if (elapsed >= LENGTH) return finish();
    try {
      draw(elapsed);
      raf = requestAnimationFrame(tick);
    } catch (error) {
      finish();
      console.error('Processor drawing stopped; the finished picture remains.', error);
    }
  }
  function update() {
    if (reduced.matches) return finish();
    cancelAnimationFrame(raf);
    last = 0;
    if (state === 'playing' && !document.hidden) raf = requestAnimationFrame(tick);
  }
  const watcher = new IntersectionObserver(
    (entries) => {
      const { isIntersecting, intersectionRatio } = entries.at(-1);
      // On screen as the page opens, or scrolled away while it plays.
      if (state === 'new' ? isIntersecting : state === 'playing' && !isIntersecting) return finish();
      if (state === 'new') {
        state = 'waiting';
        draw(0);
      } else if (state === 'waiting' && intersectionRatio >= 0.35) {
        state = 'playing';
        update();
      }
    },
    { threshold: [0, 0.35] },
  );
  if (reduced.matches) return;
  reduced.addEventListener('change', update);
  document.addEventListener('visibilitychange', update);
  watcher.observe(art);
}

for (const art of document.querySelectorAll('[data-processor-art]')) init(art);
