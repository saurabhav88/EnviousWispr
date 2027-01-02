import { scrollTour } from './scroll-tour.js';

export function init(root, motion, scope) {
  const stage = root.querySelector('.voicespace');
  const bed = root.querySelector('.keybed');
  const caps = [...bed.querySelectorAll('.cap')];
  const keys = caps.map(cap => [...cap.querySelectorAll('.app-face')]);
  const rows = keys[0].length;
  const button = root.querySelector('.apps-motion');
  const nextButton = root.querySelector('.apps-next');
  const output = bed.querySelector('.output');
  const name = bed.querySelector('.dest');
  const sample = bed.querySelector('.example');
  let current = 0;
  let paused = false;
  const previous = new Array(caps.length);

  function highlight(index) {
    if (index === current) return;
    caps[current % caps.length].classList.remove('is-current');
    current = index;
    const key = index % caps.length;
    caps[key].classList.add('is-current');
    const face = keys[key][Math.floor(index / caps.length)];
    name.textContent = face.dataset.name;
    sample.textContent = face.dataset.sample;
  }

  // Only the incoming and outgoing marks move. A stationary key does no
  // work, even while the next row is turning over.
  function flip(key, position) {
    const faces = keys[key];
    const prior = previous[key];
    if (prior === position) return;
    if (prior != null) {
      for (let i = Math.floor(prior); i <= Math.ceil(prior); i++) {
        if (Math.abs(i - position) >= 1) faces[i].classList.add('is-away');
      }
    } else {
      faces[0].classList.toggle('is-away', position >= 1);
    }
    previous[key] = position;
    for (let i = Math.floor(position); i <= Math.ceil(position); i++) {
      const face = faces[i];
      const d = i - position;
      face.classList.remove('is-away');
      face.style.transform = `translate3d(0,${d * 52}%,0) rotateX(${-72 * d}deg)`;
      face.style.opacity = String(1 - d * d);
    }
  }

  function render(progress) {
    if (paused || !nextButton.hidden) return;
    const position = progress * (rows - 1);
    const row = Math.floor(position);
    const columns = innerWidth <= 660 ? 5 : 9;
    const fraction = position - row;
    for (let i = 0; i < keys.length; i++) {
      const delay = (i % columns) / columns * .24 + Math.floor(i / columns) * .032;
      const t = Math.min(1, Math.max(0, (fraction - .035 - delay) / .62));
      flip(i, row + t * t * (3 - 2 * t));
    }
    // Change the readout once, at the dim point between the two sets.
    const next = Math.round(position);
    const opacity = .22 + .78 * Math.min(1, Math.abs(fraction - .5) * 7);
    name.style.opacity = sample.style.opacity = String(opacity);
    highlight(next * caps.length + (next * 7) % caps.length);
  }

  function showManual(index) {
    const row = Math.floor(index / caps.length);
    for (let i = 0; i < keys.length; i++) flip(i, row);
    name.style.opacity = sample.style.opacity = '1';
    highlight(index);
  }

  function syncControls(reduced) {
    button.hidden = reduced || motion.paused || root.hasAttribute('data-toured');
    const manual = paused || button.hidden;
    nextButton.hidden = !manual;
    output.setAttribute('aria-live', manual ? 'polite' : 'off');
    bed.classList.toggle('manual', manual);
    button.setAttribute('aria-label', (paused ? 'Play' : 'Pause') + ' app examples');
    if (manual) showManual(current);
  }

  const sync = () => syncControls(motion.reduced.matches);
  const { wake } = scrollTour(root, stage, scope, rows - 1, render);
  document.addEventListener('home:motion', sync, { signal: scope.signal });
  root.addEventListener('tourend', sync, { signal: scope.signal });
  sync();
  button.addEventListener('click', () => {
    paused = !paused;
    syncControls(motion.reduced.matches);
    if (!paused) wake();
  }, { signal: scope.signal });
  nextButton.addEventListener('click', () => showManual((current + 1) % (rows * caps.length)), { signal: scope.signal });
}
