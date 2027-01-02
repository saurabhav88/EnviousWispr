const clamp = (v) => Math.max(0, Math.min(1, v));
function ease(v, lo, hi) {
  const t = clamp((v - lo) / (hi - lo));
  return t * t * (3 - 2 * t);
}

// The waves and the brand mark stay centered throughout all five steps.
function soundscape(canvas) {
  const ctx = canvas.getContext('2d');
  const tau = Math.PI * 2;
  const peak = (x, center, spread) => Math.exp(-(((x - center) / spread) ** 2));
  let width, height, gradient;
  function resize() {
    width = canvas.clientWidth;
    height = canvas.clientHeight;
    const ratio = Math.min(2, devicePixelRatio);
    canvas.width = width * ratio;
    canvas.height = height * ratio;
    ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
    gradient = ctx.createLinearGradient(0, 0, width, 0);
    const dark = document.documentElement.dataset.theme === 'dark';
    const colors = dark
      ? ['#8963fb', '#a281ff', '#ff84ba', '#ffa990', '#d291ff', '#9475ff', '#6bc5ff', '#9974ff', '#b467ff']
      : ['#8243e8', '#7445fa', '#e15ea6', '#ec7d67', '#ae47ee', '#8952ff', '#278bec', '#5654e7', '#914bee'];
    colors.forEach((color, i) => gradient.addColorStop(i / (colors.length - 1), color));
  }

  function draw(t) {
    ctx.clearRect(0, 0, width, height);
    const mobile = width <= 740;
    const rows = mobile ? 20 : 33;
    const cols = Math.round(width / (mobile ? 3.5 : 4.4));
    const travel = t * .10;

    ctx.fillStyle = gradient;
    for (let i = 0; i < rows; i++) {
      const z = i / (rows - 1);
      const energy = .54 + .46 * Math.sin(Math.PI * z);
      const base = .5 + (z - .5) * .36;
      const phase = z * 4.3 + t * 1.6;
      const left = .24 + .044 * Math.sin(t * 2 + z * 3);
      const midLeft = .36 - .028 * Math.cos(t * 2.7 + z * 4);
      const right = .73 - .024 * Math.cos(t * 2.4 + z * 4);
      const midRight = .63 + .022 * Math.sin(t * 3 + z * 3);
      ctx.beginPath();
      for (let j = 0; j <= cols; j++) {
        const u = j / cols;
        const edge = ease(Math.min(u, 1 - u), 0, .16);
        const amp = energy * (
          .24 * peak(u, left, .081) + .17 * peak(u, midLeft, .057) +
          .26 * peak(u, right, .067) + .15 * peak(u, midRight, .06)
        );
        const wave = .53 * Math.sin(tau * (u * 3.2 + travel) + phase) +
          .31 * Math.sin(tau * (u * 5.7 - travel) + phase * .65) +
          .16 * Math.cos(tau * (u * 8.4 + travel) - phase);
        const y = base + amp * wave + .027 * Math.sin(u * tau * 2.9 + phase * .7);
        const radius = (mobile ? .98 : 1.24) * edge * (.43 + .62 * z + amp);
        if (radius < .18) continue;
        ctx.moveTo(u * width + radius, y * height);
        ctx.arc(u * width, y * height, radius, 0, tau);
      }
      ctx.globalAlpha = .23 + .61 * z;
      ctx.fill();
    }
    ctx.globalAlpha = 1;
  }
  return { resize, draw };
}

