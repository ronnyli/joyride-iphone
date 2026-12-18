const joy = document.querySelector('#joy');
const shadow = document.querySelector('#shadow');
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const clamp = (v, limit) => Math.max(-limit, Math.min(limit, v));
let x = 0, y = 0, vx = 0, vy = 0, tilt = 0, squash = 0;
let drag, frame, last = performance.now();

// Keep layout coordinates separate from animated offsets so links stay clickable.
const page = document.querySelector('.page');
const items = [...document.querySelectorAll('nav a')].map(el =>
  ({ el, x: 0, y: 0, vx: 0, vy: 0, angle: 0, spin: 0 }));
let width, height, homeX, homeY, size, moving = false;
function measure() {
  width = page.clientWidth;
  height = page.clientHeight;
  size = joy.offsetWidth;
  homeX = joy.offsetLeft + size / 2;
  homeY = joy.offsetTop + size / 2;
  for (const b of items) {
    // Layout dimensions stay constant even when the pill is rotated.
    const style = getComputedStyle(b.el);
    b.w = parseFloat(style.width) / 2;
    b.h = parseFloat(style.height) / 2;
    b.arm = Math.max(0, b.w - b.h);
    b.cx = b.el.offsetLeft + b.w;
    b.cy = b.el.offsetTop + b.h;
  }
}
const layout = new ResizeObserver(measure);
for (const el of [page, joy, ...items.map(b => b.el)]) layout.observe(el);
measure();

// Rounded lobes follow the three corners and body of Joy's silhouette.
const shape = [[-.32,-.33,.13],[-.16,-.15,.24],[.09,-.15,.16],
  [.35,-.085,.11],[-.14,.08,.16],[-.14,.34,.13]];
function push(b, px, py, radius) {
  const dx = b.cx + b.x - px;
  const dy = b.cy + b.y - py;
  // Find the nearest point on the rotated centerline of the pill.
  const offset = clamp(-(dx * b.cos + dy * b.sin), b.w - b.h);
  const edgeX = dx + offset * b.cos, edgeY = dy + offset * b.sin;
  const distance = Math.hypot(edgeX, edgeY);
  const overlap = radius + b.h - distance;
  if (overlap <= 0) return;
  // A glancing hit slides the pill sideways. A centered hit pushes straight down.
  const nx = distance ? edgeX / distance : 0;
  const ny = distance ? edgeY / distance : 1;
  twist(b, offset, overlap * (ny * b.cos - nx * b.sin));
  b.x += nx * overlap;
  b.y += ny * overlap;
  const inward = Math.min(0, b.vx * nx + b.vy * ny);
  b.vx -= inward * nx;
  b.vy -= inward * ny;
}

// A push through the center has no leverage. Limit spin on very fast swipes.
function twist(b, arm, impulse) {
  b.spin = clamp(b.spin + 40 * arm * impulse / (b.w * b.w), 4);
}

function constrain(b) {
  b.x = Math.max(8 + b.w - b.cx, Math.min(width - 8 - b.w - b.cx, b.x));
  const inset = 8 + b.h + b.arm * Math.abs(b.sin);
  b.y = Math.max(inset - b.cy, Math.min(height - inset - b.cy, b.y));
}

function moveItems(h, contact) {
  for (const b of items) {
    b.vx -= (195 * b.x + 17 * b.vx) * h;
    b.vy -= (195 * b.y + 17 * b.vy) * h;
    b.x += b.vx * h;
    b.y += b.vy * h;
    b.spin -= (230 * b.angle + 16 * b.spin) * h;
    b.angle = clamp(b.angle + b.spin * h, .24);
    b.cos = Math.cos(b.angle);
    b.sin = Math.sin(b.angle);
  }
  const angle = tilt * Math.PI / 180;
  const c = Math.cos(angle), s = Math.sin(angle);
  if (contact) {
    for (const [u,v,r] of shape) {
      const dx = size * u * (1 + squash), dy = size * v / (1 + squash);
      for (const b of items) {
        push(b, homeX + x + c * dx - s * dy, homeY + y + s * dx + c * dy, size * r);
      }
    }
  }
  // Resolve only actual contacts. Multiple passes carry a push through the
  // stack and back from the screen edge without pulling distant items along.
  for (let pass = 0; pass < 32; pass++) {
    for (const b of items) constrain(b);
    let touched = false;
    for (let i = 1; i < items.length; i++) {
      const a = items[i-1], b = items[i];
      // Compare the two ends of the shared span. The lower end of a tilted
      // button touches first and passes its momentum to the next button.
      const ax = a.cx + a.x, bx = b.cx + b.x;
      const left = Math.max(ax - a.arm * a.cos, bx - b.arm * b.cos);
      const right = Math.min(ax + a.arm * a.cos, bx + b.arm * b.cos);
      const middle = (left + right) / 2;
      const point = left > right ? middle : a.angle > b.angle ? right : left;
      const ra = clamp((point - ax) / a.cos, a.arm);
      const rb = clamp((point - bx) / b.cos, b.arm);
      const gap = b.cy + b.y + rb * b.sin - (a.cy + a.y + ra * a.sin);
      const radius = a.h / a.cos + b.h / b.cos;
      const dx = Math.max(0, left - right);
      if (dx >= radius) continue;
      const overlap = Math.sqrt(radius * radius - dx * dx) + .1 - gap;
      if (overlap <= .01) continue;
      touched = true;
      // Near parallel, distribute pressure across the shared face instead of
      // flipping the force from one end to the other on every tiny rotation.
      const load = middle + (point - middle) * Math.min(1, Math.abs(a.angle - b.angle) / .045);
      twist(a, load - ax, -overlap / 2);
      twist(b, load - bx, overlap / 2);
      a.y -= overlap / 2;
      b.y += overlap / 2;
      if (a.vy > b.vy) a.vy = b.vy = (a.vy + b.vy) / 2;
    }
    if (!touched) break;
  }
  for (const b of items) constrain(b);
}

