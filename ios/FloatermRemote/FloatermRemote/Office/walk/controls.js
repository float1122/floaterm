// Pure joystick and movement helpers.

const DEADZONE = 0.12;

// Thumb offset (dx, dy) within a pad of the given radius -> vector of length <= 1.
export function joystickVector(dx, dy, radius) {
  if (!Number.isFinite(dx) || !Number.isFinite(dy) || !Number.isFinite(radius) || radius <= 0) {
    return { x: 0, y: 0 };
  }
  const x = dx / radius;
  const y = dy / radius;
  const len = Math.hypot(x, y);
  if (len < DEADZONE) return { x: 0, y: 0 };
  if (len > 1) return { x: x / len, y: y / len };
  return { x, y };
}

function clamp(v, lo, hi) {
  return Math.min(hi, Math.max(lo, v));
}

// New position after moving by vec*speed*dt, kept inside bounds. Bad input -> pos unchanged.
export function stepPlayer(pos, vec, dt, speed, bounds) {
  const nums = [pos && pos.x, pos && pos.y, vec && vec.x, vec && vec.y, dt, speed,
    bounds && bounds.minX, bounds && bounds.minY, bounds && bounds.maxX, bounds && bounds.maxY];
  if (!nums.every(Number.isFinite)) return pos;
  return {
    x: clamp(pos.x + vec.x * speed * dt, bounds.minX, bounds.maxX),
    y: clamp(pos.y + vec.y * speed * dt, bounds.minY, bounds.maxY),
  };
}

// Camera distance factor for a wheel event. Trackpad pinch arrives as ctrl+wheel and must not
// zoom; a plain mouse wheel still zooms. Bad input -> 1 (no change).
export function wheelZoomFactor(e) {
  if (!e || e.ctrlKey || !Number.isFinite(e.deltaY)) return 1;
  return Math.exp(clamp(e.deltaY, -200, 200) * 0.0015);
}
