// Plays the /windows/ hero scene (components/WindowsDemo.astro) on a loop: one
// dictation starts on a Mac, a rainbow line crosses the screen, and the same
// dictation ends on Windows 11. One pure frame function of scene time. The page
// ships the finished frame; this script plays the scene only when motion is
// allowed, and stops while the figure is off screen, the tab is hidden, or the
// visitor pauses it or moves the line.
const LOOP = 13.6;
const RELEASE = 5.2; // the keys come up
const LANDS = 6; // the finished email appears
const FINISHED = 10; // a moment with the line at rest in the middle
const RAINBOW = ['#ff2a40', '#ff8c00', '#ffd700', '#adff2f', '#00fa9a', '#00ffff', '#1e90ff', '#4169e1', '#8a2be2'];

// 0 before `from`, 1 after `to`, smoothstep between.
function between(t, from, to) {
  const v = Math.min(1, Math.max(0, (t - from) / (to - from)));
  return v * v * (3 - 2 * v);
}

// Syllables about six a second, with a breath between phrases.
function voice(t) {
  if (t < 0.8 || t > RELEASE) return 0;
  const phrase = (t - 0.8) % 2.3;
  if (phrase > 2) return 0;
  const envelope = Math.min(phrase * 5, 1) * Math.min((2 - phrase) * 4, 1);
  return Math.max(0, (0.6 + 0.4 * Math.sin(phrase * 33)) * envelope);
}

function spectrum(i, count) {
  const at = (i / (count - 1)) * (RAINBOW.length - 1);
  const low = Math.floor(at);
  const high = Math.min(low + 1, RAINBOW.length - 1);
  return `color-mix(in srgb, ${RAINBOW[high]} ${Math.round((at - low) * 100)}%, ${RAINBOW[low]})`;
}

export function sceneFrame(t) {
  const seam = 100 - 100 * between(t, 1.9, 4.1) + 50 * between(t, 7.9, 9.1) + 50 * between(t, 12.5, 13.4);
  const moving = between(t, 1.7, 2.1) * (1 - between(t, 3.9, 4.3)) + 0.45 * between(t, 7.8, 8.1) * (1 - between(t, 8.8, 9.2)) + 0.45 * between(t, 12.4, 12.7);
  return {
    seam,
    moving,
    pressed: t >= 0.45 && t < RELEASE,
    well: between(t, 0.55, 0.85) * (1 - between(t, RELEASE, RELEASE + 0.18)),
    polish: between(t, RELEASE + 0.1, RELEASE + 0.28) * (1 - between(t, LANDS, LANDS + 0.25)),
    said: between(t, 0.9, 1) ? (t - 0.9) / 0.225 : 0,
    seconds: Math.max(0, Math.floor(Math.min(t, RELEASE) - 0.55)),
    landed: t >= LANDS && t < 12.5,
    step: t < RELEASE || t >= 12.5 ? 0 : t < LANDS ? 1 : 2,
  };
}

