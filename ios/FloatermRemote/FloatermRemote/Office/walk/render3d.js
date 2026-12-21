// 3D renderer for the scene model (three.js r170, local vendor copy only).
// Same interface as render2d.js — createRenderer(canvas) -> { draw, invalidate } — plus
// the 3D extras app.js looks for: setViewport, pick, wasDrag, dispose.
// World px of scene.js map to the floor plane: x -> x, y -> z (1 unit = 40 px).
// Every texture is drawn on a canvas; all text goes through fillText (pixel.js painter).

import * as THREE from './vendor/three.module.min.js';
import { painter, SKINS, h01, hash32 } from './pixel.js';
import { BADGE_KEY, questsFor } from './scene.js';
import { wheelZoomFactor } from './controls.js';
import { resourceLine, isHot, catPath } from './resources.js';

const K = 1 / 40;
const FOV = 38;
const LBL_H = 26;            // name label height, CSS px
const LS = 2;                // label canvas supersampling
const CHAIR_PULL = 16;       // chairs sit a bit closer to the desk than in 2D
const SCREEN = { busy: 'on', blocked: 'warn', alert: 'err', unknown: 'off' };
const SCREEN_RGB = { on: [0.38, 0.88, 1], warn: [1, 0.55, 0.16], err: [1, 0.2, 0.2], off: [0.08, 0.09, 0.13], sleep: [0.035, 0.045, 0.08] };
const GLOW_RGB = { on: [0.16, 0.58, 0.8], warn: [0.88, 0.42, 0.06], err: [1, 0.1, 0.1], off: [0, 0, 0], sleep: [0, 0, 0] };
const DARK = new THREE.Color(0.24, 0.26, 0.44);
const GRAY = new THREE.Color(0.42, 0.43, 0.47);
const WHITE = new THREE.Color(1, 1, 1);
const BG = '#1b1626';

const _c = new THREE.Color();
const _m = new THREE.Matrix4();
const _q = new THREE.Quaternion();
const _e = new THREE.Euler();
const _p = new THREE.Vector3();
const _s = new THREE.Vector3();
const _v = new THREE.Vector3();
const ZERO = new THREE.Matrix4().makeScale(0, 0, 0);

function mat(x, y, z, sx, sy, sz, ry, rx, rz) {
  _e.set(rx || 0, ry || 0, rz || 0);
  _q.setFromEuler(_e);
  return _m.compose(_p.set(x, y, z), _q, _s.set(sx, sy, sz));
}
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
const smooth = (a) => { const k = clamp(a, 0, 1); return k * k * (3 - 2 * k); };
function lerpAngle(a, b, k) {
  let d = (b - a) % (Math.PI * 2);
  if (d > Math.PI) d -= Math.PI * 2;
  if (d < -Math.PI) d += Math.PI * 2;
  return a + d * k;
}

// ---------- geometry merging (vertex colours, one draw call per builder)
class Builder {
  constructor() { this.parts = []; this.n = 0; this.tint = null; }
  push(pos, nor, uv, color) {
    const cnt = pos.length / 3;
    _c.set(color);
    if (this.tint) _c.multiply(this.tint);
    const col = new Float32Array(cnt * 3);
    for (let i = 0; i < cnt; i++) { col[i * 3] = _c.r; col[i * 3 + 1] = _c.g; col[i * 3 + 2] = _c.b; }
    this.parts.push({ pos, nor, uv, col, cnt });
    this.n += cnt;
  }
  add(geo, color, m) {
    const g = geo.index ? geo.toNonIndexed() : geo.clone();
    if (m) g.applyMatrix4(m);
    const uv = g.getAttribute('uv');
    this.push(g.getAttribute('position').array, g.getAttribute('normal').array, uv ? uv.array : null, color);
    g.dispose();
  }
  // flat quad on the floor: pts = [x0,z0, x1,z1, x2,z2, x3,z3] in world px, uv v runs 0 -> 1 from edge 0-1 to 2-3
  quad(pts, y, color) {
    const P = (i) => [pts[i * 2] * K, y, pts[i * 2 + 1] * K];
    const v = [P(0), P(1), P(2), P(0), P(2), P(3)];
    const uvs = [0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1];
    this.push(new Float32Array(v.flat()), new Float32Array([0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0]), new Float32Array(uvs), color);
  }
  build() {
    if (!this.n) return null;
    const P = new Float32Array(this.n * 3);
    const N = new Float32Array(this.n * 3);
    const C = new Float32Array(this.n * 3);
    const U = new Float32Array(this.n * 2);
    let o = 0;
    this.parts.forEach((p) => {
      P.set(p.pos, o * 3); N.set(p.nor, o * 3); C.set(p.col, o * 3);
      if (p.uv) U.set(p.uv, o * 2);
      o += p.cnt;
    });
    const geo = new THREE.BufferGeometry();
    geo.setAttribute('position', new THREE.BufferAttribute(P, 3));
    geo.setAttribute('normal', new THREE.BufferAttribute(N, 3));
    geo.setAttribute('color', new THREE.BufferAttribute(C, 3));
    geo.setAttribute('uv', new THREE.BufferAttribute(U, 2));
    geo.computeBoundingSphere();
    this.parts = [];
    this.n = 0;
    return geo;
  }
}

// ---------- canvas textures
function canvasTex(w, h, draw, repeat) {
  const c = document.createElement('canvas');
  c.width = w;
  c.height = h;
  draw(c.getContext('2d'));
  const t = new THREE.CanvasTexture(c);
  t.colorSpace = THREE.SRGBColorSpace;
  if (repeat) { t.wrapS = THREE.RepeatWrapping; t.wrapT = THREE.RepeatWrapping; t.anisotropy = 4; }
  return t;
}
function floorTexture(kind, a, b) {
  return canvasTex(128, 128, (g) => {
    g.fillStyle = a;
    g.fillRect(0, 0, 128, 128);
    g.fillStyle = b;
    if (kind === 'wood') {
      for (let row = 0; row < 4; row++) {
        g.fillRect(0, row * 32 + 30, 128, 2);
        g.fillRect(row % 2 ? 64 : 0, row * 32, 2, 30);
        g.globalAlpha = 0.18;
        for (let k = 0; k < 3; k++) g.fillRect(Math.floor(h01(row * 17 + k) * 110), row * 32 + 8 + k * 7, 18 + Math.floor(h01(row * 5 + k) * 24), 1);
        g.globalAlpha = 1;
      }
    } else {
      g.fillRect(64, 0, 64, 64);
      g.fillRect(0, 64, 64, 64);
    }
  }, true);
}
function radialTexture() {
  return canvasTex(64, 64, (g) => {
    const gr = g.createRadialGradient(32, 32, 0, 32, 32, 32);
    gr.addColorStop(0, 'rgba(255,255,255,1)');
    gr.addColorStop(0.45, 'rgba(255,255,255,.45)');
    gr.addColorStop(1, 'rgba(255,255,255,0)');
    g.fillStyle = gr;
    g.fillRect(0, 0, 64, 64);
  });
}
function fadeTexture() {
  return canvasTex(4, 64, (g) => {
    const gr = g.createLinearGradient(0, 0, 0, 64);
    gr.addColorStop(0, 'rgba(255,255,255,0)');
    gr.addColorStop(1, 'rgba(255,255,255,1)');
    g.fillStyle = gr;
    g.fillRect(0, 0, 4, 64);
  });
}
// code lines on a dark screen; tinted per desk by the instance colour
function screenTexture() {
  return canvasTex(64, 64, (g) => {
    g.fillStyle = '#1e1e24';
    g.fillRect(0, 0, 64, 64);
    for (let i = 0; i < 16; i++) {
      g.fillStyle = i % 3 === 0 ? '#ffffff' : i % 3 === 1 ? '#c8c8c8' : '#9a9a9a';
      g.fillRect(4 + (i % 2) * 6, i * 4 + 1, 10 + Math.floor(h01(i * 31) * 40), 2);
    }
  }, true);
}

// ---------- shared shapes
function makeShapes() {
  return {
    box: new THREE.BoxGeometry(1, 1, 1),
    cyl: new THREE.CylinderGeometry(0.5, 0.5, 1, 12),
    pot: new THREE.CylinderGeometry(0.5, 0.38, 1, 10),
    cone: new THREE.ConeGeometry(0.5, 1, 6),
    ico: new THREE.IcosahedronGeometry(0.5, 0),
    sph: new THREE.SphereGeometry(0.5, 12, 8),
  };
}