function wake() {
  if (!frame) frame = requestAnimationFrame(draw);
}

joy.onpointerdown = e => {
  if (drag || e.button !== 0) return;
  joy.setPointerCapture(e.pointerId);
  moving = true;
  drag = { id: e.pointerId, x: e.clientX, y: e.clientY, time: e.timeStamp, distance: 0 };
  vx = vy = 0;
  wake();
};

joy.onpointermove = e => {
  if (drag?.id !== e.pointerId) return;
  const dx = e.clientX - drag.x, dy = e.clientY - drag.y;
  const dt = Math.max(0.008, (e.timeStamp - drag.time) / 1000);
  x += dx;
  y += dy;
  vx = .5 * vx + .5 * dx / dt;
  vy = .5 * vy + .5 * dy / dt;
  drag.distance += Math.hypot(dx, dy);
  Object.assign(drag, { x: e.clientX, y: e.clientY, time: e.timeStamp });
  wake();
};

function release(e) {
  if (drag?.id !== e.pointerId) return;
  const momentum = Math.exp(-(e.timeStamp - drag.time) / 55);
  vx = clamp(vx * momentum, 800);
  vy = clamp(vy * momentum, 800);
  if (drag.distance < 6 && e.type === 'pointerup') vy = -1200;
  drag = null;
  wake();
}
joy.onpointerup = joy.onpointercancel = joy.onlostpointercapture = release;
joy.onclick = e => {
  if (e.detail === 0 && !drag) { vy = -1200; wake(); }
};
reduced.onchange = wake;

function draw(now) {
  frame = 0;
  let dt = Math.min(.05, (now - last) / 1000);
  last = now;
  const bob = reduced.matches ? 0 : Math.sin(now * Math.PI / 4000);
  if (reduced.matches) {
    if (!drag) x = y = 0;
    tilt = squash = 0;
  } else {
    // Small steps keep the spring consistent on slower displays.
    while (dt > 0) {
      const h = Math.min(dt, 1 / 120);
      if (!drag) {
        vx -= (225 * x + 11 * vx) * h;
        vy -= (225 * (y + 10 * bob) + 11 * vy) * h;
        x += vx * h;
        y += vy * h;
      }
      // Lean behind the motion and stretch along the faster axis.
      const lean = clamp(x * .065 - vx * .009, 19);
      tilt += (lean + 3 * bob - tilt) * 12 * h;
      const stretch = clamp((Math.abs(vx) - Math.abs(vy)) / 13000, .13);
      squash += (stretch + (drag ? .055 : 0) - squash) * 19 * h;
      if (moving) moveItems(h, drag || Math.hypot(x, y) > 20);
      if (drag) {
        vx *= Math.exp(-12 * h);
        vy *= Math.exp(-12 * h);
      }
      dt -= h;
    }
  }
  if (moving) {
    moving = !reduced.matches && (!!drag || Math.hypot(x, y) > 20 ||
      items.some(b => Math.hypot(b.x, b.y, b.vx, b.vy, b.angle * b.w, b.spin * b.w) > .05));
    for (const b of items) {
      if (!moving) b.x = b.y = b.vx = b.vy = b.angle = b.spin = 0;
      b.el.style.translate = moving ? `${b.x}px ${b.y}px` : '';
      if (b.pill) b.el.style.rotate = moving ? `${b.angle}rad` : '';
    }
  }
  joy.style.transform = `translate(${x}px,${y}px) rotate(${tilt}deg) scale(${1+squash},${1/(1+squash)})`;
  // Stop growing as Joy reaches the shadow, so it won't flare during a fast pull.
  const spread = 1 + clamp(Math.min(y, 20) / 160, .48);
  shadow.style.transform = `translateX(${x * .64}px) scale(${spread})`;
  // Center the fade on the shadow (32px gap plus half its 12px height).
  const fade = Math.max(0, Math.min(1, (y - 20) / 36));
  shadow.style.opacity = .26 * spread * (1 - fade * fade * (3 - 2 * fade));
  if (!reduced.matches) wake();
}
wake();

const demo = document.querySelector('video');
const play = document.querySelector('#play');
demo.controls = false;
play.hidden = false;

play.addEventListener('click', () => {
  play.hidden = true;
  demo.controls = true;
  demo.focus();
  demo.play().catch(() => {
    // Leave native controls available if the browser blocks playback.
    demo.controls = true;
  });
});
demo.addEventListener('ended', () => {
  demo.controls = false;
  demo.load();
  play.hidden = false;
});
