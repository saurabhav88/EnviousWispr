import { lips, barWidth, barCorner } from '../../data/lips.js';

// One cut at a time. Each shot has a start (ms), a panel layout, then
// [portrait index, magnification, optional x/y for a detail cut].
const shots = [
  [0,    [.56],       [[6, 1.12, .58, .54], [3, 1.17, .242, .52]]],
  [540,  [.36, .69],  [[0, 1.06], [1, 1.14], [2, 1.17]]],
  [970,  [.36, .69],  [[0, 1.47, .514, .462], [7, 1.04, .5, .44], [2, 1.39, .69, .34]]],
  [1350, [.54],       [[5, 1.06, .38, .285], [8, 1.09, .54, .512]]],
  [1710, [.28, .66],  [[3, 1.18], [4, 1.07], [6, 1.26]]],
  [2030, [.28, .66],  [[1, 1.16, .566, .452], [2, 1.26], [7, 1.08, .51, .43]]],
  [2330, [.2, .4, .6, .8], [[0, 1.15], [5, 1.14], [3, 1.24], [8, 1.08], [6, 1.05]]],
];
const lineup = 2690;
export const introLength = 4950;
const clamp = n => Math.max(0, Math.min(1, n));
const smooth = n => clamp(n) ** 2 * (3 - 2 * clamp(n));
const mix = (a, b, t) => a + (b - a) * t;

// Crop around a subject, with edge constraints for tall and wide frames.
function portrait(ctx, subject, x, y, w, h, zoom, u = subject.x, v = subject.y, eye = .41) {
  const { img } = subject;
  const scale = Math.max(w / img.naturalWidth, h * zoom * subject.zoom / img.naturalHeight);
  const dw = img.naturalWidth * scale;
  const dh = img.naturalHeight * scale;
  const dx = Math.max(w - dw, Math.min(0, w * .5 - dw * u));
  const dy = Math.max(h - dh, Math.min(0, h * eye - dh * v));
  ctx.drawImage(img, x + dx, y + dy, dw, dh);
}

function panel(ctx, center, width, height, lean) {
  const a = center - width / 2, b = center + width / 2;
  ctx.moveTo(a + lean, 0);
  ctx.lineTo(b + lean, 0);
  ctx.lineTo(b - lean, height);
  ctx.lineTo(a - lean, height);
  ctx.closePath();
}

