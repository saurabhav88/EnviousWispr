// Plays each round's scenes once when they come into view. Reduced motion keeps the finished picture.
const still = matchMedia('(prefers-reduced-motion: reduce)');
const scenes = [...document.querySelectorAll('.sc[data-steps]')].map((root) => {
  const parts = [...root.querySelectorAll('[data-at]')];
  const times = root.dataset.steps.split(',').map(Number);
  const names = root.querySelectorAll('[data-ai-name]');
  const note = root.querySelector('[data-ai-note]');
  const ais = [...root.querySelectorAll('[data-ai]')];
  const tones = [...root.querySelectorAll('[data-set-tone]')];
  const order = (root.dataset.order ?? '0,0,2,1').split(','); // which tone button each step shows
  let timers = [];

  function show(step) {
    root.dataset.step = step;
    parts.forEach((p) => p.classList.toggle('is-on', step >= Number(p.dataset.at) && step < Number(p.dataset.until ?? 99)));
    if (tones.length && step > 0) tone(tones[order[step]].dataset.setTone);
  }
  function tone(name) {
    root.dataset.tone = name;
    root.querySelector('[data-tone-name]').textContent = name;
    tones.forEach((b) => b.setAttribute('aria-pressed', String(b.dataset.setTone === name)));
  }
  function stop() {
    timers.forEach(clearTimeout);
    timers = [];
  }
  function play() {
    if (still.matches) return;
    stop();
    root.classList.remove('is-live');
    void root.offsetWidth;
    root.classList.add('is-live');
    show(0);
    times.slice(1).forEach((t, i) => timers.push(setTimeout(() => show(i + 1), t)));
  }
  function finish() {
    stop();
    show(times.length - 1);
  }
  ais.forEach((b) => b.addEventListener('click', () => {
    finish();
    ais.forEach((x) => x.setAttribute('aria-pressed', String(x === b)));
    names.forEach((n) => (n.textContent = b.dataset.ai));
    note.textContent = b.dataset.note;
  }));
  tones.forEach((b) => b.addEventListener('click', () => { finish(); tone(b.dataset.setTone); }));
  if (!still.matches) { root.classList.add('is-live'); show(0); }
  return { root, play, finish };
});

if (!still.matches) {
  const seen = new IntersectionObserver((entries) => entries.forEach((e) => {
    if (!e.isIntersecting) return;
    seen.unobserve(e.target);
    scenes.find((s) => s.root === e.target).play();
  }), { threshold: 0.5 });
  scenes.forEach((s) => seen.observe(s.root));
}
// The stylesheet hides Replay while Reduce motion is on, so it can come back without a reload.
document.querySelectorAll('[data-replay]').forEach((b) => {
  const mine = scenes.filter((s) => b.closest('.vs-round').contains(s.root));
  b.hidden = !mine.length;
  b.addEventListener('click', () => mine.forEach((s) => s.play()));
});
still.addEventListener('change', () => still.matches && scenes.forEach((s) => s.finish()));