export function init(root, motion, scope) {
  const { signal } = scope;
  const stage = root.querySelector('.voice-stage');
  const scene = root.querySelector('.voice-scene');
  const field = soundscape(scene.querySelector('canvas'));
  const bars = [...scene.querySelectorAll('.header-lips rect')];
  const steps = root.querySelector('#hood-steps');
  const buttons = [...steps.querySelectorAll('button')];
  const panels = [...root.querySelectorAll('.voice-panel')];
  const cards = panels.map((panel) => [...panel.querySelectorAll('.voice-card')]);
  // Each column turns over separately. The source line follows the middle pair.
  const slots = cards[0].map((_, col) => ({
    items: cards.map((row) => row[col]), rank: col, shown: -1, offset: 0, delay: 0,
  }));
  slots.push({
    items: panels.map((panel) => panel.querySelector('.voice-source')),
    rank: (slots.length - 1) / 2, shown: -1, offset: 0, delay: 0,
  });
  const short = matchMedia('(max-height: 550px)');
  let current = -1;
  let last = -1;
  let dirty = true;
  let lift, distance;

  function measure() {
    const nav = document.querySelector('.chrome-header')?.offsetHeight || 0;
    lift = Math.min(nav, innerHeight - stage.offsetHeight);
    stage.style.top = lift + 'px';
    distance = Math.max(1, root.offsetHeight - stage.offsetHeight);
    field.resize();
    last = -1;
    dirty = false;
  }

  function hideFace(slot) {
    const face = slot.items[slot.shown];
    if (!face) return;
    face.removeAttribute('data-show');
    face.removeAttribute('style');
  }

  // A short fade through the center of each card leaves its frame in place.
  // Offset 0 is readable. At either invisible edge (±1), swap the contents
  // and wrap to the opposite edge while preserving fractional frame time.
  // Reversing or skipping a step starts at the actual position of each face.
  function turn(slot, delta) {
    if (slot.shown === current && !slot.offset) return false;
    const elapsed = Math.max(0, delta - slot.delay);
    slot.delay = Math.max(0, slot.delay - delta);
    const target = 2 * Math.sign(slot.shown - current);
    const change = target - slot.offset;
    slot.offset += Math.sign(change) * Math.min(Math.abs(change), elapsed / 155);
    if (slot.shown < 0 || Math.abs(slot.offset) >= 1) {
      hideFace(slot);
      slot.offset = slot.shown < 0 ? 0 : slot.offset - target;
      slot.shown = current;
      slot.items[current]?.setAttribute('data-show', '');
    }
    const face = slot.items[slot.shown];
    if (face) {
      const amount = ease(Math.abs(slot.offset), .14, 1);
      face.style.setProperty('--ink-opacity', 1 - amount);
      face.style.setProperty('--ink-shift', Math.sign(slot.offset) * amount * 12 + 'px');
      face.style.transform = amount ? `scale(${1 - .018 * amount})` : 'none';
    }
    return slot.shown !== current || slot.offset !== 0;
  }

  // Use Logo's bar spacing and amplitude, but roll three times over the
  // whole section. Ease out of the unmodified mark and back into it.
  function poseLips(progress) {
    const depth = .24 * ease(progress, .01, .12) * (1 - ease(progress, .88, .98));
    const phase = progress * 3 * Math.PI * 2;
    bars.forEach((bar, i) => {
      bar.style.transform = depth ? `scaleY(${1 + depth * Math.sin(phase + i * .7)})` : '';
    });
  }

  function tick(delta) {
    if (!root.hasAttribute('data-story')) return false;
    if (dirty) measure();
    const progress = clamp((lift - root.getBoundingClientRect().top) / distance);
    const position = progress * buttons.length;
    const index = Math.min(buttons.length - 1, Math.floor(position));
    if (progress !== last) {
      last = progress;
      field.draw(position);
      poseLips(progress);
      steps.style.setProperty('--completion', progress);
    }
    if (index !== current) {
      const forward = index > current;
      current = index;
      for (const slot of slots) {
        const order = forward ? slot.rank : cards[0].length - 1 - slot.rank;
        slot.delay = slot.offset ? 0 : order * 60;
      }
      buttons.forEach((button, i) => {
        if (i === index) button.setAttribute('aria-current', 'step');
        else button.removeAttribute('aria-current');
        button.classList.toggle('past', i < index);
      });
    }
    let moving = false;
    for (const slot of slots) {
      if (turn(slot, delta)) moving = true;
    }
    return moving;
  }

  // Watch the whole stage so a jump to the cards works even when the wave is offscreen.
  const clock = scope.timeline(stage, tick);
  const wake = () => clock.wake({ allowFocused: true });
  // Keyboard focus can interrupt the shared clock. Finish an in-flight swap
  // without advancing the wave or moving focus to a different control.
  stage.addEventListener('focusin', wake, { signal });
  function layout() {
    dirty = true;
    if (root.hasAttribute('data-story')) wake();
    else {
      field.resize();
      field.draw(0);
    }
  }
  function syncMotion() {
    const animate = !motion.reduced.matches && !motion.paused && !short.matches;
    root.toggleAttribute('data-story', animate);
    for (const button of buttons) button.disabled = !animate;
    if (!animate) {
      current = -1;
      for (const slot of slots) {
        hideFace(slot);
        slot.shown = -1;
        slot.offset = 0;
      }
      poseLips(0);
    }
    layout();
  }

  buttons.forEach((button, i) => button.addEventListener('click', () => {
    if (dirty) measure();
    // Match each button's position on the track, including both resting poses.
    const fraction = i / (buttons.length - 1);
    const top = scrollY + root.getBoundingClientRect().top - lift + distance * fraction;
    window.scrollTo({ top, behavior: 'smooth' });
  }, { signal }));

  const resize = new ResizeObserver(layout);
  resize.observe(scene);
  const theme = new MutationObserver(layout);
  theme.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] });
  scope.defer(() => {
    resize.disconnect();
    theme.disconnect();
    root.removeAttribute('data-story');
  });
  window.addEventListener('scroll', wake, { passive: true, signal });
  window.addEventListener('resize', layout, { passive: true, signal });
  short.addEventListener('change', syncMotion, { signal });
  document.addEventListener('home:motion', syncMotion, { signal });
  document.fonts.ready.then(() => { if (!signal.aborted) layout(); });
  syncMotion();
}