function init(root) {
  const scene = root.querySelector('.ews-scene');
  const well = root.querySelector('.ews-well');
  const polish = root.querySelector('.ews-polish');
  const wheel = root.querySelector('.ews-wheel');
  const clock = root.querySelector('.ews-clock');
  const words = [...root.querySelectorAll('.ews-well p span')];
  const meter = [...root.querySelectorAll('.ews-meter i')];
  const beam = [...root.querySelectorAll('.ews-seam i')];
  const line = root.querySelector('.ews-seam');
  const glow = root.querySelector('.ews-glow');
  const range = root.querySelector('[data-windows-demo-range]');
  const toggle = root.querySelector('[data-windows-demo-toggle]');
  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  let visible = false;
  let paused = false;
  let failed = false;
  let raf = 0;
  let last = 0;
  let elapsed = 0;

  meter.forEach((bar, i) => (bar.style.background = spectrum(i, meter.length)));
  beam.forEach((bar, i) => (bar.style.background = spectrum(i, beam.length)));

  function placeSeam(value) {
    scene.style.setProperty('--seam', `${value}%`);
    // At either end one computer fills the screen, so the line leaves with it.
    line.style.opacity = Math.min(1, value / 3, (100 - value) / 3);
    range.classList.toggle('is-away', value < 4 || value > 96);
  }

  function draw(t) {
    const f = sceneFrame(t);
    placeSeam(f.seam);
    range.value = String(Math.round(f.seam));
    root.toggleAttribute('data-pressed', f.pressed);
    root.toggleAttribute('data-caret', Math.floor(t * 2) % 2 === 0);
    root.dataset.phase = f.landed ? 'landed' : 'talking';
    root.dataset.step = String(f.step);
    well.style.opacity = f.well;
    well.style.transform = `translateX(-50%) scale(${0.9 + 0.1 * f.well})`;
    polish.style.opacity = f.polish;
    polish.style.transform = `translateX(-50%) scale(${0.9 + 0.1 * f.polish})`;
    wheel.style.transform = `rotate(${Math.floor(t * 12) * 30}deg)`;
    clock.textContent = `0:${String(f.seconds).padStart(2, '0')}`;
    words.forEach((word, i) => word.toggleAttribute('data-said', i < f.said));
    meter.forEach((bar, i) => {
      const level = voice(t - (meter.length - 1 - i) * 0.045);
      bar.style.transform = `scaleY(${0.14 + 0.86 * level})`;
    });
    const level = 0.35 + 0.65 * voice(t);
    beam.forEach((bar, i) => {
      const wave = 0.5 + 0.5 * Math.sin(i * 1.9 + t * 13) * Math.cos(i * 0.7 - t * 8);
      bar.style.opacity = f.moving;
      bar.style.transform = `scaleX(${0.06 + 0.94 * f.moving * level * wave})`;
    });
    glow.style.opacity = 0.16 + 0.7 * f.moving;
  }

  const running = () => !failed && visible && !paused && !reduced.matches && !document.hidden;
  function tick(now) {
    raf = 0;
    if (!running()) return;
    if (last) elapsed = (elapsed + Math.min(now - last, 100) / 1000) % LOOP;
    last = now;
    try {
      draw(elapsed);
      raf = requestAnimationFrame(tick);
    } catch (error) {
      // A drawing error leaves the finished frame, never a half-drawn one.
      failed = true;
      rest();
      toggle.hidden = true;
      console.error('Windows demo stopped; the finished frame remains.', error);
    }
  }

  // The finished frame the page ships, with the line in the middle.
  function rest() {
    elapsed = FINISHED;
    placeSeam(50);
    range.value = '50';
    root.removeAttribute('data-pressed');
    root.removeAttribute('data-caret');
    root.dataset.phase = 'landed';
    root.dataset.step = '2';
    well.style.opacity = 0;
    polish.style.opacity = 0;
    glow.style.opacity = '';
    beam.forEach((bar) => (bar.style.opacity = 0));
  }

  function update() {
    if (running()) {
      if (!raf) {
        last = 0;
        raf = requestAnimationFrame(tick);
      }
    } else {
      if (raf) cancelAnimationFrame(raf);
      raf = 0;
      if (reduced.matches) rest();
    }
    toggle.hidden = reduced.matches || failed;
    toggle.textContent = paused ? 'Play' : 'Pause';
    toggle.setAttribute('aria-label', paused ? 'Play the demonstration' : 'Pause the demonstration');
  }

  // Moving the line stops the scene on the finished email, so both computers
  // show the same words wherever the line stands.
  range.addEventListener('input', () => {
    const value = Number(range.value);
    paused = true;
    update();
    rest();
    range.value = String(value);
    range.setAttribute('aria-valuetext', `${value}% Mac, ${100 - value}% Windows`);
    placeSeam(value);
  });
  // A keyboard visitor who reaches the handle gets a still scene to move it in.
  range.addEventListener('focus', () => {
    if (!range.matches(':focus-visible')) return;
    paused = true;
    update();
  });
  range.hidden = false;
  toggle.addEventListener('click', () => {
    paused = !paused;
    update();
  });
  reduced.addEventListener('change', update);
  document.addEventListener('visibilitychange', update);
  new IntersectionObserver((entries) => {
    visible = entries.some((e) => e.isIntersecting);
    update();
  }).observe(scene);
  update();
}

for (const root of document.querySelectorAll('[data-windows-demo]')) {
  try {
    init(root);
  } catch (error) {
    console.error('Windows demo stopped; the finished frame remains.', error);
  }
}