export function createRenderer(canvas) {
  const S = makeShapes();
  const ubox = (b, x, y, z, w, h, d, color, ry) => b.add(S.box, color, mat(x, y, z, w, h, d, ry));
  // box over a px rect on the floor (x0, z0, w, d in world px), from height y0 (units) up by h
  const pbox = (b, x0, z0, w, d, y0, h, color) => b.add(S.box, color, mat((x0 + w / 2) * K, y0 + h / 2, (z0 + d / 2) * K, w * K, h, d * K));

  const renderer = new THREE.WebGLRenderer({ canvas, antialias: true, powerPreference: 'high-performance' });
  renderer.setClearColor(BG, 1);
  renderer.toneMapping = THREE.NoToneMapping;
  renderer.shadowMap.type = THREE.PCFSoftShadowMap;
  renderer.shadowMap.autoUpdate = false;

  const sc = new THREE.Scene();
  sc.background = new THREE.Color(BG);
  sc.fog = new THREE.Fog(BG, 40, 120);
  const camera = new THREE.PerspectiveCamera(FOV, 1, 0.3, 400);

  // Lambert divides irradiance by PI in this build, so intensities are ~PI-scaled
  const hemi = new THREE.HemisphereLight('#ffe6c2', '#3b3052', 1.6);
  const sun = new THREE.DirectionalLight('#ffd6a0', 2.6);
  sun.shadow.bias = -0.0006;
  sun.shadow.normalBias = 0.03;
  sc.add(hemi, sun, sun.target);

  // ---------- shared materials and textures (live for the whole renderer)
  const tex = {
    radial: radialTexture(),
    fade: fadeTexture(),
    screen: screenTexture(),
  };
  const furnMat = new THREE.MeshLambertMaterial({ vertexColors: true, flatShading: true });
  const glowMat = new THREE.MeshBasicMaterial({ vertexColors: true });
  const shaftMat = new THREE.MeshBasicMaterial({ map: tex.fade, vertexColors: true, transparent: true, blending: THREE.AdditiveBlending, depthWrite: false, fog: false, side: THREE.DoubleSide });
  const screenMat = new THREE.MeshBasicMaterial({ map: tex.screen });
  const haloMat = new THREE.MeshBasicMaterial({ map: tex.radial, transparent: true, blending: THREE.AdditiveBlending, depthWrite: false, fog: false });
  const arcadeMat = new THREE.MeshBasicMaterial({ color: '#2ad4a8' });
  const ledMat = new THREE.MeshBasicMaterial();
  const crownMat = new THREE.MeshLambertMaterial({ vertexColors: true, flatShading: true, emissive: '#4a3600' });
  const ringMat = new THREE.MeshBasicMaterial({ color: '#ffd23f', transparent: true, blending: THREE.AdditiveBlending, depthWrite: false, fog: false });
  // soft coloured light pools on the floor (one merged additive mesh per layout, no real lights)
  const poolMat = new THREE.MeshBasicMaterial({ map: tex.radial, vertexColors: true, transparent: true, blending: THREE.AdditiveBlending, depthWrite: false, fog: false, side: THREE.DoubleSide });
  const floorTex = new Map();
  const floorMats = new Map();
  // emergency flash over a room's floor: one pulsing red, shared by every flashing room
  const flashMat = new THREE.MeshBasicMaterial({ color: '#ff2a2a', transparent: true, opacity: 0.3, blending: THREE.AdditiveBlending, depthWrite: false, fog: false });

  // ---------- reusable pieces (instanced)
  const deskGeo = (() => {
    const b = new Builder();
    ubox(b, 0, 0.715, 0, 2.2, 0.06, 0.9, '#c98a4b');
    ubox(b, 0, 0.745, 0.44, 2.2, 0.012, 0.03, '#e3a868');
    [[-1, -1], [1, -1], [-1, 1], [1, 1]].forEach(([sx, sz]) => ubox(b, sx * 1.02, 0.34, sz * 0.36, 0.08, 0.68, 0.08, '#5c3a1e'));
    ubox(b, 0, 0.45, -0.38, 2.0, 0.42, 0.04, '#8e5a2e');
    ubox(b, 0, 0.82, -0.3, 0.1, 0.16, 0.06, '#1d1a2b');
    ubox(b, 0, 0.755, -0.27, 0.42, 0.025, 0.2, '#1d1a2b');
    ubox(b, 0, 1.22, -0.31, 1.24, 0.78, 0.06, '#1d1a2b');
    ubox(b, 0, 0.758, 0.2, 0.82, 0.03, 0.2, '#ece8df');
    ubox(b, 0.42, 0.752, 0.22, 0.12, 0.02, 0.16, '#d9d4c8');
    b.add(S.cyl, '#f4f1ea', mat(0.8, 0.81, 0.08, 0.13, 0.13, 0.13));
    ubox(b, -0.74, 0.748, 0.04, 0.3, 0.012, 0.38, '#ffffff');
    return b.build();
  })();
  const chairGeo = (() => {
    const b = new Builder();
    ubox(b, 0, 0.46, 0, 0.52, 0.08, 0.5, '#3d4456');
    ubox(b, 0, 0.84, 0.25, 0.5, 0.6, 0.07, '#566077');
    ubox(b, 0, 1.12, 0.25, 0.5, 0.04, 0.08, '#6a7590');
    b.add(S.cyl, '#2a2f3d', mat(0, 0.24, 0, 0.08, 0.42, 0.08));
    ubox(b, 0, 0.05, 0, 0.6, 0.05, 0.07, '#2a2f3d');
    ubox(b, 0, 0.05, 0, 0.07, 0.05, 0.6, '#2a2f3d');
    [[0.3, 0], [-0.3, 0], [0, 0.3], [0, -0.3]].forEach(([x, z]) => ubox(b, x, 0.025, z, 0.08, 0.05, 0.08, '#1d1a2b'));
    return b.build();
  })();
  const screenGeo = new THREE.PlaneGeometry(1.1, 0.66).translate(0, 1.22, -0.276);
  const haloGeo = new THREE.PlaneGeometry(3.2, 2.3).translate(0, 1.22, -0.25);
  const floorGlowGeo = new THREE.PlaneGeometry(3.4, 3.0).rotateX(-Math.PI / 2).translate(0, 0.012, 0.8);
  const ledGeo = new THREE.BoxGeometry(0.1, 0.07, 0.03);
  const arcadeScreenGeo = new THREE.PlaneGeometry(36 * K, 0.42);
  const ringGeo = new THREE.RingGeometry(0.42, 0.56, 40).rotateX(-Math.PI / 2);
  const robotGeo = (() => {
    const b = new Builder();
    b.add(S.cyl, '#e8edf3', mat(0, 0.07, 0, 0.7, 0.12, 0.7));
    b.add(S.cyl, '#9aa3b5', mat(0, 0.03, 0, 0.72, 0.04, 0.72));
    ubox(b, 0, 0.135, 0.12, 0.26, 0.02, 0.1, '#4cc9f0');
    return b.build();
  })();
  // 핑코 and 아카 (the usage-bar cats, same fur colours), facing +z; they run around busy rooms
  function catGeo(fur, ear) {
    const b = new Builder();
    ubox(b, 0, 0.22, 0, 0.26, 0.2, 0.5, fur);
    ubox(b, 0, 0.36, 0.3, 0.24, 0.22, 0.22, fur);
    ubox(b, -0.07, 0.5, 0.3, 0.06, 0.08, 0.06, ear);
    ubox(b, 0.07, 0.5, 0.3, 0.06, 0.08, 0.06, ear);
    ubox(b, -0.06, 0.38, 0.415, 0.04, 0.04, 0.01, '#1d1a2b');
    ubox(b, 0.06, 0.38, 0.415, 0.04, 0.04, 0.01, '#1d1a2b');
    b.add(S.box, fur, mat(0, 0.4, -0.32, 0.05, 0.05, 0.26, 0, -0.7));
    [[-0.08, -0.16], [0.08, -0.16], [-0.08, 0.16], [0.08, 0.16]].forEach(([x, z]) => ubox(b, x, 0.07, z, 0.06, 0.14, 0.06, fur));
    return b.build();
  }
  const catGeos = [catGeo('#ebc775', '#d9b35f'), catGeo('#db9e5c', '#c4864a')];

  // ---------- characters: one InstancedMesh per body part, posed through a dummy rig
  const charMat = new THREE.MeshLambertMaterial({ vertexColors: true, flatShading: true });
  const CG = (() => {
    const W = '#ffffff';
    const b = new Builder();
    const done = () => b.build();
    const g = {};
    ubox(b, 0, 0.31, 0, 0.48, 0.5, 0.28, W); ubox(b, 0, 0.04, 0, 0.5, 0.08, 0.3, '#a8a8a8'); ubox(b, 0, 0.55, 0.06, 0.24, 0.03, 0.18, '#d8d8d8'); g.torso = done();
    ubox(b, 0, 0.22, 0, 0.46, 0.44, 0.42, W); g.head = done();
    [-1, 1].forEach((s) => { ubox(b, s * 0.1, 0.22, 0.212, 0.07, 0.1, 0.02, '#1d1a2b'); ubox(b, s * 0.165, 0.13, 0.211, 0.07, 0.04, 0.02, '#ee9a9a'); });
    g.face = done();
    ubox(b, 0, 0.46, 0, 0.5, 0.1, 0.46, W); ubox(b, 0, 0.3, -0.2, 0.5, 0.34, 0.08, W); ubox(b, 0, 0.39, 0.2, 0.5, 0.08, 0.06, W);
    [-1, 1].forEach((s) => ubox(b, s * 0.235, 0.36, 0, 0.05, 0.16, 0.42, W));
    g.hair = done();
    ubox(b, 0, 0.08, -0.215, 0.52, 0.5, 0.09, W); [-1, 1].forEach((s) => ubox(b, s * 0.25, 0.16, -0.03, 0.05, 0.36, 0.3, W)); g.long = done();
    [[-0.14, 0], [0, 0.04], [0.14, 0]].forEach(([x, z]) => b.add(S.cone, W, mat(x, 0.6, z, 0.2, 0.22, 0.2))); g.spiky = done();
    b.add(S.sph, W, mat(0, 0.56, -0.1, 0.24, 0.22, 0.24)); g.bun = done();
    ubox(b, 0, 0.48, 0, 0.52, 0.12, 0.48, W); ubox(b, 0, 0.43, 0.3, 0.5, 0.03, 0.2, '#c8c8c8'); g.cap = done();
    ubox(b, 0, 0.5, 0, 0.52, 0.18, 0.48, W); ubox(b, 0, 0.42, 0, 0.53, 0.05, 0.49, '#d4d4d4'); b.add(S.sph, W, mat(0, 0.64, 0, 0.13, 0.13, 0.13)); g.beanie = done();
    const gold = '#ffd23f';
    ubox(b, 0, 0.55, 0.2, 0.46, 0.1, 0.03, gold); ubox(b, 0, 0.55, -0.2, 0.46, 0.1, 0.03, gold);
    [-1, 1].forEach((s) => ubox(b, s * 0.215, 0.55, 0, 0.03, 0.1, 0.43, gold));
    [[-0.2, 0.2], [0.2, 0.2], [-0.2, -0.2], [0.2, -0.2], [0, 0.2], [0, -0.2]].forEach(([x, z]) => b.add(S.cone, gold, mat(x, 0.66, z, 0.08, 0.14, 0.08)));
    ubox(b, 0, 0.55, 0.218, 0.09, 0.06, 0.02, '#e5484d');
    g.crown = done();
    ubox(b, 0, -0.17, 0, 0.13, 0.36, 0.15, W); g.sleeve = done();
    ubox(b, 0, -0.41, 0, 0.11, 0.12, 0.12, W); g.hand = done();
    ubox(b, 0, -0.27, 0, 0.17, 0.54, 0.19, '#3a3550'); ubox(b, 0, -0.6, 0.03, 0.18, 0.1, 0.26, '#211c2c'); g.leg = done();
    return g;
  })();
  const PART_NAMES = ['torso', 'head', 'face', 'hair', 'long', 'spiky', 'bun', 'cap', 'beanie', 'crown', 'sleeve', 'hand', 'leg'];
  const PAIRED = { sleeve: true, hand: true, leg: true };
  const charGroup = new THREE.Group();
  sc.add(charGroup);
  let cap = 0;
  const parts = {};
  function ensureCapacity(n) {
    if (n <= cap) return;
    const next = Math.max(16, cap * 2, n);
    PART_NAMES.forEach((name) => {
      if (parts[name]) { charGroup.remove(parts[name]); parts[name].dispose(); }
      const per = PAIRED[name] ? 2 : 1;
      const m = new THREE.InstancedMesh(CG[name], name === 'crown' ? crownMat : charMat, next * per);
      m.instanceMatrix.setUsage(THREE.DynamicDrawUsage);
      m.setColorAt(0, WHITE);
      m.count = 0;
      m.castShadow = true;
      m.frustumCulled = false;
      m.userData.per = per;
      parts[name] = m;
      charGroup.add(m);
    });
    cap = next;
  }
  ensureCapacity(16);
  const pickMeshes = () => [parts.torso, parts.head, parts.hair, parts.leg, parts.sleeve];

  const rig = new THREE.Object3D();
  const body = new THREE.Object3D();
  const head = new THREE.Object3D();
  const armL = new THREE.Object3D();
  const armR = new THREE.Object3D();
  const legL = new THREE.Object3D();
  const legR = new THREE.Object3D();
  rig.add(body, legL, legR);
  body.add(head, armL, armR);
  head.position.y = 0.56;
  armL.position.set(-0.315, 0.52, 0);
  armR.position.set(0.315, 0.52, 0);

  const ring = new THREE.Mesh(ringGeo, ringMat);
  ring.visible = false;
  ring.renderOrder = 2;
  sc.add(ring);

  // ---------- state
  let layout = null;             // per-layout objects
  let builtVersion = -1;
  let dirty = true;
  let disposed = false;
  let vw = 0;
  let vh = 0;
  let narrow = false;
  let shadowsOn = false;
  let qualityDrop = false;
  let lastNow = performance.now();
  let lastRender = 0;
  let lastSel = '';
  let lastSig = '';
  let frameAcc = 0;
  let frameN = 0;
  let userCam = false;
  let fitNarrow = null;
  let firstPerson = false;
  let focusId = null;            // room picked in the office tabs (frameRoom)
  const track = new Map();       // agent id -> { x, z, yaw, goal, seed, look }
  const labels = new Map();      // agent id -> { sprite, key, w, h, off }
  let labelRects = [];
  let instAgents = [];
  let sitBusy = false;           // a sit-down / stand-up blend is still running
  let anchors = [];

  const cam = { yaw: -0.42, pitch: 0.92, dist: 30, tx: 0, tz: 0 };
  const goal = { yaw: -0.42, pitch: 0.92, dist: 30, tx: 0, tz: 0 };
  let distMin = 4;
  let distMax = 120;
  let bounds = { x0: 0, z0: 0, x1: 10, z1: 10 };
  const lowEnd = (navigator.hardwareConcurrency || 8) <= 4 || (navigator.deviceMemory || 8) <= 4;
  const coarse = window.matchMedia('(pointer: coarse)');

  // ---------- layout build
  function floorMat(key, look, dark) {
    const k = key + (dark ? ':d' : '');
    if (floorMats.has(k)) return floorMats.get(k);
    if (!floorTex.has(key)) floorTex.set(key, floorTexture(look[0], look[1], look[2]));
    const m = new THREE.MeshLambertMaterial({ map: floorTex.get(key), color: dark ? DARK : WHITE });
    floorMats.set(k, m);
    return m;
  }
  function floor(L, key, look, period, x0, z0, w, d, dark) {
    if (w <= 0 || d <= 0) return;
    const geo = new THREE.PlaneGeometry(w * K, d * K).rotateX(-Math.PI / 2).translate((x0 + w / 2) * K, 0, (z0 + d / 2) * K);
    const uv = geo.getAttribute('uv');
    for (let i = 0; i < uv.count; i++) uv.setXY(i, uv.getX(i) * w / period, uv.getY(i) * d / period);
    const mesh = new THREE.Mesh(geo, floorMat(key, look, dark));
    mesh.receiveShadow = true;
    mesh.matrixAutoUpdate = false;
    L.group.add(mesh);
    L.geos.push(geo);
  }

  function plant(b, x, z, s) {
    s = s || 1;
    b.add(S.pot, '#b4643c', mat(x * K, 0.17 * s, z * K, 0.4 * s, 0.34 * s, 0.4 * s));
    b.add(S.cyl, '#d07a4e', mat(x * K, 0.35 * s, z * K, 0.46 * s, 0.05 * s, 0.46 * s));
    b.add(S.ico, '#5cc26a', mat(x * K, 0.62 * s, z * K, 0.58 * s, 0.5 * s, 0.58 * s));
    b.add(S.ico, '#3f9b4f', mat(x * K + 0.14 * s, 0.86 * s, z * K - 0.04 * s, 0.4 * s, 0.4 * s, 0.4 * s, 0.6));
    b.add(S.ico, '#5cc26a', mat(x * K - 0.13 * s, 0.8 * s, z * K + 0.08 * s, 0.36 * s, 0.36 * s, 0.36 * s, 1.1));
    b.add(S.ico, '#3f9b4f', mat(x * K, 1.06 * s, z * K, 0.28 * s, 0.32 * s, 0.28 * s, 0.3));
  }

  function walls(L, r, wa, wb) {
    const { b } = L;
    const { x, y, w, h } = r;
    pbox(b, x - 10, y + 36, w + 20, h - 36 + 10, -0.32, 0.31, '#4a3d5e');
    pbox(b, x - 8, y + 40, w + 16, 8, 0, 1.5, wa);
    pbox(b, x, y + 48, w, 1.5, 0, 0.58, wb);
    pbox(b, x, y + 48, w, 2.5, 0, 0.1, '#6b4b3a');
    pbox(b, x - 8, y + 39, w + 16, 10, 1.5, 0.06, '#8a6550');
    pbox(b, x - 8, y + 48, 8, h - 48, 0, 0.9, wa);
    pbox(b, x - 9, y + 48, 10, h - 48, 0.9, 0.05, '#8a6550');
    pbox(b, x + w, y + 48, 8, h - 48, 0, 0.9, wa);
    pbox(b, x + w - 1, y + 48, 10, h - 48, 0.9, 0.05, '#8a6550');
    pbox(b, x - 8, y + h, w + 16, 8, 0, 0.28, wa);
    pbox(b, x - 9, y + h - 1, w + 18, 10, 0.28, 0.04, '#8a6550');
  }

  function windowAt(L, r, x0, ww, online) {
    const { b, glow, shaft } = L;
    const z = r.y + 48;
    pbox(b, x0 - 5, z, ww + 10, 3, 0.5, 0.84, '#5c4636');
    pbox(glow, x0, z + 3, ww, 0.6, 0.56, 0.72, online ? '#8fd3ff' : '#1c2452');
    if (online) {
      pbox(glow, x0, z + 3.4, ww, 0.4, 1.0, 0.28, '#b5e3ff');
      pbox(glow, x0 + 10, z + 3.6, 16, 0.3, 0.82, 0.06, '#ffffff');
    } else {
      pbox(glow, x0 + ww * 0.25, z + 3.6, 7, 0.3, 1.02, 0.12, '#f4f1c9');
    }
    pbox(b, x0 + ww / 2 - 1.5, z + 3, 3, 1.5, 0.56, 0.72, '#5c4636');
    pbox(b, x0, z + 3, ww, 1.5, 0.89, 0.04, '#5c4636');
    pbox(b, x0 - 7, z, ww + 14, 7, 0.47, 0.05, '#7a5a44');
    if (online) shaft.quad([x0 + ww, z + 4, x0, z + 4, x0 + 50, z + 190, x0 + ww + 50, z + 190], 0.014, '#6a5a3a');
  }

  function pool(L, cx, cz, rpx, color) {
    L.pool.quad([cx - rpx, cz - rpx, cx + rpx, cz - rpx, cx + rpx, cz + rpx, cx - rpx, cz + rpx], 0.03, color);
  }

  function deskAt(L, dx, dy, agentId, online, small) {
    L.desks.push({ dx, dy, agentId, online, small });
    L.chairs.push({ x: dx + 44, z: dy + 66 - CHAIR_PULL, online });
  }

  function plaque(L, r, info) {
    const c = document.createElement('canvas');
    const g = c.getContext('2d');
    const P = painter(g);
    const nm = P.fit(r.name, Math.max(40, r.w - 120), 15, 800);
    const tw = Math.ceil(P.measure(nm, 15, 800));
    const iw = info ? Math.ceil(P.measure(info, 11, 700)) + 16 : 0;
    const w = tw + iw + 46 + 24;
    const h = 36;
    c.width = w * LS;
    c.height = h * LS;
    g.setTransform(LS, 0, 0, LS, 0, 0);
    P.plaque(12, 2, r.name, info, !r.online, r.w);
    const sp = spriteFrom(L, c, true);
    // big enough to read from the default camera; never wider than the room
    const pk = Math.min(1.9, (r.w - 16) / w);
    sp.scale.set(w * K * pk, h * K * pk, 1);
    sp.position.set((r.x + 8) * K + w * K * pk / 2, 1.55 + h * K * pk * 0.5, (r.y + 44) * K);
    sp.userData.roomId = r.id;   // the camera fit keeps this room's plate on screen
    L.plaques.push(sp);   // name tags keep off the plates
  }

  function textSprite(L, draw, w, h, worldScale) {
    const c = document.createElement('canvas');
    c.width = w * LS;
    c.height = h * LS;
    const g = c.getContext('2d');
    g.setTransform(LS, 0, 0, LS, 0, 0);
    draw(painter(g));
    const sp = spriteFrom(L, c, true);
    sp.scale.set(w * K * worldScale, h * K * worldScale, 1);
    return sp;
  }

  function spriteFrom(L, c, depthTest) {
    const t = new THREE.CanvasTexture(c);
    t.colorSpace = THREE.SRGBColorSpace;
    t.minFilter = THREE.LinearFilter;
    t.generateMipmaps = false;
    const m = new THREE.SpriteMaterial({ map: t, transparent: true, depthWrite: false, depthTest, fog: false });
    const sp = new THREE.Sprite(m);
    L.group.add(sp);
    L.texs.push(t);
    L.mats.push(m);
    return sp;
  }

  function offlineMarks(L, r, zx, zy) {
    const z = textSprite(L, (P) => P.zzz(6, 46, 0), 64, 60, 1.4);
    z.position.set(zx * K, 1.4, zy * K);
    z.userData.baseY = 1.4;
    L.zzz.push(z);
    if (r.error) {
      const e = textSprite(L, (P) => P.txt(P.fit(r.error, r.w - 140, 11, 700), 4, 10, 11, '#aab4e6', 'left', 700), Math.min(r.w - 120, 300), 20, 1.2);
      e.position.set((r.x + 20) * K + e.scale.x / 2, 0.35, (r.y + r.h - 18) * K);
    }
  }

  function buildWork(L, r) {
    const { b, glow, shaft } = L;
    const { x, y, w, h } = r;
    const off = !r.online;
    const lo = r.lounge;
    const f = r.furn;
    b.tint = glow.tint = off ? DARK : null;
    const wood = ['wood', '#d9a86c', '#c08f55'];
    const teal = ['check', '#5fb3a6', '#57a89b'];
    if (!r.narrow) {
      floor(L, 'wood', wood, 128, x, y + 48, 624, h - 48, off);
      floor(L, 'teal', teal, 48, lo.x, y + 48, lo.w, h - 48, off);
    } else {
      floor(L, 'wood', wood, 128, x, y + 48, w, lo.y - (y + 48), off);
      floor(L, 'teal', teal, 48, x, lo.y, w, lo.h, off);
    }
    walls(L, r, '#efe2c6', '#e6d6b5');
    if (!r.narrow) {
      [160, 290, 420].forEach((wx) => windowAt(L, r, x + wx, 90, r.online));
      pbox(b, x + 850, y + 48, 52, 1.5, 0.7, 0.6, '#1d1a2b');
      pbox(b, x + 852, y + 48, 48, 2.2, 0.73, 0.54, '#ff6fa1');
      pbox(b, x + 858, y + 48, 12, 2.8, 1.0, 0.2, '#ffd23f');
      pbox(b, x + 876, y + 48, 18, 2.8, 1.05, 0.05, '#ffffff');
      pbox(b, x + 876, y + 48, 12, 2.8, 0.95, 0.05, '#ffffff');
      const top = r.doorY - 44;
      const bot = r.doorY + 40;
      pbox(b, x + 622, y + 48, 10, top - (y + 48), 0, 0.9, '#7a5a44');
      pbox(b, x + 621, y + 48, 12, top - (y + 48), 0.9, 0.05, '#9a7a60');
      pbox(b, x + 622, bot, 10, y + h - bot, 0, 0.9, '#7a5a44');
      pbox(b, x + 621, bot, 12, y + h - bot, 0.9, 0.05, '#9a7a60');
      plant(b, x + 648, top + 12, 0.7);
      plant(b, x + 648, y + h - 16, 0.7);
    } else {
      [200, 300].forEach((wx) => windowAt(L, r, x + wx, 80, r.online));
      pbox(b, x, lo.y - 6, r.aisleX - 36 - x, 10, 0, 0.9, '#7a5a44');
      pbox(b, x, lo.y - 7, r.aisleX - 36 - x, 12, 0.9, 0.05, '#9a7a60');
    }
    if (r.rug) {
      const g = r.rug;
      pbox(b, g.x, g.y, g.w, g.h, 0, 0.018, '#b8323c');
      pbox(b, g.x + 6, g.y + 6, g.w - 12, g.h - 12, 0, 0.022, '#d94c4c');
      pbox(b, g.x + 6, g.y + 12, g.w - 12, 2, 0, 0.026, '#f2c14e');
      pbox(b, g.x + 6, g.y + g.h - 14, g.w - 12, 2, 0, 0.026, '#f2c14e');
    }
    // bottom of the desk area: bookshelf, printer, kanban
    const by = r.bottom.y;
    pbox(b, x + 24, by + 58, 110, 24, 0, 1.5, '#6b4423');
    const cs = ['#e5484d', '#3fa37a', '#2f6fd6', '#f2c14e', '#a77bd6', '#ff8c69'];
    let k = Math.floor(x + by) * 977;
    for (let s = 0; s < 2; s++) {
      pbox(b, x + 28, by + 81.5, 102, 1.2, 0.1 + s * 0.7, 0.6, '#3a2414');
      let bx = x + 30;
      while (bx < x + 124) {
        const bw = 5 + Math.floor(h01(k++) * 6);
        const bh = 0.36 + h01(k++) * 0.2;
        pbox(b, bx, by + 79, bw, 4, 0.12 + s * 0.7, bh, cs[Math.floor(h01(k++) * cs.length)]);
        bx += bw + 1;
      }
    }
    pbox(b, x + 156, by + 60, 60, 24, 0, 0.55, '#d9dde6');
    pbox(b, x + 156, by + 60, 60, 24, 0.55, 0.05, '#f1f3f8');
    pbox(b, x + 166, by + 62, 40, 12, 0.6, 0.02, '#ffffff');
    pbox(glow, x + 204, by + 84, 6, 0.6, 0.42, 0.05, '#5fd068');
    if (!r.narrow) {
      const kx = x + 370;
      pbox(b, kx + 8, by + 94, 4, 4, 0, 0.5, '#5c4636');
      pbox(b, kx + 188, by + 94, 4, 4, 0, 0.5, '#5c4636');
      pbox(b, kx, by + 92, 200, 4, 0.5, 1.45, '#1d1a2b');
      pbox(b, kx + 3, by + 96, 194, 0.8, 0.54, 1.37, '#f3efe4');
      const hc = ['#8aa0b8', '#3fbf5f', '#f29a2e'];
      const ns = ['#fff07a', '#ffc4d6', '#bdf0c4', '#c4dcff'];
      const cw = Math.floor((200 - 16) / 3);
      for (let c = 0; c < 3; c++) {
        pbox(b, kx + 8 + c * cw, by + 96.4, cw - 8, 0.8, 1.72, 0.08, hc[c]);
        const n = [4, 3, 2][c];
        for (let i = 0; i < n; i++) {
          pbox(b, kx + 10 + c * cw + (i % 2) * Math.floor(cw * 0.42), by + 96.6, Math.floor(cw * 0.36), 0.8, 1.38 - Math.floor(i / 2) * 0.36, 0.26, ns[(c + i) % 4]);
        }
      }
      plant(b, x + 592, by + 140);
    } else {
      plant(b, x + 242, by + 96, 0.9);
    }
    // lounge
    const ct = f.counter;
    pbox(b, ct.x, ct.y + 10, ct.w, 30, 0, 0.9, '#8e6a48');
    pbox(b, ct.x - 2, ct.y + 8, ct.w + 4, 34, 0.9, 0.06, '#f6ead2');
    pbox(b, ct.x + 12, ct.y + 14, 28, 20, 0.96, 0.52, '#3b3f4c');
    pbox(glow, ct.x + 16, ct.y + 34, 20, 0.6, 1.3, 0.09, '#ff9a3c');
    pbox(b, ct.x + 22, ct.y + 26, 8, 8, 0.96, 0.1, '#ffffff');
    pbox(b, ct.x + 54, ct.y + 20, 14, 14, 0.96, 0.16, '#ffffff');
    pbox(b, ct.x + 80, ct.y + 18, 22, 16, 0.96, 0.22, '#f2c14e');
    if (ct.w >= 150) pbox(b, ct.x + 118, ct.y + 16, 30, 18, 0.96, 0.26, '#7fc8f8');
    const co = f.cooler;
    pbox(b, co.x, co.y + 38, 26, 22, 0, 1.0, '#e8edf3');
    pbox(glow, co.x + 3, co.y + 40, 20, 18, 1.0, 0.5, '#7fc8f8');
    pbox(b, co.x + 5, co.y + 60, 6, 1.5, 0.72, 0.06, '#3a8de0');
    pbox(b, co.x + 14, co.y + 60, 6, 1.5, 0.72, 0.06, '#e5484d');
    const so = f.sofa;
    pbox(b, so.x - 8, so.y + 2, 204, 48, 0.06, 0.22, '#a8432f');
    pbox(b, so.x + 6, so.y + 14, 176, 36, 0.28, 0.15, '#d9705a');
    pbox(b, so.x + 92, so.y + 14, 2, 36, 0.28, 0.155, '#c0533f');
    pbox(b, so.x - 8, so.y, 204, 15, 0.06, 0.88, '#c0533f');
    pbox(b, so.x - 8, so.y, 14, 50, 0.06, 0.58, '#a8432f');
    pbox(b, so.x + 182, so.y, 14, 50, 0.06, 0.58, '#a8432f');
    [[so.x - 4, so.y + 4], [so.x + 188, so.y + 4], [so.x - 4, so.y + 44], [so.x + 188, so.y + 44]].forEach(([lx, lz]) => pbox(b, lx, lz, 4, 4, 0, 0.06, '#5c3a1e'));
    const tb = f.table;
    pbox(b, tb.x, tb.y + 10, 110, 34, 0.4, 0.06, '#8e5a2e');
    [[tb.x + 4, tb.y + 14], [tb.x + 100, tb.y + 14], [tb.x + 4, tb.y + 38], [tb.x + 100, tb.y + 38]].forEach(([lx, lz]) => pbox(b, lx, lz, 5, 5, 0, 0.4, '#5c3a1e'));
    b.add(S.cyl, '#ffffff', mat((tb.x + 18) * K, 0.52, (tb.y + 24) * K, 0.16, 0.14, 0.16));
    pbox(glow, tb.x + 60, tb.y + 20, 26, 14, 0.46, 0.02, '#4cc9f0');
    const ar = f.arcade;
    pbox(b, ar.x, ar.y + 60, 48, 28, 0, 1.75, '#6b5bd2');
    pbox(b, ar.x, ar.y + 60, 48, 28, 1.75, 0.06, '#8a7ce6');
    pbox(b, ar.x - 1, ar.y + 87, 50, 12, 0.86, 0.1, '#ff6fa1');
    pbox(b, ar.x + 10, ar.y + 90, 4, 4, 0.96, 0.08, '#e5484d');
    pbox(b, ar.x + 30, ar.y + 92, 4, 4, 0.96, 0.04, '#ffd23f');
    pbox(b, ar.x + 36, ar.y + 92, 4, 4, 0.96, 0.04, '#4cc9f0');
    pbox(glow, ar.x + 2, ar.y + 88, 44, 0.6, 1.52, 0.18, off ? '#3a3152' : '#ffd23f');
    L.arcades.push({ x: (ar.x + 24) * K, z: (ar.y + 88.6) * K });
    f.beanbags.forEach((bb) => {
      b.add(S.sph, bb.c, mat(bb.x * K, 0.2, bb.y * K, 0.95, 0.42, 0.85));
      b.add(S.sph, bb.c, mat(bb.x * K - 0.08, 0.36, bb.y * K - 0.12, 0.5, 0.22, 0.45));
    });
    f.plants.forEach((p) => plant(b, p.x, p.y, p.s));
    // two floor lamps beside the sofa
    [[so.x - 26, so.y + 12], [so.x + 214, so.y + 12]].forEach(([lx, lz]) => {
      b.add(S.cyl, '#2a2438', mat(lx * K, 0.03, lz * K, 0.36, 0.06, 0.36));
      b.add(S.cyl, '#3b3550', mat(lx * K, 0.78, lz * K, 0.05, 1.5, 0.05));
      glow.add(S.pot, off ? '#4a4258' : '#ffd89a', mat(lx * K, 1.58, lz * K, 0.44, 0.3, 0.44, 0, Math.PI));
      if (!r.online) return;
      pool(L, lx, lz, 120, '#6a4818');
    });
    if (r.online) {
      // warm ceiling-light pools over the desk area, coloured pools around lounge props
      const deskBottom = r.narrow ? lo.y - 10 : y + h;
      const deskRight = r.narrow ? x + w : x + 610;
      // sparse grid, little overlap: additive quads are fill-rate bound on weak GPUs
      for (let pz = y + 170; pz < deskBottom - 40; pz += 240) {
        for (let px = x + 130; px < deskRight - 40; px += 260) pool(L, px, pz, 125, '#45321a');
      }
      pool(L, so.x + 94, so.y + 64, 180, '#4a3318');
      pool(L, ar.x + 24, ar.y + 112, 95, '#4a1a52');
      pool(L, co.x + 13, co.y + 74, 60, '#123a4c');
      pool(L, ct.x + 26, ct.y + 58, 70, '#4a2a0c');
    }
    r.desks.forEach((d) => deskAt(L, d.dx, d.dy, d.agentId, r.online, false));
    plaque(L, r, r.online ? r.agentIds.length + '명' : '소등');
    if (off) offlineMarks(L, r, r.x + r.w - 90, r.y + 120);
  }

  const SMALL_LOOK = {
    mac: ['#dcd3c2', '#d2c8b6', ['wood', '#c9a27a', '#b08a62'], 128],
    windows: ['#e3eef7', '#d6e5f1', ['check', '#f1ece2', '#e7e0d2'], 48],
    linux: ['#7d8797', '#737d8d', ['check', '#9aa3b5', '#8f98aa'], 40],
  };

  function buildSmall(L, r) {
    const { b, glow, shaft } = L;
    const { x, y, w, h } = r;
    const off = !r.online;
    const look = SMALL_LOOK[r.kind] || SMALL_LOOK.mac;
    b.tint = glow.tint = off ? DARK : null;
    floor(L, 'small-' + r.kind, look[2], look[3], x, y + 48, w, h - 48, off);
    walls(L, r, look[0], look[1]);
    if (r.kind !== 'linux') windowAt(L, r, x + 240, 90, r.online);
    if (r.kind === 'linux') {
      [24, 92, 160, 228].forEach((dx, i) => {
        pbox(b, x + dx, y + 136, 56, 28, 0, 2.1, '#2c3140');
        pbox(b, x + dx + 4, y + 164, 48, 1, 0.1, 1.9, '#1d212c');
        for (let s = 0; s < 7; s++) {
          pbox(b, x + dx + 6, y + 164.5, 44, 1, 0.22 + s * 0.25, 0.17, '#353b4d');
          L.leds.push({ x: (x + dx + 42) * K, y: 0.3 + s * 0.25, z: (y + 165.8) * K, seed: (i + 1) * 53 + s * 11, slot: s, online: r.online });
        }
      });
      pbox(b, x + 320, y + 92, 64, 30, 0, 0.95, '#d9dde6');
      pbox(b, x + 324, y + 122, 56, 0.8, 0.7, 0.06, '#9aa3b5');
      pbox(b, x + 324, y + 122, 56, 0.8, 0.55, 0.06, '#9aa3b5');
      pbox(b, x + 40, y + 180, 230, 22, 0.7, 0.06, '#2c3140');
      [[x + 44, y + 184], [x + 262, y + 184], [x + 44, y + 196], [x + 262, y + 196]].forEach(([lx, lz]) => pbox(b, lx, lz, 4, 4, 0, 0.7, '#2c3140'));
    } else if (r.kind === 'windows') {
      deskAt(L, x + 32, y + 112, null, r.online, true);
      plant(b, x + 372, y + 230, 1.1);
      plant(b, x + 160, y + 126, 0.8);
      if (r.online) L.robots.push({ cx: (x + 230) * K, cz: (y + 176) * K });
    } else {
      deskAt(L, x + 32, y + 122, null, r.online, true);
      deskAt(L, x + 140, y + 122, null, r.online, true);
      plant(b, x + 372, y + 230);
    }
    if (r.kind !== 'linux') {
      if (off) shaft.quad([x + 327, y + 52, x + 243, y + 52, x + 220, y + h - 4, x + 360, y + h - 4], 0.014, '#28345e');
      else if (r.kind === 'windows') shaft.quad([x + 330, y + 52, x + 240, y + 52, x + 280, y + h - 22, x + 370, y + h - 22], 0.014, '#6a5a3a');
    }
    if (!off) {
      if (r.kind === 'linux') pool(L, x + 150, y + 190, 170, '#0d3a2c');
      else if (r.kind === 'windows') pool(L, x + 290, y + 150, 140, '#4a3a1c');
      else pool(L, x + 150, y + 170, 150, '#3a2a14');
    }
    plaque(L, r, off ? '소등' : '비어 있음');
    if (off) offlineMarks(L, r, x + w - 70, y + h - 60);
  }

  // ---------- resource status per room: a board, a red floor flash, two running cats
  const RES_SCALE = 1.4;
  const RES_H = 22;
  const RES_COLOR = { ok: '#c8f0d0', bad: '#ffd27a', severe: '#ff7a7a' };
  function resourcePieces(L, r) {
    const cw = Math.max(80, Math.floor((r.w - 40) / RES_SCALE));
    const c = document.createElement('canvas');
    c.width = cw * LS;
    c.height = RES_H * LS;
    const g = c.getContext('2d');
    g.setTransform(LS, 0, 0, LS, 0, 0);
    const board = spriteFrom(L, c, true);
    board.scale.set(cw * K * RES_SCALE, RES_H * K * RES_SCALE, 1);
    board.position.set((r.x + r.w - 20) * K - board.scale.x / 2, 0.45, (r.y + r.h - 16) * K);
    board.visible = false;
    const fd = r.h - 48;
    const flashGeo = new THREE.PlaneGeometry(r.w * K, fd * K).rotateX(-Math.PI / 2)
      .translate((r.x + r.w / 2) * K, 0.02, (r.y + 48 + fd / 2) * K);
    L.geos.push(flashGeo);
    const flash = new THREE.Mesh(flashGeo, flashMat);
    flash.visible = false;
    L.group.add(flash);
    const cats = catGeos.map((geo) => {
      const m = new THREE.Mesh(geo, furnMat);
      m.castShadow = true;
      m.visible = false;
      L.group.add(m);
      return m;
    });
    L.res.push({ r, g, cw, board, flash, cats, key: '' });
  }

  function updateResources(scene, t, reduced) {
    const L = layout;
    if (!L) return;
    const all = scene.resources instanceof Map ? scene.resources : new Map();
    flashMat.opacity = reduced ? 0.28 : 0.1 + 0.32 * Math.abs(Math.sin(t * 4));
    L.res.forEach((p) => {
      const res = all.get(p.r.id) || null;
      const line = resourceLine(res);
      const key = line ? line + '|' + res.level : '';
      if (key !== p.key) {
        p.key = key;
        p.board.visible = !!line;
        if (line) {
          const P = painter(p.g);
          p.g.clearRect(0, 0, p.cw, RES_H);
          const text = P.fit(line, p.cw - 16, 12, 800);
          const tw = Math.ceil(P.measure(text, 12, 800)) + 14;
          P.R(p.cw - tw, 0, tw, RES_H, res.severe ? 'rgba(90,8,12,0.86)' : 'rgba(20,16,32,0.8)');
          P.txt(text, p.cw - 7, RES_H / 2, 12, RES_COLOR[res.level] || RES_COLOR.ok, 'right', 800);
          p.board.material.map.needsUpdate = true;
        }
      }
      p.flash.visible = !!(res && res.severe);
      const hot = isHot(res);
      p.cats.forEach((m, i) => {
        m.visible = hot;
        if (!hot) return;
        const at = catPath(p.r, reduced ? 0 : t * 1.6, i * 0.5);
        m.position.set(at.x * K, reduced ? 0 : Math.abs(Math.sin(t * 14 + i)) * 0.07, at.z * K);
        m.rotation.y = at.yaw;
      });
    });
  }

  // what makes the resource pieces move (flash, cats) and what changes the boards
  function resourceState(scene) {
    let moving = false;
    let key = '';
    if (scene.resources instanceof Map) {
      scene.resources.forEach((res, id) => {
        if (res.severe || isHot(res)) moving = true;
        key += '|' + id + ':' + resourceLine(res) + res.level;
      });
    }
    return { moving, key };
  }

  function clearLayout() {
    if (!layout) return;
    sc.remove(layout.group);
    layout.geos.forEach((g) => g.dispose());
    layout.texs.forEach((t) => t.dispose());
    layout.mats.forEach((m) => m.dispose());
    layout.inst.forEach((m) => m.dispose());
    layout = null;
  }

  function rebuild(scene) {
    clearLayout();
    builtVersion = scene.layoutVersion;
    const L = {
      group: new THREE.Group(), geos: [], texs: [], mats: [], inst: [],
      b: new Builder(), glow: new Builder(), shaft: new Builder(), pool: new Builder(),
      desks: [], chairs: [], leds: [], arcades: [], robots: [], zzz: [], plaques: [], res: [],
    };
    let x0 = Infinity; let z0 = Infinity; let x1 = -Infinity; let z1 = -Infinity;
    scene.rooms.forEach((r) => {
      if (r.x === undefined) return;
      if (r.work) buildWork(L, r); else buildSmall(L, r);
      x0 = Math.min(x0, r.x - 10); z0 = Math.min(z0, r.y + 36);
      x1 = Math.max(x1, r.x + r.w + 10); z1 = Math.max(z1, r.y + r.h + 10);
    });
    if (!isFinite(x0)) { x0 = 0; z0 = 0; x1 = scene.W || 400; z1 = scene.H || 300; }
    bounds = { x0, z0, x1, z1 };
    const addStatic = (geo, material, shadows) => {
      if (!geo) return;
      const m = new THREE.Mesh(geo, material);
      m.matrixAutoUpdate = false;
      if (shadows) { m.castShadow = true; m.receiveShadow = true; }
      L.group.add(m);
      L.geos.push(geo);
    };
    addStatic(L.b.build(), furnMat, true);
    addStatic(L.glow.build(), glowMat, false);
    addStatic(L.shaft.build(), shaftMat, false);
    addStatic(L.pool.build(), poolMat, false);

    // desks, chairs, screens, glows: instanced
    const nd = L.desks.length;
    const inst = (geo, material, n, shadow) => {
      const m = new THREE.InstancedMesh(geo, material, Math.max(1, n));
      m.count = n;
      m.setColorAt(0, WHITE);
      if (shadow) { m.castShadow = true; m.receiveShadow = true; }
      L.group.add(m);
      L.inst.push(m);
      return m;
    };
    L.deskMesh = inst(deskGeo, furnMat, nd, true);
    L.screenMesh = inst(screenGeo, screenMat, nd, false);
    L.haloMesh = inst(haloGeo, haloMat, nd, false);
    L.floorGlow = inst(floorGlowGeo, haloMat, nd, false);
    L.chairMesh = inst(chairGeo, furnMat, L.chairs.length, true);
    L.desks.forEach((d, i) => {
      const m = mat((d.dx + 44) * K, 0, (d.dy + 14) * K, 1, 1, 1);
      L.deskMesh.setMatrixAt(i, m);
      L.screenMesh.setMatrixAt(i, m);
      L.haloMesh.setMatrixAt(i, m);
      L.floorGlow.setMatrixAt(i, m);
      L.deskMesh.setColorAt(i, d.online ? WHITE : DARK);
    });
    L.chairs.forEach((c, i) => {
      L.chairMesh.setMatrixAt(i, mat(c.x * K, 0, c.z * K, 1, 1, 1));
      L.chairMesh.setColorAt(i, c.online ? WHITE : DARK);
    });
    [L.deskMesh, L.chairMesh].forEach((m) => { m.computeBoundingSphere(); m.instanceColor.needsUpdate = true; });
    [L.screenMesh, L.haloMesh, L.floorGlow].forEach((m) => m.computeBoundingSphere());
    L.ledMesh = inst(ledGeo, ledMat, L.leds.length, false);
    L.leds.forEach((l, i) => L.ledMesh.setMatrixAt(i, mat(l.x, l.y, l.z, 1, 1, 1)));
    L.ledMesh.computeBoundingSphere();
    L.arcades.forEach((a) => {
      const m = new THREE.Mesh(arcadeScreenGeo, arcadeMat);
      m.position.set(a.x, 1.24, a.z);
      L.group.add(m);
    });
    L.robots.forEach((rb) => {
      rb.mesh = new THREE.Mesh(robotGeo, furnMat);
      rb.mesh.castShadow = true;
      L.group.add(rb.mesh);
    });
    scene.rooms.forEach((r) => { if (r.x !== undefined) resourcePieces(L, r); });
    sc.add(L.group);
    layout = L;

    // sun + shadow frustum around the whole office
    const cx = (x0 + x1) / 2 * K;
    const cz = (z0 + z1) / 2 * K;
    const half = Math.hypot(x1 - x0, z1 - z0) / 2 * K + 2;
    sun.position.set(cx - 18, 34, cz + 14);
    sun.target.position.set(cx, 0, cz);
    sun.target.updateMatrixWorld();
    const sc2 = sun.shadow.camera;
    sc2.left = -half; sc2.right = half; sc2.top = half; sc2.bottom = -half;
    sc2.near = 1; sc2.far = 120;
    sc2.updateProjectionMatrix();
    renderer.shadowMap.needsUpdate = true;
    labels.forEach((lb) => { lb.key = ''; });
    if (!userCam || fitNarrow !== narrow) fitCamera();
    dirty = true;
  }

  // ---------- camera
  function frameRect() {
    if (layout) {
      // the picked office (frameRoom); phone without a pick: the first work room (top of the strip)
      const rooms = sceneRef ? sceneRef.rooms.filter((r) => r.x !== undefined) : [];
      const pick = rooms.find((r) => r.id === focusId) || (narrow ? rooms.find((r) => r.work) || rooms[0] : null);
      if (pick) return { id: pick.id, x0: pick.x - 10, z0: pick.y + 36, x1: pick.x + pick.w + 10, z1: pick.y + Math.min(pick.h, 900) + 10 };
    }
    return bounds;
  }
  function placeCamera(c) {
    const me = sceneRef && sceneRef.player;
    if (firstPerson && me) {
      // eye height of the player; drag up/down tilts the view a little
      const ex = me.pos.x * K;
      const ez = me.pos.y * K;
      const tilt = (c.pitch - 0.32) * 0.5;
      camera.position.set(ex, 1.45, ez);
      camera.lookAt(ex - Math.sin(c.yaw) * Math.cos(tilt), 1.45 - Math.sin(tilt), ez - Math.cos(c.yaw) * Math.cos(tilt));
      camera.updateMatrixWorld();
      return;
    }
    const cp = Math.cos(c.pitch);
    camera.position.set(c.tx + c.dist * cp * Math.sin(c.yaw), 0.6 + c.dist * Math.sin(c.pitch), c.tz + c.dist * cp * Math.cos(c.yaw));
    camera.lookAt(c.tx, 0.6, c.tz);
    camera.updateMatrixWorld();
  }
  // smooth: only the goal moves and the camera glides there (stepCamera); else it jumps
  function fitCamera(smooth) {
    if (firstPerson) { placeCamera(cam); dirty = true; return; } // the eye stays with the player
    const r = frameRect();
    const tx = (r.x0 + r.x1) / 2 * K;
    const tz = (r.z0 + r.z1) / 2 * K;
    const c = { yaw: narrow ? -0.24 : -0.3, pitch: narrow ? 1.0 : 0.95, dist: 30, tx, tz };
    const pts = [];
    [r.x0, r.x1].forEach((x) => [r.z0, r.z1].forEach((z) => [0, 1.6].forEach((y) => pts.push([x * K, y, z * K]))));
    // the room's name plate stands above the back wall: its corners must fit too (or a phone cuts the name)
    (layout ? layout.plaques : []).forEach((sp) => {
      if (r.id !== undefined && sp.userData.roomId !== r.id) return;
      const p = sp.position;
      const hw = sp.scale.x / 2;
      const hh = sp.scale.y / 2;
      [-hw, hw].forEach((dx) => [-hh, hh].forEach((dy) => pts.push([p.x + dx, p.y + dy, p.z])));
    });
    // projected bounds of the office in NDC for the current camera
    const ndcBox = () => {
      const b = { x0: Infinity, x1: -Infinity, y0: Infinity, y1: -Infinity, behind: false };
      pts.forEach((p) => {
        _v.set(p[0], p[1], p[2]).project(camera);
        if (_v.z >= 1) b.behind = true;
        b.x0 = Math.min(b.x0, _v.x); b.x1 = Math.max(b.x1, _v.x);
        b.y0 = Math.min(b.y0, _v.y); b.y1 = Math.max(b.y1, _v.y);
      });
      return b;
    };
    // tight fit: binary-search the distance, then re-centre the target on the projected box; repeat
    let hi = 400;
    for (let round = 0; round < 4; round++) {
      let lo = 2;
      hi = 400;
      for (let i = 0; i < 24; i++) {
        c.dist = (lo + hi) / 2;
        placeCamera(c);
        const b = ndcBox();
        const ok = !b.behind && b.x1 - b.x0 <= 1.96 && b.y1 - b.y0 <= 1.92;
        if (ok) hi = c.dist; else lo = c.dist;
      }
      c.dist = hi;
      placeCamera(c);
      const b = ndcBox();
      const s = c.dist * Math.tan(FOV * Math.PI / 360);   // world units per NDC unit at the target
      const ox = (b.x0 + b.x1) / 2 * s * camera.aspect;
      // phone: pin the room's top edge near the canvas top (the canvas runs past the fold); PC: centre
      const my = narrow ? b.y1 - 0.94 : (b.y0 + b.y1) / 2;
      const oy = my * s / Math.max(0.35, Math.sin(c.pitch));
      const sy = Math.sin(c.yaw);
      const cy = Math.cos(c.yaw);
      // move the target toward the box centre: screen right = (cy, -sy), screen up ~ forward (-sy, -cy)
      c.tx += cy * ox - sy * oy;
      c.tz += -sy * ox - cy * oy;
    }
    placeCamera(c);
    if (!smooth) Object.assign(cam, c);
    Object.assign(goal, c);
    distMin = Math.max(3, hi * 0.2);
    distMax = hi * (narrow ? 3 : 1.8);
    fitNarrow = narrow;
    userCam = false;
    placeCamera(cam);
    dirty = true;
  }
  function stepCamera(dt, reduced) {
    const k = reduced ? 1 : 1 - Math.exp(-dt * 12);
    let moving = false;
    ['yaw', 'pitch', 'dist', 'tx', 'tz'].forEach((key) => {
      const d = goal[key] - cam[key];
      const eps = key === 'dist' ? cam.dist * 2e-4 : 2e-4;
      if (Math.abs(d) > eps) { cam[key] += d * k; moving = true; } else cam[key] = goal[key];
    });
    const me = sceneRef && sceneRef.player;
    const meMoving = firstPerson && me && me.mode === 'walk';
    if (moving || meMoving) placeCamera(cam);
    const fd = firstPerson ? 14 : cam.dist;
    sc.fog.near = fd * 0.95;
    sc.fog.far = fd * 2.7;
    return moving || !!meMoving;
  }

  // ---------- input: drag rotate, right/shift drag or two fingers pan, mouse wheel zoom (no pinch zoom)
  const pointers = new Map();
  let gesture = null;
  let lastDrag = false;
  let pinch = null;
  function unitsPerPx() { return cam.dist * 2 * Math.tan(FOV * Math.PI / 360) / Math.max(1, vh); }
  function panBy(dx, dy) {
    const s = unitsPerPx();
    const sy = Math.sin(cam.yaw);
    const cy = Math.cos(cam.yaw);
    const fp = 1 / Math.max(0.35, Math.sin(cam.pitch));
    goal.tx = clamp(goal.tx - cy * dx * s - sy * dy * s * fp, bounds.x0 * K, bounds.x1 * K);
    goal.tz = clamp(goal.tz + sy * dx * s - cy * dy * s * fp, bounds.z0 * K, bounds.z1 * K);
  }
  function zoomBy(f) { goal.dist = clamp(goal.dist * f, distMin, distMax); }
  function twoFinger() {
    const [a, b] = [...pointers.values()];
    return { d: Math.hypot(a.x - b.x, a.y - b.y), x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 };
  }
  function onDown(e) {
    if (e.pointerType === 'mouse' && e.button !== 0 && e.button !== 2) return;
    try { canvas.setPointerCapture(e.pointerId); } catch (err) { /* capture is optional */ }
    pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
    if (pointers.size === 1) {
      gesture = { moved: 0, pan: e.button === 2 || e.shiftKey || e.ctrlKey || e.metaKey, slop: e.pointerType === 'mouse' ? 5 : 9 };
      lastDrag = false;
    } else if (pointers.size === 2) {
      if (gesture) gesture.moved = 99;
      pinch = twoFinger();
    }
  }
  function onMove(e) {
    const p = pointers.get(e.pointerId);
    if (!p || !gesture) return;
    const dx = e.clientX - p.x;
    const dy = e.clientY - p.y;
    p.x = e.clientX;
    p.y = e.clientY;
    if (pointers.size === 1) {
      gesture.moved += Math.abs(dx) + Math.abs(dy);
      if (gesture.moved < gesture.slop) return;
      if (gesture.pan) panBy(dx, dy);
      else {
        goal.yaw -= dx * 0.0065;
        goal.pitch = clamp(goal.pitch + dy * 0.0045, 0.32, 1.4);
      }
      userCam = true;
    } else if (pointers.size === 2 && pinch) {
      const now = twoFinger();   // two fingers pan only; pinch never zooms
      panBy(now.x - pinch.x, now.y - pinch.y);
      pinch = now;
      userCam = true;
    }
  }
  function onUp(e) {
    if (!pointers.has(e.pointerId)) return;
    pointers.delete(e.pointerId);
    if (pointers.size < 2) pinch = null;
    if (pointers.size === 0 && gesture) {
      lastDrag = gesture.moved >= gesture.slop;
      gesture = null;
    }
  }
  function onWheel(e) {
    e.preventDefault();
    const f = wheelZoomFactor(e);   // ctrl+wheel = trackpad pinch -> 1
    if (f === 1) return;
    zoomBy(f);
    userCam = true;
  }
  function onContext(e) { e.preventDefault(); }
  function onResize() { if (vw) setViewport(vw); }
  function onLost(e) { e.preventDefault(); }
  function onRestored() { builtVersion = -1; dirty = true; }
  canvas.addEventListener('pointerdown', onDown);
  canvas.addEventListener('pointermove', onMove);
  canvas.addEventListener('pointerup', onUp);
  canvas.addEventListener('pointercancel', onUp);
  canvas.addEventListener('wheel', onWheel, { passive: false });
  canvas.addEventListener('contextmenu', onContext);
  canvas.addEventListener('webglcontextlost', onLost);
  canvas.addEventListener('webglcontextrestored', onRestored);
  window.addEventListener('resize', onResize);

  // ---------- viewport
  function applyQuality() {
    const phone = vw <= 620 || coarse.matches;
    const want = !phone && !lowEnd && !qualityDrop;
    const pr = Math.min(window.devicePixelRatio || 1, qualityDrop ? 1 : phone ? 1.5 : 2);
    renderer.setPixelRatio(pr);
    if (want !== shadowsOn) {
      shadowsOn = want;
      renderer.shadowMap.enabled = want;
      sun.castShadow = want;
      if (want) {
        sun.shadow.mapSize.set(2048, 2048);
        if (sun.shadow.map) { sun.shadow.map.dispose(); sun.shadow.map = null; }
      }
      sc.traverse((o) => { if (o.material) o.material.needsUpdate = true; });
      renderer.shadowMap.needsUpdate = true;
    }
  }
  function setViewport(cssW, isNarrow) {
    if (typeof isNarrow === 'boolean') narrow = isNarrow;
    vw = Math.max(200, Math.round(cssW));
    const top = canvas.getBoundingClientRect().top + window.scrollY;
    vh = Math.round(clamp(window.innerHeight - top - 14, 320, 1400));
    applyQuality();
    renderer.setSize(vw, vh, true);
    camera.aspect = vw / vh;
    camera.updateProjectionMatrix();
    if (layout && (!userCam || fitNarrow !== narrow)) fitCamera();
    else placeCamera(cam);
    dirty = true;
  }

  // ---------- labels (canvas sprites, constant pixel size, decluttered on screen)
  function labelCanvas(name, st, quest) {
    const c = document.createElement('canvas');
    const g = c.getContext('2d');
    const P = painter(g);
    const nm = P.fit(name, 110, 11, 700);
    const tw = Math.ceil(P.measure(nm, 11, 700)) + 22;
    const w = 28 + tw + (quest ? 24 : 2);
    c.width = w * LS;
    c.height = LBL_H * LS;
    g.setTransform(LS, 0, 0, LS, 0, 0);
    P.badge(14, 13, st, false);
    P.tagBox({ x: 28, y: 4.5, w: tw, h: 17 }, nm, st);
    if (quest) P.scroll(28 + tw + 12, 13, 1);
    return { c, w };
  }
  function labelFor(ag, st, quest) {
    let lb = labels.get(ag.id);
    const key = ag.name + '|' + st + '|' + (quest ? 1 : 0);
    if (lb && lb.key === key) return lb;
    const { c, w } = labelCanvas(ag.name, st, quest);
    if (!lb) {
      const t = new THREE.CanvasTexture(c);
      const m = new THREE.SpriteMaterial({ map: t, transparent: true, depthTest: false, depthWrite: false, fog: false, sizeAttenuation: false });
      lb = { sprite: new THREE.Sprite(m), key, w, off: 0 };
      lb.sprite.renderOrder = 10;
      sc.add(lb.sprite);
      labels.set(ag.id, lb);
    } else {
      lb.sprite.material.map.dispose();
      lb.sprite.material.map = new THREE.CanvasTexture(c);
      lb.sprite.material.needsUpdate = true;
    }
    const t = lb.sprite.material.map;
    t.colorSpace = THREE.SRGBColorSpace;
    t.minFilter = THREE.LinearFilter;
    t.generateMipmaps = false;
    lb.key = key;
    lb.w = w;
    return lb;
  }
  const OFFS = [[0, 0], [0, -1], [0, 1], [-0.5, 0], [0.5, 0], [0, -2], [-1, -1], [1, -1], [0, 2], [0, -3]];
  // screen-space px rect of a world point set
  function screenBox(pts) {
    const b = { x0: Infinity, y0: Infinity, x1: -Infinity, y1: -Infinity };
    pts.forEach((p) => {
      _v.set(p[0], p[1], p[2]).project(camera);
      const sx = (_v.x + 1) / 2 * vw;
      const sy = (1 - _v.y) / 2 * vh;
      b.x0 = Math.min(b.x0, sx); b.x1 = Math.max(b.x1, sx);
      b.y0 = Math.min(b.y0, sy); b.y1 = Math.max(b.y1, sy);
    });
    return b;
  }
  // room plates on screen: obstacles for name tags
  function plateRects() {
    if (!layout) return [];
    const m = camera.matrixWorld.elements;
    const rx = m[0]; const ry = m[1]; const rz = m[2];
    const ux = m[4]; const uy = m[5]; const uz = m[6];
    return layout.plaques.map((sp) => {
      const p = sp.position;
      const hw = sp.scale.x / 2;
      const hh = sp.scale.y / 2;
      const b = screenBox([-1, 1].flatMap((i) => [-1, 1].map((j) => [
        p.x + rx * hw * i + ux * hh * j, p.y + ry * hw * i + uy * hh * j, p.z + rz * hw * i + uz * hh * j])));
      return { x: b.x0, y: b.y0, w: b.x1 - b.x0, h: b.y1 - b.y0 };
    });
  }
  function placeLabels() {
    const k = 2 * Math.tan(FOV * Math.PI / 360) / Math.max(1, vh);
    const placed = plateRects();
    const roomBox = new Map();
    const boxFor = (ag) => {
      const r = sceneRef && sceneRef.roomById.get(ag.roomId);
      if (!r || r.x === undefined) return null;
      if (!roomBox.has(r.id)) {
        const xs = [r.x * K, (r.x + r.w) * K];
        const zs = [(r.y + 36) * K, (r.y + r.h) * K];
        const b = screenBox(xs.flatMap((x) => zs.flatMap((z) => [[x, 0, z], [x, 1.2, z]])));
        // the back wall's top edge on screen: tags must not rise above it
        const a = screenBox([[xs[0], 1.2, zs[0]]]);
        const c = screenBox([[xs[1], 1.2, zs[0]]]);
        b.top = [a.x0, a.y0, c.x0, c.y0];
        roomBox.set(r.id, b);
      }
      return roomBox.get(r.id);
    };
    labelRects = [];
    const list = anchors.slice().sort((a, b) => b.sy - a.sy);
    list.forEach((an) => {
      const lb = an.lb;
      const sp = lb.sprite;
      sp.visible = an.visible;
      if (!an.visible) return;
      sp.position.set(an.x, an.y, an.z);
      sp.scale.set(lb.w * k, LBL_H * k, 1);
      sp.material.opacity = an.alpha;
      const w = lb.w;
      const h = LBL_H;
      const bx = boxFor(an.ag);
      // keep the tag inside its room's screen box (when the box is wide/tall enough)
      const clampIn = (c) => {
        if (!bx) return c;
        if (bx.x1 - bx.x0 > w) c.x = clamp(c.x, bx.x0, bx.x1 - w);
        if (bx.y1 - bx.y0 > h) {
          const [ax, ay, cx, cy] = bx.top;
          const t = Math.abs(cx - ax) > 1 ? clamp((c.x + w / 2 - ax) / (cx - ax), 0, 1) : 0;
          c.y = clamp(c.y, Math.max(bx.y0, ay + (cy - ay) * t), bx.y1 - h);
        }
        return c;
      };
      const overlaps = (r) => placed.some((p) => r.x < p.x + p.w + 3 && p.x < r.x + r.w + 3 && r.y < p.y + p.h + 1 && p.y < r.y + r.h + 1);
      const order = [lb.off].concat(OFFS.map((_, i) => i).filter((i) => i !== lb.off));
      let rect = null;
      let oi = 0;
      for (const i of order) {
        const o = OFFS[i];
        const c = clampIn({ x: an.sx - w / 2 + o[0] * w, y: an.sy - h + o[1] * (h + 1), w, h });
        if (!overlaps(c)) { rect = c; oi = i; break; }
      }
      if (!rect) { oi = 0; rect = clampIn({ x: an.sx - w / 2, y: an.sy - h, w, h }); }
      lb.off = oi;
      placed.push(rect);
      // the sprite sits at the anchor; center shifts the quad onto rect
      // (center.x > 0.5 moves it left, center.y > 0 moves it down on screen)
      sp.center.set(0.5 - (rect.x - (an.sx - w / 2)) / w, (rect.y - (an.sy - h)) / h);
      labelRects.push({ x: rect.x, y: rect.y, w, h, ag: an.ag });
    });
  }

  // ---------- per-frame updates
  function agentColors(tr, ag, dark) {
    if (tr.persona === ag.persona && tr.unk === (ag.state === 'unknown') && tr.dark === dark) return tr.cols;
    const p = ag.persona;
    const cols = {
      skin: new THREE.Color(SKINS[p.sk] || SKINS[0]),
      shirt: new THREE.Color(p.sh),
      hair: new THREE.Color(p.hc),
      hat: new THREE.Color(p.hat || '#ffffff'),
      white: new THREE.Color(1, 1, 1),
    };
    const unk = ag.state === 'unknown';
    Object.values(cols).forEach((c) => {
      if (unk) c.lerp(GRAY, 0.6).multiplyScalar(0.75);
      if (dark) c.multiply(DARK);
    });
    tr.persona = ag.persona;
    tr.unk = unk;
    tr.dark = dark;
    tr.cols = cols;
    return cols;
  }

  function poseAgent(ag, tr, t, reduced) {
    body.rotation.set(0, 0, 0);
    head.rotation.set(0, 0, 0);
    armL.rotation.set(0, 0, 0);
    armR.rotation.set(0, 0, 0);
    legL.rotation.set(0, 0, 0);
    legR.rotation.set(0, 0, 0);
    let px = ag.pos.x;
    let pz = ag.pos.y;
    let yaw = tr.yaw;
    let hip = 0.66;
    const sd = tr.seed;
    const anim = reduced ? 0 : 1;
    // 0 = standing where the 2D sim puts the agent, 1 = fully seated on the 3D chair
    const k = smooth(tr.sit || 0);
    if (ag.mode === 'desk' && ag.desk) {
      // the 3D chair sits CHAIR_PULL px closer to the desk than the 2D seat: glide into it
      tr.seatDx = ag.desk.chairX - ag.pos.x;
      tr.seatDz = ag.desk.chairY - CHAIR_PULL - ag.pos.y;
      px += tr.seatDx * k;
      pz += tr.seatDz * k;
      tr.goal = Math.PI;
      hip = 0.66 - 0.16 * k;
      legL.rotation.x = legR.rotation.x = -1.45 * k;
      const typing = ag.state === 'busy' && k > 0.98 ? anim : 0;
      armL.rotation.x = -1.08 * k + typing * Math.sin(t * 14 + sd) * 0.09;
      armR.rotation.x = -1.08 * k + typing * Math.sin(t * 14 + sd + 2) * 0.09;
      head.rotation.x = typing ? -0.08 + Math.sin(t * 1.3 + sd) * 0.03 : 0.04;
      if (ag.state === 'blocked') {
        armR.rotation.x = -2.6;
        armR.rotation.z = -0.35 + Math.sin(t * 6 + sd) * 0.12 * anim;
        head.rotation.z = 0.12;
      } else if (ag.state === 'alert') {
        armL.rotation.x = armR.rotation.x = -2.75;
        armL.rotation.z = 0.35;
        armR.rotation.z = -0.35;
        body.rotation.z = Math.sin(t * 28) * 0.035 * anim;
      } else if (ag.state === 'unknown') {
        head.rotation.x = 0.35;
        body.rotation.x = 0.12;
      }
      if (reduced) tr.yaw = tr.goal;
      yaw = tr.yaw;                 // turns toward the desk instead of snapping
    } else if (ag.mode === 'sofa') {
      yaw = 0;
      hip = 0.46;
      pz -= 4;
      legL.rotation.x = legR.rotation.x = -1.4;
      armL.rotation.x = armR.rotation.x = -0.5;
      armL.rotation.z = -0.12;
      armR.rotation.z = 0.12;
      body.rotation.x = -0.12;
      head.rotation.x = Math.sin(t * 0.6 + sd) * 0.06 * anim;
      head.rotation.y = Math.sin(t * 0.25 + sd) * 0.3 * anim;
      tr.yaw = tr.goal = yaw;
    } else if (ag.mode === 'walk' && !reduced) {
      const s = Math.sin(ag.walkPhase);
      legL.rotation.x = s * 0.6;
      legR.rotation.x = -s * 0.6;
      armL.rotation.x = -s * 0.5;
      armR.rotation.x = s * 0.5;
      hip += Math.abs(Math.cos(ag.walkPhase)) * 0.05;
    } else {
      armL.rotation.z = -0.06;
      armR.rotation.z = 0.06;
      hip += Math.sin(t * 2 + sd) * 0.006 * anim;
      head.rotation.y = Math.sin(t * 0.5 + sd) * 0.4 * anim;
    }
    if (!(ag.mode === 'desk' && ag.desk) && k > 0 && tr.seatDx !== undefined) {
      // standing up: slide back out of the 3D chair
      px += tr.seatDx * k;
      pz += tr.seatDz * k;
    }
    rig.position.set(px * K, 0, pz * K);
    rig.rotation.y = yaw;
    rig.scale.setScalar(Math.max(0.001, smooth(ag.alpha)));
    body.position.y = hip;
    legL.position.set(-0.11, hip, 0);
    legR.position.set(0.11, hip, 0);
    rig.updateMatrixWorld(true);
    return hip;
  }

  function updateAgents(scene, t, dt, reduced) {
    const list = [];
    const darkRoom = new Set();
    sitBusy = false;
    scene.agents.forEach((ag) => {
      if (ag.alpha <= 0.01 || ag.mode === 'new') return;
      const r = scene.roomById.get(ag.roomId);
      if (!r || !r.work || r.x === undefined) return;
      if (!r.online) darkRoom.add(ag.id);
      list.push(ag);
    });
    // the owner's 「나」: any room with a layout; hidden in first person (the camera is its eyes)
    const me = scene.player;
    const meRoom = me && scene.roomById.get(me.roomId);
    if (me && !firstPerson && meRoom && meRoom.x !== undefined) list.push(me);
    ensureCapacity(list.length);
    instAgents = list;
    anchors = [];
    const sel = scene.selectedId;
    ring.visible = false;
    list.forEach((ag, i) => {
      let tr = track.get(ag.id);
      if (!tr) {
        tr = { x: ag.pos.x, z: ag.pos.y, yaw: 0, goal: 0, seed: (hash32(ag.id) % 1000) / 100, idleAt: 0 };
        track.set(ag.id, tr);
      }
      const dx = ag.pos.x - tr.x;
      const dz = ag.pos.y - tr.z;
      if (ag.mode === 'walk' && dx * dx + dz * dz > 0.0004) tr.goal = Math.atan2(dx, dz);
      else if (ag.mode === 'loiter' && t - tr.idleAt > 7) {
        tr.idleAt = t;
        tr.goal = (h01(Math.floor(t) + tr.seed * 100) - 0.5) * 2.4;
      }
      tr.x = ag.pos.x;
      tr.z = ag.pos.y;
      tr.yaw = reduced ? tr.goal : lerpAngle(tr.yaw, tr.goal, Math.min(1, dt * 9));
      // seat blend: ~0.35 s to sit down or stand up; agents already seated on load start seated
      const sitGoal = ag.mode === 'desk' && ag.desk ? 1 : 0;
      if (tr.sit === undefined) tr.sit = sitGoal;
      if (reduced) tr.sit = sitGoal;
      else if (tr.sit !== sitGoal) {
        tr.sit = sitGoal ? Math.min(1, tr.sit + dt * 2.8) : Math.max(0, tr.sit - dt * 2.8);
        sitBusy = true;
      }
      const hip = poseAgent(ag, tr, t, reduced);
      const cols = agentColors(tr, ag, darkRoom.has(ag.id));
      const p = ag.persona;
      const set = (name, idx, bone, color, show) => {
        const m = parts[name];
        m.setMatrixAt(idx, show === false ? ZERO : bone.matrixWorld);
        m.setColorAt(idx, color);
      };
      set('torso', i, body, cols.shirt);
      set('head', i, head, cols.skin);
      set('face', i, head, cols.white);
      set('hair', i, head, cols.hair);
      set('long', i, head, cols.hair, p.hs === 'long');
      set('spiky', i, head, cols.hair, p.hs === 'spiky' && !p.hat && !p.crown);
      set('bun', i, head, cols.hair, p.hs === 'bun' && !p.hat);
      set('cap', i, head, cols.hat, p.hatT === 'cap');
      set('beanie', i, head, cols.hat, p.hatT === 'beanie');
      set('crown', i, head, cols.white, !!p.crown);
      set('sleeve', i * 2, armL, cols.shirt);
      set('sleeve', i * 2 + 1, armR, cols.shirt);
      set('hand', i * 2, armL, cols.skin);
      set('hand', i * 2 + 1, armR, cols.skin);
      set('leg', i * 2, legL, cols.white);
      set('leg', i * 2 + 1, legR, cols.white);
      const sc1 = rig.scale.x;
      const topY = (hip + 0.56 + 0.5 + (p.crown ? 0.2 : 0.04)) * sc1 + 0.12;
      const st = ag.mode === 'sofa' ? 'rest' : BADGE_KEY[ag.state] || 'unk';
      const lb = labelFor(ag, st, questsFor(scene, ag) > 0);
      _v.set(rig.position.x, topY, rig.position.z).project(camera);
      const visible = _v.z < 1 && Math.abs(_v.x) < 1.3 && Math.abs(_v.y) < 1.3;
      anchors.push({
        ag, lb, x: rig.position.x, y: topY, z: rig.position.z, alpha: clamp(ag.alpha, 0, 1), visible,
        sx: (_v.x + 1) / 2 * vw, sy: (1 - _v.y) / 2 * vh,
      });
      if (sel === ag.id) {
        ring.visible = true;
        ring.position.set(rig.position.x, 0.03, rig.position.z);
        const pulse = reduced ? 1 : 1 + Math.sin(t * 5) * 0.08;
        ring.scale.setScalar(pulse);
        ringMat.opacity = reduced ? 0.9 : 0.75 + Math.sin(t * 5) * 0.2;
      }
    });
    PART_NAMES.forEach((name) => {
      const m = parts[name];
      m.count = list.length * m.userData.per;
      m.instanceMatrix.needsUpdate = true;
      if (m.instanceColor) m.instanceColor.needsUpdate = true;
    });
    // drop labels and tracks of people who left
    labels.forEach((lb, id) => {
      if (!list.some((a) => a.id === id)) {
        sc.remove(lb.sprite);
        lb.sprite.material.map.dispose();
        lb.sprite.material.dispose();
        labels.delete(id);
      }
    });
    track.forEach((_, id) => { if (!scene.agents.has(id) && !(me && me.id === id)) track.delete(id); });
  }

  function updateDesks(scene, t, reduced) {
    const L = layout;
    if (!L || !L.desks.length) return;
    const pulse = reduced ? 1 : 0.55 + 0.45 * Math.abs(Math.sin(t * 5));
    L.desks.forEach((d, i) => {
      let k = d.online ? 'off' : 'sleep';
      if (!d.small) {
        const ag = d.agentId ? scene.agents.get(d.agentId) : null;
        const sit = ag && ag.alpha > 0.01 && ag.mode === 'desk' && !ag.removing;
        k = sit ? SCREEN[ag.state] || 'off' : 'sleep';
        if (!d.online) k = sit ? 'off' : 'sleep';
      }
      const s = SCREEN_RGB[k];
      const gl = GLOW_RGB[k];
      const p = k === 'err' ? pulse : 1;
      L.screenMesh.setColorAt(i, _c.setRGB(s[0] * p, s[1] * p, s[2] * p));
      L.haloMesh.setColorAt(i, _c.setRGB(gl[0] * p, gl[1] * p, gl[2] * p));
      L.floorGlow.setColorAt(i, _c.setRGB(gl[0] * p * 0.8, gl[1] * p * 0.8, gl[2] * p * 0.8));
    });
    L.screenMesh.instanceColor.needsUpdate = true;
    L.haloMesh.instanceColor.needsUpdate = true;
    L.floorGlow.instanceColor.needsUpdate = true;
    tex.screen.offset.y = reduced ? 0 : Math.floor(t * 3) / 16;
  }

  function updateAmbient(t, reduced) {
    const L = layout;
    if (!L) return;
    const tt = reduced ? 0 : t;
    arcadeMat.color.setHSL((tt * 0.07) % 1, 0.7, 0.5);
    if (L.leds.length) {
      L.leds.forEach((l, i) => {
        if (!l.online) { L.ledMesh.setColorAt(i, _c.set('#1a2230')); return; }
        const blink = h01(l.seed + Math.floor(tt * (1.5 + (l.slot % 3) * 0.7)));
        L.ledMesh.setColorAt(i, _c.set(blink < 0.75 ? '#5fffa0' : '#4cc9f0'));
      });
      L.ledMesh.instanceColor.needsUpdate = true;
    }
    L.robots.forEach((rb) => {
      const a = tt * 0.5;
      rb.mesh.position.set(rb.cx + Math.cos(a) * 70 * K, 0, rb.cz + Math.sin(a) * 28 * K);
      rb.mesh.rotation.y = -a;
    });
    L.zzz.forEach((z, i) => { z.position.y = z.userData.baseY + Math.sin(tt * 1.6 + i) * 0.08; });
  }

  let sceneRef = null;
  let lastMeKey = '';

  // ---------- player camera hooks (used by the page)
  function setFirstPerson(on) {
    firstPerson = !!on;
    userCam = true;
    if (firstPerson) { goal.pitch = cam.pitch = 0.4; }
    else { goal.pitch = 0.95; goal.dist = clamp(goal.dist, distMin, distMax); }
    placeCamera(cam);
    dirty = true;
  }
  // third person: glide the camera so a world px point (the player) sits in the middle of the
  // part of the canvas that is on screen (on a phone the canvas can run past the fold)
  function follow(x, z) {
    if (firstPerson || !bounds || !vw) return;
    const rc = canvas.getBoundingClientRect();
    const top = Math.max(rc.top, 0);
    const bottom = Math.min(rc.bottom, window.innerHeight);
    if (bottom <= top) return;
    placeCamera(cam);
    _v.set(x * K, 0.6, z * K).project(camera);
    const dx = vw / 2 - (_v.x + 1) / 2 * vw;
    const dy = (top + bottom) / 2 - rc.top - (1 - _v.y) / 2 * vh;
    // same screen-to-ground mapping as panBy, measured from the current camera (no build-up)
    const s = unitsPerPx();
    const sy = Math.sin(cam.yaw);
    const cy = Math.cos(cam.yaw);
    const fp = 1 / Math.max(0.35, Math.sin(cam.pitch));
    goal.tx = clamp(cam.tx - cy * dx * s - sy * dy * s * fp, bounds.x0 * K, bounds.x1 * K);
    goal.tz = clamp(cam.tz + sy * dx * s - cy * dy * s * fp, bounds.z0 * K, bounds.z1 * K);
    userCam = true;
  }
  // office picker: frame that room (third person glides there; first person keeps the eye on the player)
  function frameRoom(id) {
    focusId = typeof id === 'string' ? id : null;
    if (!layout || !vw) return;   // the first build fits to it
    const me = sceneRef && sceneRef.player;
    const r = sceneRef && sceneRef.roomById.get(focusId);
    if (firstPerson && me && r && r.x !== undefined) {
      // turn the eye toward the desk side of the room (not into the wall next to the door)
      const lx = r.x + r.w * (r.narrow || !r.work ? 0.5 : 0.3);
      const lz = r.y + 48 + (r.h - 48) * 0.3;
      const yaw = Math.atan2(me.pos.x - lx, me.pos.y - lz);
      let d = (yaw - cam.yaw) % (Math.PI * 2);
      if (d > Math.PI) d -= Math.PI * 2;
      if (d < -Math.PI) d += Math.PI * 2;
      goal.yaw = cam.yaw + d;
      dirty = true;
      return;
    }
    fitCamera(true);
  }
  // CSS px (relative to the canvas) just above a person's name tag, for speech bubbles
  function screenPos(ag) {
    const an = anchors.find((a) => a.ag === ag);
    if (!an || !an.visible) return null;
    return { x: an.sx, y: an.sy - LBL_H - 2 };
  }

  function draw(scene) {
    if (disposed || document.hidden || !vw) return;
    sceneRef = scene;
    const now = performance.now();
    const dt = Math.min(0.1, Math.max(0, (now - lastNow) / 1000));
    lastNow = now;
    const reduced = !!scene.reducedMotion;
    if (scene.layoutVersion !== builtVersion) rebuild(scene);
    const camMoving = stepCamera(dt, reduced);
    let moving = false;
    let ambient = !!(layout && (layout.arcades.length || layout.leds.length || layout.robots.length || layout.zzz.length));
    const resNow = resourceState(scene);
    if (resNow.moving) ambient = true;
    let sig = (scene.selectedId || '') + resNow.key;
    scene.agents.forEach((ag) => {
      if (ag.mode === 'walk' || (ag.alpha > 0.01 && ag.alpha < 0.999)) moving = true;
      if (ag.mode === 'desk' || ag.mode === 'loiter' || ag.mode === 'sofa') ambient = true;
      sig += '|' + ag.id + ag.state + ag.mode + ag.name + questsFor(scene, ag);
    });
    if (sig !== lastSig) { lastSig = sig; dirty = true; }
    if (sitBusy) moving = true;
    if (scene.player && scene.player.mode === 'walk') moving = true;
    const meKey = scene.player ? scene.player.roomId + (firstPerson ? 'f' : 't') : '';
    if (meKey !== lastMeKey) { lastMeKey = meKey; dirty = true; }
    if (reduced) ambient = false;
    const due = dirty || moving || camMoving || (ambient && now - lastRender > 1000 / 24);
    if (!due) return;
    // rough frame-time watch while things move: drop to pixelRatio 1 without shadows if slow
    if ((moving || camMoving) && lastRender && now - lastRender < 200) {
      frameAcc += now - lastRender;
      frameN++;
      if (frameN >= 90) {
        if (!qualityDrop && frameAcc / frameN > 40) { qualityDrop = true; applyQuality(); renderer.setSize(vw, vh, true); }
        frameAcc = 0;
        frameN = 0;
      }
    }
    const t = reduced ? 0 : scene.time;
    updateAgents(scene, t, dt, reduced);
    updateDesks(scene, t, reduced);
    updateAmbient(t, reduced);
    updateResources(scene, t, reduced);
    placeLabels();
    if (shadowsOn && (dirty || moving)) renderer.shadowMap.needsUpdate = true;
    renderer.render(sc, camera);
    dirty = false;
    lastRender = now;
  }

  // ---------- picking: label rects first, then a ray against the body parts, then nearest
  const raycaster = new THREE.Raycaster();
  const ndc = new THREE.Vector2();
  function pick(scene, clientX, clientY) {
    const rect = canvas.getBoundingClientRect();
    const x = clientX - rect.left;
    const y = clientY - rect.top;
    for (let i = labelRects.length - 1; i >= 0; i--) {
      const r = labelRects[i];
      if (x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h && !r.ag.removing) return r.ag;
    }
    ndc.set(x / rect.width * 2 - 1, -(y / rect.height) * 2 + 1);
    raycaster.setFromCamera(ndc, camera);
    const meshes = pickMeshes();
    meshes.forEach((m) => { m.boundingSphere = null; });
    const hits = raycaster.intersectObjects(meshes, false);
    for (const h of hits) {
      const ag = instAgents[Math.floor(h.instanceId / h.object.userData.per)];
      if (ag && !ag.removing) return ag;
    }
    let best = null;
    let bd = 30;
    anchors.forEach((an) => {
      if (!an.visible || an.ag.removing) return;
      const d = Math.hypot(an.sx - x, an.sy + 30 - y);
      if (d < bd) { bd = d; best = an.ag; }
    });
    return best;
  }

  function dispose() {
    if (disposed) return;
    disposed = true;
    canvas.removeEventListener('pointerdown', onDown);
    canvas.removeEventListener('pointermove', onMove);
    canvas.removeEventListener('pointerup', onUp);
    canvas.removeEventListener('pointercancel', onUp);
    canvas.removeEventListener('wheel', onWheel);
    canvas.removeEventListener('contextmenu', onContext);
    canvas.removeEventListener('webglcontextlost', onLost);
    canvas.removeEventListener('webglcontextrestored', onRestored);
    window.removeEventListener('resize', onResize);
    clearLayout();
    labels.forEach((lb) => { lb.sprite.material.map.dispose(); lb.sprite.material.dispose(); });
    labels.clear();
    PART_NAMES.forEach((n) => { if (parts[n]) parts[n].dispose(); });
    Object.values(CG).forEach((g) => g.dispose());
    Object.values(S).forEach((g) => g.dispose());
    [deskGeo, chairGeo, screenGeo, haloGeo, floorGlowGeo, ledGeo, arcadeScreenGeo, ringGeo, robotGeo, ...catGeos].forEach((g) => g.dispose());
    flashMat.dispose();
    Object.values(tex).forEach((t) => t.dispose());
    floorTex.forEach((t) => t.dispose());
    floorMats.forEach((m) => m.dispose());
    [furnMat, glowMat, shaftMat, screenMat, haloMat, arcadeMat, ledMat, crownMat, ringMat, charMat, poolMat].forEach((m) => m.dispose());
    renderer.dispose();
    canvas.classList.remove('gl');
  }

  canvas.classList.add('gl');
  return {
    draw,
    invalidate() { dirty = true; },
    setViewport,
    pick,
    wasDrag() { return lastDrag; },
    setFirstPerson,
    follow,
    frameRoom,
    screenPos,
    yaw() { return cam.yaw; },
    dispose,
  };
}
