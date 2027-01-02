import { scrollTour } from './scroll-tour.js';

/**
 * Interactive controller for the Devices showcase (#devices):
 * Handles device tab & screen selection, silent live dictation playback on
 * Mac, Windows, Android, and iPhone (Soon).
 */

// 50 ms RMS samples of the two example sentences spoken by system voices.
// Map -60 to 0 dBFS onto 0 to 100. No audio or microphone access on the page.
const RECORDINGS = {
  mac: {
    ends: [5, 8, 11, 20, 23, 29, 45, 52, 60],
    levels: [78, 80, 80, 78, 73, 76, 51, 63, 77, 57, 55, 58, 78, 77, 78, 76, 75, 74, 77, 74, 77, 72, 75, 76, 74, 72, 70, 57, 16, 16, 0, 0, 0, 9, 74, 76, 74, 49, 57, 62, 78, 78, 77, 77, 78, 79, 79, 78, 77, 76, 50, 30, 71, 78, 78, 72, 73, 73, 69, 58, 32, 0, 0, 0, 0],
  },
  windows: {
    ends: [7, 13, 20, 35, 46],
    levels: [12, 18, 57, 76, 67, 36, 48, 45, 63, 67, 57, 52, 46, 1, 0, 0, 0, 61, 72, 65, 52, 0, 0, 0, 0, 61, 72, 75, 74, 62, 75, 74, 72, 73, 71, 68, 73, 71, 64, 60, 60, 58, 53, 51, 50, 47, 29, 0, 0, 0, 0, 0],
  },
};

const STORIES = {
  mac: [
    'Meet at the trailhead at eight actually eight thirty',
    'A note in Apple Notes. The time is corrected to 8:30.',
  ],
  windows: [
    'Fix the uh mobile menu',
    'A commit message is dictated at a PowerShell prompt. The command is left unsubmitted.',
  ],
  android: ['', 'The floating recorder opens in WhatsApp and adds a draft reply to Maya.'],
  ios: [
    '',
    'An iPhone preview. A tap on the keyboard microphone starts dictation. The checkmark finishes a draft reply in Messages.',
  ],
};

export function detectPlatform(nav = typeof navigator !== 'undefined' ? navigator : null) {
  if (!nav) return 'mac';
  const hint = String(nav.userAgentData?.platform || '').toLowerCase();
  const ua = String(nav.userAgent || '');
  const plat = String(nav.platform || '');
  const touch = Number(nav.maxTouchPoints || 0);

  if (hint === 'android' || /android/i.test(ua)) return 'android';
  if (hint === 'ios' || /iPhone|iPod|iPad/i.test(ua) || (/Macintosh/i.test(ua) && touch > 1)) {
    return 'ios';
  }
  if (hint === 'windows' || /windows|win32|win64|wow64/i.test(ua + ' ' + plat)) return 'windows';
  if (hint === 'macos' || /macintosh|mac os x|macintel/i.test(ua + ' ' + plat)) return 'mac';
  return 'mac';
}