export function createIntro(canvas, images) {
  const ctx = canvas.getContext('2d');
  if (!ctx || !ctx.roundRect) return null;
  const cast = images.map(img => {
    const [x, y, zoom] = img.dataset.focal.split(' ').map(Number);
    return {img, x, y, zoom};
  });
  // A few pinpricks of starlight follow the same sweep as the violet ridge.
  const stars = Array.from({ length: 98 }, (_, i) => ({
    u: (i * .618033989) % 1,
    v: .48 + .27 * (.5 + .5 * Math.sin(i * 73.74)),
  }));
  let w, h;
  function resize() {
    w = canvas.clientWidth;
    h = canvas.clientHeight;
    const ratio = Math.min(devicePixelRatio, 2);
    canvas.width = Math.round(w * ratio);
    canvas.height = Math.round(h * ratio);
    ctx.setTransform(ratio, 0, 0, ratio, 0, 0);
  }

  function cut(ms) {
    const i = shots.findLastIndex(([time]) => ms >= time);
    const [start, edges, panels] = shots[i];
    const fraction = (ms - start) / ((shots[i + 1]?.[0] ?? lineup) - start);
    // A wide shot becomes a stack of horizontal detail cuts on a phone.
    const stacked = w < h * 1.32;
    const length = stacked ? h : w;
    const depth = stacked ? w : h;
    const gap = 2;
    const lean = Math.min(length * .024, depth * .072);
    const direction = i % 2 ? -1 : 1;
    let left = -lean;
    for (let j = 0; j < panels.length; j++) {
      const [index, magnification, u, v] = panels[j];
      const right = j < edges.length ? length * (edges[j] + direction * (.5 - fraction) * .048) : length + lean;
      ctx.save();
      ctx.beginPath();
      if (stacked) ctx.transform(0, 1, 1, 0, 0, 0);
      panel(ctx, (left + right) / 2, right - left - gap, depth, lean);
      if (stacked) ctx.transform(0, 1, 1, 0, 0, 0);
      ctx.clip();
      const push = j % 2 ? 1 - fraction : fraction;
      const zoom = magnification * (1 + .1 * push);
      const span = right - left + lean * 2;
      if (stacked) portrait(ctx, cast[index], 0, left - lean, w, span, zoom, u, v);
      else portrait(ctx, cast[index], left - lean, 0, span, h, zoom, u, v);
      ctx.restore();
      left = right;
    }
  }

  function resolve(ms) {
    // The nine strips close into the two halves of our actual lips mark.
    const fold = smooth((ms - 3050) / 720);
    const color = smooth((ms - 3290) / 480);
    const fade = smooth((ms - 3070) / 350);
    const lockup = smooth((ms - 3640) / 620);
    const slice = w / cast.length;
    const lean = Math.min(9, slice * .09) * (1 - fold);
    const size = Math.min(w * .086, h * .19);
    const font = Math.min(w * .082, h * .17);
    ctx.font = '700 ' + font + 'px Jakarta, sans-serif';
    ctx.letterSpacing = (-font * .05) + 'px';
    const nameWidth = ctx.measureText('EnviousWispr').width;
    const center = w / 2 - (nameWidth + font * .21) * lockup / 2;
    const unit = mix(Math.min(h / 46, w / 66), size / 38, lockup);

    for (const [i, subject] of cast.entries()) {
      const targetX = center + (lips[i][0] + barWidth / 2 - 30.25) * unit;
      const cx = mix((i + .5) * slice, targetX, fold);
      const width = mix(slice - 3, barWidth * unit, fold);
      const stripHeight = Math.min(h, slice * 4.6);
      const inset = (h - stripHeight) / 2;
      ctx.save();
      ctx.beginPath();
      ctx.save();
      ctx.transform(1, 0, -2 * lean / h, 1, lean, 0);
      for (const index of [i, i + 9]) {
        const [, y, height] = lips[index];
        const top = mix(index < 9 ? inset : h / 2, h / 2 + (y - 29.81) * unit, fold);
        const bottom = mix(index < 9 ? h / 2 : h - inset, h / 2 + (y + height - 29.81) * unit, fold);
        ctx.roundRect(cx - width / 2, top, width, bottom - top, barCorner * unit * fold);
      }
      ctx.restore();
      ctx.clip();
      if (fade < 1) {
        ctx.globalAlpha = 1 - fade;
        portrait(ctx, subject, cx - width / 2 - lean, inset, width + 2 * lean, stripHeight,
          mix(1.14, 1, smooth((ms - lineup) / 430)), subject.x, subject.y, .39);
      }
      if (fade > 0 && color < 1) {
        ctx.globalAlpha = .48 * fade * (1 - color);
        ctx.fillStyle = '#b49cf6';
        ctx.fillRect(0, 0, w, h);
      }
      if (color) {
        ctx.globalAlpha = color;
        for (const [, y, height, tint] of [lips[i], lips[i + 9]]) {
          ctx.fillStyle = tint;
          ctx.fillRect(cx - width / 2 - 1, h / 2 + (y - 29.81) * unit - 1, width + 2, height * unit + 2);
        }
      }
      ctx.restore();
    }
    if (lockup > .6) {
      ctx.save();
      ctx.globalAlpha = smooth((lockup - .6) / .4);
      ctx.fillStyle = '#f7f5ff';
      ctx.fillText('EnviousWispr', center + 26.25 * unit + font * .21, h / 2 + font * .34);
      ctx.restore();
    }
  }

  return {
    resize,
    draw(ms) {
      ctx.fillStyle = '#120e1e';
      ctx.fillRect(0, 0, w, h);
      if (ms < lineup) cut(ms);
      else resolve(ms);
      const layer = canvas.parentElement;
      if (ms < 3420) {
        ctx.save();
        ctx.fillStyle = '#fff';
        for (const {u, v} of stars) {
          const glow = Math.max(0, 1 - Math.abs(u - ms / 3200) * 4);
          ctx.globalAlpha = (.16 + glow * .62) * (1 - smooth((ms - 2820) / 560));
          ctx.beginPath();
          ctx.arc(u * w, v * h, .45 + glow * .94, 0, 2 * Math.PI);
          ctx.fill();
        }
        ctx.restore();
      }
      layer.style.setProperty('--night', 1 - smooth((ms - 3390) / 350));
      layer.style.setProperty('--flare', 16 + 73 * clamp(ms / 3450) + '%');
      layer.style.opacity = 1 - smooth((ms - 4580) / (introLength - 4580));
    },
  };
}
