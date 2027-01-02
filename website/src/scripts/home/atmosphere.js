import { createMist } from './valley-mist.js';

export function initAtmosphere(canvas, motion) {
  if (!(canvas instanceof HTMLCanvasElement)) return;
  const ctx = canvas.getContext('2d');
  if (!ctx) return;

  // Deterministic PRNG so the starfield and mountain fog wisps stay serene and reproducible.
  function createRng(seed) {
    let s = seed >>> 0;
    return () => {
      s = (s * 1664525 + 1013904223) >>> 0;
      return s / 4294967296;
    };
  }

  // Approximate alpine mountain ridge line in twilight-landscape.png / dawn-landscape.png
  // (0 = top of hero stage, 1 = bottom). Keeps stars cleanly above the mountain silhouettes.
  function ridgeHeight(u) {
    const leftPeak = 0.14 * Math.exp(-Math.pow((u - 0.17) / 0.09, 2));
    const midPeaks = 0.08 * Math.exp(-Math.pow((u - 0.34) / 0.12, 2));
    const rightSlope = 0.09 * Math.exp(-Math.pow((u - 0.86) / 0.13, 2));
    const leftPines = u < 0.07 ? (0.07 - u) * 2.1 : 0;
    const rightPines = u > 0.93 ? (u - 0.93) * 2.1 : 0;
    return 0.72 - leftPeak - midPeaks - rightSlope - leftPines - rightPines;
  }

  // Two short phrases, one side of the sky at a time. The stars stay
  // fixed. Only the light moves, leaving a soft afterglow between beats.
  const phrases = [
    { start: .78, beats: [0, .62, 1.21], from: .035, to: .27, y: .39, rise: .21 },
    { start: 4.62, beats: [0, .53, 1.02, 1.64], from: .73, to: .97, y: .44, rise: .22 },
  ];

  const random = createRng(481516);
  const stars = Array.from({ length: 520 }, () => {
    const u = random();
    const v = .025 + random() * (ridgeHeight(u) - .08);
    const depth = random() ** 3;
    return { u, v, depth, phase: random() * Math.PI * 2, color: random() };
  });

  let width, height, landscape, mist;
  let rafId = 0;
  let inView = !('IntersectionObserver' in window);
  let simTime = 1.6;
  let lastStamp = 0;

  function isDarkTheme() {
    const attr = document.documentElement.dataset.theme;
    if (attr) return attr === 'dark';
    return matchMedia('(prefers-color-scheme: dark)').matches;
  }

  function resize() {
    const rect = canvas.getBoundingClientRect();
    if (!inView || !rect.width || !rect.height) return;
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    width = rect.width;
    height = rect.height;
    canvas.width = Math.round(width * dpr);
    canvas.height = Math.round(height * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    // Mirror object-fit:cover, including the phone crop and closing scene.
    const image = canvas.parentElement.querySelector('.hero-landscape-img');
    const box = image.getBoundingClientRect();
    const [x, y] = getComputedStyle(image).objectPosition.split(' ').map(parseFloat);
    const scale = Math.max(box.width / 2172, box.height / 724);
    landscape = {
      scale,
      left: box.left - rect.left + (box.width - 2172 * scale) * x / 100,
      top: box.top - rect.top + (box.height - 724 * scale) * y / 100,
    };
  }

  function glow(x, y, rx, ry, color, opacity) {
    ctx.save();
    ctx.translate(x, y);
    ctx.scale(rx, ry);
    const haze = ctx.createRadialGradient(0, 0, 0, 0, 0, 1);
    haze.addColorStop(0, color);
    haze.addColorStop(1, 'transparent');
    ctx.fillStyle = haze;
    ctx.globalAlpha = opacity;
    ctx.fillRect(-1, -1, 2, 2);
    ctx.restore();
  }

  function drawNightStars(t) {
    const compact = width < 760;
    ctx.save();
    ctx.globalCompositeOperation = 'lighter';
    const time = t % 8;
    const phrase = phrases.find(p => time >= p.start && time < p.start + 2.7);
    let strength = 0;
    let centerX = 0, centerY = 0;
    if (phrase) {
      const age = time - phrase.start;
      const progress = age / 2.7;
      const rhythm = phrase.beats.reduce((sum, beat) =>
        sum + Math.exp(-(((age - beat - .32) / .29) ** 2)), 0);
      strength = Math.sin(Math.PI * progress) * (.65 + .35 * rhythm);
      centerX = phrase.from + (phrase.to - phrase.from) * progress;
      centerY = phrase.y - phrase.rise * progress;
      // Keep the highlights out of the headline on narrower screens.
      if (compact) centerY = .49 - .095 * progress;
      const length = Math.min(width * .076, 120);
      ctx.save();
      ctx.translate(centerX * width, centerY * height);
      ctx.rotate(-Math.atan2((compact ? .095 : phrase.rise) * height, .24 * width));
      glow(0, 0, length, 4, '#c9bdff', .24 * strength);
      glow(0, 0, length, 21, '#947aff', .11 * strength);
      ctx.restore();
    }
    for (let i = 0; i < (compact ? 150 : 390); i++) {
      const { u, v, depth, phase, color } = stars[i];
      const x = u * width;
      const y = v * height;
      const quiet = Math.min(1, ((u - .5) / (compact ? .54 : .32)) ** 2 + ((v - .34) / .3) ** 2);
      const dx = u - centerX;
      const dy = v - centerY + dx * (compact ? .4 : .86);
      const distance = (dx / .088) ** 2 + (dy / .061) ** 2;
      const pulse = strength && distance < 4 ? strength * Math.exp(-distance) : 0;
      const radius = (.44 + depth * .93) * (1 + pulse * .65);
      const tint = color < .4 ? '#d2bcff' : color < .7 ? '#b6d5ff' : '#fff4ff';
      const brightness = (.28 + .04 * Math.sin(phase) + .23 * depth) * (.28 + .72 * quiet) + pulse * .76;
      if (pulse > .06) {
        const size = 3 + radius * (3 + 3 * pulse);
        glow(x, y, size, size, tint, pulse * .6);
        if (depth > .5) {
          glow(x, y, size, .95, '#fff', pulse * .94);
          glow(x, y, .95, size * .84, '#fff', pulse * .94);
        }
      }
      ctx.globalAlpha = Math.min(1, brightness);
      ctx.fillStyle = tint;
      ctx.beginPath();
      ctx.arc(x, y, radius, 0, Math.PI * 2);
      ctx.fill();
      ctx.globalAlpha = 1;
    }
    ctx.restore();
  }

  function draw(t) {
    if (!width || !height || !inView) return;
    ctx.clearRect(0, 0, width, height);
    if (isDarkTheme()) drawNightStars(t);
    else {
      mist ??= createMist(createRng(234209));
      mist(ctx, t, landscape);
    }
  }

  const canAnimate = () => inView && motion.allowed();

  function frame(stamp) {
    if (!canAnimate()) {
      rafId = 0;
      lastStamp = 0;
      return;
    }
    // The texture advances at 30 Hz. Leave the compositor the intervening
    // frames instead of repainting an identical full-screen canvas.
    if (lastStamp && stamp - lastStamp < 1000 / 30 - 1) {
      rafId = requestAnimationFrame(frame);
      return;
    }
    if (lastStamp) {
      simTime += Math.min(0.05, (stamp - lastStamp) / 1000);
    }
    lastStamp = stamp;
    draw(simTime);
    rafId = requestAnimationFrame(frame);
  }

  function sync() {
    draw(simTime);
    if (canAnimate()) {
      if (!rafId) {
        lastStamp = 0;
        rafId = requestAnimationFrame(frame);
      }
    } else if (rafId) {
      cancelAnimationFrame(rafId);
      rafId = 0;
      lastStamp = 0;
    }
  }

  resize();

  if ('ResizeObserver' in window) {
    new ResizeObserver(() => {
      resize();
      draw(simTime);
    }).observe(canvas);
  } else {
    window.addEventListener('resize', () => {
      resize();
      draw(simTime);
    });
  }

  if ('IntersectionObserver' in window) {
    new IntersectionObserver(
      (entries) => {
        inView = Boolean(entries.at(-1)?.isIntersecting);
        if (inView) resize();
        sync();
      },
      { rootMargin: '80px 0px' },
    ).observe(canvas);
  }

  new MutationObserver((records) => {
    if (records.some(record => record.attributeName === 'data-theme')) resize();
    sync();
  }).observe(document.documentElement, {
    attributes: true,
    attributeFilter: ['data-theme', 'data-motion'],
  });
  motion.reduced.addEventListener?.('change', sync);
  document.addEventListener('visibilitychange', sync);
  sync();
}