export function init(root, motion, scope) {
  const $ = (sel, ctx = root) => ctx.querySelector(sel);
  const $$ = (sel, ctx = root) => [...ctx.querySelectorAll(sel)];

  const stage = $('.horizon-art');
  const hardware = $('.hardware');
  const pauseButton = $('.sceneMotion');
  const deviceTabs = $$('.platform-index button');
  const machines = $$('.machine');
  const panel = $('#platform-feature');
  const previewText = $('.previewText');
  const discoverBtn = $('#discover');
  const discoverLabel = $('#discover span');
  if (!stage || !hardware || !pauseButton || !deviceTabs.length) {
    return;
  }

  const reduce = motion?.reduced ?? matchMedia('(prefers-reduced-motion: reduce)');
  let lastSample = -1;

  let active = null;
  let elapsed = 0;
  let userPaused = reduce.matches || Boolean(motion?.paused);
  let visible = true;
  let manual = false;
  let handle = 0;
  let last = null;

  function isGloballyPaused() {
    return (
      reduce.matches ||
      Boolean(motion?.paused) ||
      document.documentElement.dataset.motion === 'paused'
    );
  }

  function isPaused() {
    return userPaused || isGloballyPaused();
  }

  function draw(t) {
    if (!active) return;
    const phone = active.classList.contains('handset');
    const isIOS = active.dataset.pick === 'ios';
    const begin = phone ? 1.32 : 0.48;
    const recording = RECORDINGS[active.dataset.pick];
    const end = phone ? 4.94 : begin + recording.levels.length * 0.05 + 0.45;
    const land = end + 0.52;
    const part = t < begin ? 'ready' : t < end ? 'rec' : t < land ? 'work' : 'done';
    if (active.dataset.state !== part) active.dataset.state = part;

    const now = Math.max(0, t - begin);
    const time = '0:0' + Math.floor(Math.min(now, end - begin));
    const voice = (k) => {
      const period = now - k * 0.034;
      const envelope = 0.54 + 0.46 * Math.sin(6.2 * period + 0.75 * Math.cos(5 * period));
      const level = (0.45 + 0.55 * Math.abs(Math.sin(17.7 * period))) * (0.11 + 0.89 * envelope);
      return part === 'rec' ? level : 0;
    };

    if (phone) {
      const tapTime = t < 3 ? t - begin : t - end;
      const life = (tapTime + 0.53) / 0.97;
      const pressure = Math.max(0, 1 - Math.abs(tapTime) * 5.3);
      const touch = $('.tapEffect', active);
      const stamp = $('.touch', active);
      const ring = $('.tapwave', active);
      if (touch && stamp && ring) {
        touch.style.opacity =
          life <= 0 || life >= 1 ? '0' : String(Math.min(1, life * 5, (1 - life) * 5));
        stamp.setAttribute('r', String(18 - pressure * 6));
        const reach = Math.max(0, -tapTime - 0.025) ** 2 * 145;
        stamp.setAttribute(
          'transform',
          'translate(' + Math.min(40, reach) + ',' + Math.min(115, reach * 2.4) + ')',
        );
        ring.setAttribute('r', String(12 + Math.min(1, Math.max(0, tapTime * 2.7)) * 34));
        ring.style.opacity = tapTime >= 0 ? String(Math.max(0, 1 - tapTime * 2.65)) : '0';
      }
      if (isIOS) {
        const label = $('.voiceLabel', active);
        const word = part === 'work' ? 'Writing' : 'Listening';
        if (label && label.textContent !== word) label.textContent = word;
        $$('.voice-mark rect', active).forEach((rect, k) => {
          const n = k % 9;
          const val = voice(n);
          rect.setAttribute(
            'transform',
            'translate(0 29) scale(1 ' + (0.75 + val * 0.68) + ') translate(0 -29)',
          );
        });
      } else {
        const heardTime = $('.heard-time', active);
        if (heardTime) heardTime.textContent = time;
        $$('.meter', active).forEach((bar, i) => {
          const h = 3 + voice(i) * (22 - Math.abs(i - 5) * 2);
          bar.setAttribute('y', String(376 - h / 2));
          bar.setAttribute('height', String(h));
        });
      }
    } else {
      if (part !== 'rec') return;
      const sample = Math.floor(now * 20);
      if (sample === lastSample) return;
      lastSample = sample;
      const clockRead = $('.clockRead', active);
      if (clockRead.textContent !== time) clockRead.textContent = time;
      const count = recording.ends.filter(endTick => endTick <= sample).length;
      const words = $('.ew-pill-words', active);
      const value = STORIES[active.dataset.pick][0].split(' ').slice(0, count).join(' ');
      if (words.textContent !== value) words.textContent = value;
      // RainbowLevelMeter: fixed spectrum, 24 moments moving left. Index by
      // elapsed time so missed frames and pauses never shift the transcript.
      const bars = $$('.ew-pill-rail rect', active);
      bars.forEach((bar, i) => {
        const level = recording.levels[sample - (bars.length - 1 - i)] ?? 0;
        const height = 16 * (0.14 + 0.86 * level / 100);
        bar.setAttribute('y', String(17 - height / 2));
        bar.setAttribute('height', String(height));
      });
    }
  }

  function play(ts) {
    if (last == null) last = ts;
    if (ts - last >= (active.classList.contains('handset') ? 32 : 15)) {
      const cycle = active.classList.contains('handset') ? 8.5 : 6.7;
      elapsed = (elapsed + Math.min((ts - last) / 1000, 0.16)) % cycle;
      last = ts;
      draw(elapsed);
    }
    handle = requestAnimationFrame(play);
  }

  function update() {
    cancelAnimationFrame(handle);
    handle = 0;
    last = null;
    const pausedNow = isPaused();
    pauseButton.classList.toggle('off', pausedNow);
    const label = (pausedNow ? 'Play' : 'Pause') + ' device preview';
    pauseButton.setAttribute('aria-label', label);
    pauseButton.title = label;
    if (active && !pausedNow && visible && !document.hidden) {
      handle = requestAnimationFrame(play);
    }
  }

  function choose(platform) {
    const target = $('[data-pick="' + platform + '"]');
    if (!target) return;
    for (const machine of machines) {
      if (machine !== target) {
        machine.classList.remove('featured');
        machine.removeAttribute('data-state');
      }
    }
    active = target;
    lastSample = -1;
    active.classList.add('featured');
    if (previewText) previewText.textContent = STORIES[platform][1];
    elapsed = isPaused() ? 6.64 : manual ? 0 : target.classList.contains('handset') ? 1.35 : 1;
    draw(elapsed);
    update();
  }

  const preferred = detectPlatform();
  const wrap = $('.wrap');
  function explore(platform, fromScroll = false) {
    if (!fromScroll) {
      manual = true;
      finish();
    }
    const overview = platform === 'overview';
    if (overview) platform = preferred;
    const selected = deviceTabs.find((tab) => tab.dataset.platform === platform);
    if (!selected) return;
    if (discoverBtn) discoverBtn.href = selected.dataset.guide;
    if (discoverLabel) discoverLabel.textContent = 'Explore ' + selected.querySelector('span').textContent;
    for (const tab of deviceTabs) {
      const pick = tab.dataset.platform === platform;
      tab.setAttribute('aria-selected', String(pick));
      tab.tabIndex = pick ? 0 : -1;
    }
    stage.dataset.focus = overview ? 'overview' : platform;
    if (previewText) previewText.setAttribute('aria-live', manual ? 'polite' : 'off');
    if (panel) panel.setAttribute('aria-labelledby', 'on-' + platform);
    if (overview) {
      active = null;
      for (const machine of machines) {
        machine.classList.add('featured');
        machine.dataset.state = 'done';
      }
      if (previewText) previewText.textContent = 'Select a screen to replay its dictation example.';
      update();
    } else choose(platform);
  }

  const listenerOpts = scope?.signal ? { signal: scope.signal } : undefined;

  pauseButton.addEventListener(
    'click',
    () => {
      if (isGloballyPaused() && motion?.setPaused && !reduce.matches) {
        motion.setPaused(false);
        userPaused = false;
      } else {
        userPaused = !userPaused;
      }
      if (!isPaused() && elapsed >= 6.6) {
        elapsed = 0;
        draw(0);
      }
      update();
      wake();
    },
    listenerOpts,
  );

  deviceTabs.forEach((tab, i) => {
    tab.addEventListener('click', () => explore(tab.dataset.platform), listenerOpts);
    tab.addEventListener(
      'keydown',
      (e) => {
        const nextIdx = {
          ArrowRight: (i + 1) % deviceTabs.length,
          ArrowLeft: (i + deviceTabs.length - 1) % deviceTabs.length,
          Home: 0,
          End: deviceTabs.length - 1,
        }[e.key];
        if (nextIdx === undefined) return;
        e.preventDefault();
        deviceTabs[nextIdx].focus({ preventScroll: true });
        explore(deviceTabs[nextIdx].dataset.platform);
      },
      listenerOpts,
    );
  });

  for (const machine of machines) {
    machine.addEventListener(
      'click',
      () => {
        const platform = machine.dataset.pick;
        explore(platform);
        $('#on-' + platform)?.focus({ preventScroll: true });
      },
      listenerOpts,
    );
  }

  const io = new IntersectionObserver((entries) => {
    visible = entries[entries.length - 1].isIntersecting;
    update();
  });
  io.observe(hardware);

  document.addEventListener('visibilitychange', update, listenerOpts);
  document.addEventListener(
    'home:motion',
    () => {
      if (isPaused()) {
        elapsed = 6.64;
        draw(elapsed);
      }
      update();
    },
    listenerOpts,
  );

  const onReduceChange = () => {
    userPaused = reduce.matches;
    if (active) choose(active.dataset.pick);
  };
  reduce.addEventListener?.('change', onReduceChange, listenerOpts);

  scope?.defer(() => {
    cancelAnimationFrame(handle);
    io.disconnect();
  });

  // Sample the authored CSS poses on layout changes, never during a
  // scroll frame. All four machines follow the same continuous timeline.
  const stops = ['overview', ...deviceTabs.map(tab => tab.dataset.platform), 'overview'];
  let poses, stageWidth, compact;
  function endTour() {
    stage.classList.remove('touring');
    for (const machine of machines) {
      machine.style.removeProperty('transform');
      machine.style.removeProperty('opacity');
    }
  }

  function measurePoses() {
    if (manual || reduce.matches || motion.paused) return;
    const focus = stage.dataset.focus;
    stageWidth = stage.getBoundingClientRect().width;
    compact = innerWidth <= 800;
    stage.classList.add('touring');
    for (const machine of machines) {
      machine.style.removeProperty('transform');
      machine.style.removeProperty('opacity');
    }
    poses = stops.map(stop => {
      stage.dataset.focus = stop;
      for (const machine of machines) {
        machine.classList.toggle('featured', stop === 'overview' || machine.dataset.pick === stop);
      }
      return machines.map(machine => {
        const style = getComputedStyle(machine);
        const matrix = new DOMMatrixReadOnly(style.transform);
        return [matrix.e, matrix.f, matrix.a, Number(style.opacity)];
      });
    });
    stage.dataset.focus = focus;
    for (const machine of machines) {
      machine.classList.toggle('featured', focus === 'overview' || machine.dataset.pick === focus);
    }
  }

  function tour(progress) {
    if (manual || isPaused() || !poses) return;
    const position = progress * (stops.length - 1);
    const from = Math.min(stops.length - 2, Math.floor(position));
    const mix = position - from;
    const platform = stops[Math.round(position)];
    if (stage.dataset.focus !== platform) explore(platform, true);
    // Separate overlapping screens before changing their stacking order.
    // Keep the endpoints exactly aligned with the CSS for direct selection.
    const arc = 4 * mix * (1 - mix);
    machines.forEach((machine, index) => {
      const left = poses[from][index], right = poses[from + 1][index];
      let [x, y, scale, opacity] = left.map((v, i) => v + (right[i] - v) * mix);
      if (from === 1 && index < 2) {
        const shift = compact ? [-.13, .21] : [-.06, .07];
        x += stageWidth * shift[index] * arc;
        scale *= 1 - (compact ? .35 : .22) * arc;
        if (compact) opacity = Math.min(1, 2 * opacity);
      }
      if (compact && from === 3 && index === 2) x -= stageWidth * .36 * arc;
      machine.style.transform = `translate3d(${x}px, ${y}px, 0) scale(${scale})`;
      machine.style.opacity = String(opacity);
    });
  }

  explore('overview', true);
  const { wake, finish } = scrollTour(root, wrap, scope, stops.length - 1, tour, measurePoses);
  root.addEventListener('tourend', () => {
    if (!manual && stage.dataset.focus !== 'overview') explore('overview', true);
    endTour();
  }, listenerOpts);
  document.addEventListener('home:motion', () => {
    if (motion.paused || reduce.matches) endTour();
  }, listenerOpts);
}
