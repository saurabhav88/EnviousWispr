// The paths follow the valleys in dawn-landscape.png (2172 x 724).
// Each point gives the center and depth of the fog at that x coordinate.
const valleys = [
  [[210, 464, 0], [445, 487, 28], [619, 514, 21], [820, 552, 32], [1040, 558, 20], [1320, 594, 0]],
  [[291, 521, 0], [457, 550, 31], [654, 595, 41], [828, 607, 29], [1055, 644, 32], [1250, 667, 0]],
  [[884, 524, 0], [1120, 552, 19], [1250, 579, 23], [1420, 578, 14], [1575, 589, 0]],
  [[1250, 605, 0], [1530, 575, 15], [1700, 567, 24], [1875, 535, 20], [2000, 508, 0]],
  [[1030, 649, 0], [1390, 626, 19], [1600, 614, 26], [1795, 597, 32], [1960, 574, 0]],
];

export function createMist(random) {
  // A small repeating field is advected along the slopes. Neighboring
  // layers slide past each other at different speeds without rising.
  const tile = document.createElement('canvas');
  tile.width = 1086;
  tile.height = 132;
  const ctx = tile.getContext('2d');
  const frame = ctx.createImageData(tile.width, tile.height);
  const texture = new Float32Array(1024);
  for (const scale of [128, 64, 32, 16, 8, 4]) {
    const samples = Array.from({length: texture.length / scale}, random);
    for (let i = 0; i < texture.length; i++) {
      const k = Math.floor(i / scale);
      const x = i % scale / scale;
      const f = x * x * (3 - 2 * x);
      texture[i] += (samples[k] * (1 - f) + samples[(k + 1) % samples.length] * f - .5) * Math.sqrt(scale / 128);
    }
  }
  function noise(u) {
    const x = Math.floor(u);
    const a = texture[x & 1023];
    return a + (texture[(x + 1) & 1023] - a) * (u - x);
  }
  const passes = valleys.map((path, i) => {
    const columns = [];
    for (let j = 1; j < path.length; j++) {
      const [start, y0, r0] = path[j - 1];
      const [end, y1, r1] = path[j];
      for (let x = Math.ceil(start / 2); x < end / 2; x++) {
        const v = (x * 2 - start) / (end - start);
        const depth = (r0 + (r1 - r0) * v) * .5;
        if (depth > .4) columns.push({ x, y: (y0 + (y1 - y0) * v - 432) * .5, depth });
      }
    }
    return { columns, wind: [34, 46, 21, -28, -39][i], offset: 211 * i };
  });
  let last = -1;
  return (context, t, bounds) => {
    if (t - last >= 1 / 30 - .001) {
      last = t;
      const data = frame.data;
      data.fill(0);
      for (const { columns, wind, offset } of passes) {
        for (const {x, y, depth} of columns) {
          const u = x + offset - t * wind * .6;
          // A small curl travels with the bank. Only the texture bends,
          // so the outer edges keep following the valley.
          const cell = Math.round(u / 73);
          const dx = u - cell * 73 - 12 * Math.sin(cell * 31);
          const spin = Math.sin(cell * 78 + offset + t * .72) * 1.6;
          const eddy = noise(u * .82 + 91);
          const center = y + depth * .29 * eddy;
          const radius = depth * (1 + .24 * noise(u * 1.65));
          const density = Math.min(1, depth / 7) * (.64 + noise(u * 1.28) * .54);
          for (let row = Math.ceil(center - radius); row < center + radius; row++) {
            const v = (row - center) / radius;
            const dy = v * 14;
            const falloff = Math.max(0, 1 - (dx * dx + dy * dy) / 144);
            const angle = spin * falloff * falloff;
            const sin = Math.sin(angle), cos = Math.cos(angle);
            const q = u + dx * (cos - 1) - dy * sin;
            const r = (dy * cos + dx * sin) / 14;
            const shear = q + 14 * r * (r + eddy) + 8 * noise(q * 1.3 + r * 29);
            const grain = .68 + noise(shear * 1.75 + r * 26) * .29
              + noise(shear * 2.35 - r * 48) * .26 + noise(shear * 4 + r * 100) * .12;
            const index = (row * tile.width + x) * 4;
            data[index] = 255;
            data[index + 1] = 245;
            data[index + 2] = 255;
            data[index + 3] += 245 * Math.max(0, grain * density) * (1 - v * v) ** 2;
          }
        }
      }
      ctx.putImageData(frame, 0, 0);
    }
    const {left, top, scale} = bounds;
    context.drawImage(tile, left, top + 432 * scale, 2172 * scale, 264 * scale);
  };
}
