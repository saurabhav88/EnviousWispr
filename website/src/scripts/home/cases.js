import { arrowActive, createCarousel, markArrow } from './carousel.js';
import { createIntro, introLength } from './portrait-intro.js';

export function init(root, motion, scope) {
  const get = selector => root.querySelector(selector);
  const viewport = get('.case-carousel');
  const choices = get('.audience-choices');
  const buttons = [...choices.querySelectorAll('button')];
  const scenes = [...viewport.children];
  const prev = get('#case-prev'), next = get('#case-next'), tour = get('#case-tour');
  const film = get('.case-intro');
  const canvas = film.querySelector('canvas');
  const skip = get('#case-skip');
  const images = [...choices.querySelectorAll('img')];
  let intro;
  const options = { signal: scope.signal };
  let clock, seen = false, pending = true;
  let running = false, paused = false, elapsed = 0;

  function controls() {
    tour.disabled = !intro || motion.paused || motion.reduced.matches;
    tour.dataset.state = !running ? 'replay' : paused ? 'resume' : 'pause';
    tour.querySelector('span').textContent = !running ? 'Replay intro' : paused ? 'Resume intro' : 'Pause intro';
  }

  function finish() {
    pending = running = paused = false;
    film.hidden = true;
    choices.inert = viewport.inert = false;
    if (document.activeElement === skip) tour.focus({preventScroll: true});
    root.classList.remove('showing-intro');
    controls();
  }

  function start() {
    if (!intro || motion.paused || motion.reduced.matches) return;
    pending = false;
    running = true;
    paused = false;
    elapsed = 0;
    film.hidden = false;
    intro.resize();
    intro.draw(0);
    choices.inert = viewport.inert = true;
    root.classList.add('showing-intro');
    controls();
    clock.wake({allowFocused: true});
  }

  function maybeAutoplay() {
    if (!pending || !seen || !intro) return;
    // Never hide a control that someone has already reached by keyboard.
    if (root.contains(document.activeElement)) finish();
    else start();
  }

  function sync(index) {
    buttons.forEach((button, i) => {
      button.setAttribute('aria-pressed', String(i === index));
      scenes[i].inert = i !== index;
      scenes[i].classList.toggle('in-view', i === index);
    });
    const selected = buttons[index];
    const left = selected.offsetLeft;
    if (left < choices.scrollLeft) choices.scrollLeft = left;
    else if (left + selected.offsetWidth > choices.scrollLeft + choices.clientWidth)
      choices.scrollLeft = left + selected.offsetWidth - choices.clientWidth;
    get('#case-count').textContent = (index + 1) + ' / ' + scenes.length;
    markArrow(prev, index === 0);
    markArrow(next, index === scenes.length - 1);
  }

  const carousel = createCarousel(viewport, scope, motion, {
    onManual: finish,
    onPreview: sync,
    onSettle(index, { manual }) {
      sync(index);
      if (manual) {
        const feature = scenes[index].querySelector('.case-feature').textContent.trim();
        const need = scenes[index].querySelector('.case-need').textContent;
        get('[role=status]').textContent = [buttons[index].textContent.trim(), feature, need].join('. ');
      }
    },
  });
  buttons.forEach((button, i) => {
    button.disabled = false;
    button.addEventListener('click', () => carousel.goTo(i, { user: true, instant: true }), options);
  });
  prev.addEventListener('click', () => arrowActive(prev) && carousel.step(-1, { user: true }), options);
  next.addEventListener('click', () => arrowActive(next) && carousel.step(1, { user: true }), options);
  choices.addEventListener('focusin', finish, options);
  choices.addEventListener('pointerdown', finish, options);
  skip.addEventListener('click', finish, options);
  tour.addEventListener('click', () => {
    if (!running) return start();
    paused = !paused;
    controls();
    if (!paused) clock.wake({allowFocused: true});
  }, options);

  sync(carousel.index);
  clock = scope.timeline(film.parentElement, delta => {
    if (!running || paused) return false;
    elapsed += delta;
    if (elapsed >= introLength) {
      finish();
      return false;
    }
    intro.draw(elapsed);
    return true;
  }, reduced => {
    if (reduced || motion.paused) finish();
    else controls();
  });

  // Do not start the sequence while only the edge of the section is visible.
  // A slow or unavailable image leaves the normal selector fully usable.
  const prepare = new IntersectionObserver(([entry]) => {
    if (!entry.isIntersecting) return;
    prepare.disconnect();
    for (const img of images) img.loading = 'eager';
    Promise.all(images.map(img => img.decode())).then(() => {
      if (scope.signal.aborted) return;
      intro = createIntro(canvas, images);
      controls();
      maybeAutoplay();
    }).catch(() => finish());
  }, {rootMargin: '600px 0px'});
  const visible = new IntersectionObserver(([entry]) => {
    seen = entry.intersectionRatio >= .6;
    if (!entry.isIntersecting && running) finish();
    else maybeAutoplay();
  }, {threshold: [0, .6]});
  const resize = new ResizeObserver(() => {
    if (running) {
      intro.resize();
      intro.draw(elapsed);
    }
  });
  prepare.observe(choices);
  visible.observe(film.parentElement);
  resize.observe(film.parentElement);
  scope.defer(() => {
    prepare.disconnect();
    visible.disconnect();
    resize.disconnect();
  });
}
