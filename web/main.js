// Thin browser shim. App logic lives in Zig (client.wasm), rendering happens
// on the GPU via WebGL2. This file is deliberately generic: shader sources,
// the uniform block and the instance layout all come from Zig. It only
// forwards DOM events in, uploads the bytes Zig prepared, draws the grid and
// the sprite ranges, and owns the WebSocket.

const canvas = document.getElementById("canvas");
const decoder = new TextDecoder();
const encoder = new TextEncoder();

const gl = canvas.getContext("webgl2", {
  alpha: false,
  antialias: false, // shapes are anti-aliased analytically in the shaders
  depth: false,
  stencil: false,
  desynchronized: true, // lower input-to-photon latency where supported
  powerPreference: "high-performance",
});
if (!gl) {
  document.body.textContent = "WebGL2 is required.";
  throw new Error("no webgl2");
}
canvas.addEventListener("webglcontextlost", (e) => e.preventDefault());
canvas.addEventListener("webglcontextrestored", () => location.reload());

let wasm = null;
let ws = null;

const bytes = (ptr, len) => new Uint8Array(wasm.memory.buffer, ptr, len);
const str = (ptr, len) => decoder.decode(bytes(ptr, len));

const env = {
  js_send(ptr, len) {
    if (ws && ws.readyState === WebSocket.OPEN) ws.send(bytes(ptr, len).slice());
  },
  js_set_cursor(ptr, len) {
    canvas.style.cursor = str(ptr, len);
  },
  js_log(level, ptr, len) {
    const fn = [console.error, console.warn, console.info, console.debug][level] ?? console.log;
    fn(str(ptr, len));
  },
  // Small key/value store for things kept between sessions (blueprints).
  // Values are text; returns the value's byte length (-1 if missing), and
  // copies it into the buffer only if it fits.
  js_store_get(kptr, klen, ptr, cap) {
    let v = null;
    try { v = localStorage.getItem(str(kptr, klen)); } catch {}
    if (v === null) return -1;
    const enc = new TextEncoder().encode(v);
    if (enc.length <= cap) bytes(ptr, enc.length).set(enc);
    return enc.length;
  },
  js_store_set(kptr, klen, ptr, len) {
    try { localStorage.setItem(str(kptr, klen), str(ptr, len)); } catch {}
  },
};

const { instance } = await WebAssembly.instantiateStreaming(fetch("client.wasm"), { env });
wasm = instance.exports;
wasm.init();

// ---- GPU setup ----

function compile(type, id) {
  const s = gl.createShader(type);
  gl.shaderSource(s, str(wasm.shaderPtr(id), wasm.shaderLen(id)));
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) throw new Error(`shader ${id}: ${gl.getShaderInfoLog(s)}`);
  return s;
}

function program(vs, fs) {
  const p = gl.createProgram();
  gl.attachShader(p, compile(gl.VERTEX_SHADER, vs));
  gl.attachShader(p, compile(gl.FRAGMENT_SHADER, fs));
  gl.linkProgram(p);
  if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(p));
  gl.uniformBlockBinding(p, gl.getUniformBlockIndex(p, "Frame"), 0);
  return p;
}

const gridProgram = program(0, 1);
const spriteProgram = program(2, 3);

const ubo = gl.createBuffer();
gl.bindBuffer(gl.UNIFORM_BUFFER, ubo);
gl.bufferData(gl.UNIFORM_BUFFER, wasm.uniformsSize(), gl.DYNAMIC_DRAW);
gl.bindBufferBase(gl.UNIFORM_BUFFER, 0, ubo);

const emptyVao = gl.createVertexArray();
const spriteVaos = [0, 1, 2, 3].map(() => gl.createVertexArray());
const instanceBuffers = [0, 1, 2, 3].map(() => gl.createBuffer());
const instanceCaps = [0, 0, 0, 0];
{
  const stride = wasm.instanceStride();
  const desc = new Uint32Array(wasm.memory.buffer, wasm.attribsPtr(), wasm.attribsCount() * 4);
  for (let b = 0; b < 4; b++) {
    gl.bindVertexArray(spriteVaos[b]);
    gl.bindBuffer(gl.ARRAY_BUFFER, instanceBuffers[b]);
    for (let i = 0; i < desc.length; i += 4) {
      const [loc, n, format, offset] = desc.subarray(i, i + 4);
      gl.enableVertexAttribArray(loc);
      if (format === 0) gl.vertexAttribPointer(loc, n, gl.FLOAT, false, stride, offset);
      else if (format === 1) gl.vertexAttribPointer(loc, n, gl.UNSIGNED_BYTE, true, stride, offset);
      else if (format === 2) gl.vertexAttribIPointer(loc, n, gl.UNSIGNED_BYTE, stride, offset);
      else gl.vertexAttribIPointer(loc, n, gl.UNSIGNED_INT, stride, offset);
      gl.vertexAttribDivisor(loc, 1);
    }
  }
}
gl.bindVertexArray(null);
gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA); // premultiplied alpha

let scene = null;

function ensureScene() {
  if (scene && scene.w === canvas.width && scene.h === canvas.height) return scene;
  if (scene) {
    gl.deleteFramebuffer(scene.fbo);
    gl.deleteTexture(scene.tex);
  }
  const tex = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, canvas.width, canvas.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
  const fbo = gl.createFramebuffer();
  gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
  gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
  const ok = gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  scene = ok ? { fbo, tex, w: canvas.width, h: canvas.height } : null;
  return scene;
}

function uploadRange(i) {
  const n = wasm.rangeCount(i);
  const stride = wasm.instanceStride();
  gl.bindBuffer(gl.ARRAY_BUFFER, instanceBuffers[i]);
  if (n === 0) return;
  const data = bytes(wasm.rangePtr(i), n * stride);
  if (n > instanceCaps[i]) {
    gl.bufferData(gl.ARRAY_BUFFER, data, gl.DYNAMIC_DRAW);
    instanceCaps[i] = n;
  } else {
    gl.bufferSubData(gl.ARRAY_BUFFER, 0, data);
  }
}

function drawRange(i) {
  const n = wasm.rangeCount(i);
  if (n === 0) return;
  gl.bindVertexArray(spriteVaos[i]);
  gl.drawArraysInstanced(gl.TRIANGLE_STRIP, 0, 4, n);
}

function drawGrid() {
  gl.disable(gl.BLEND);
  gl.useProgram(gridProgram);
  gl.bindVertexArray(emptyVao);
  gl.drawArrays(gl.TRIANGLES, 0, 3);
}

function drawSprites(from, to) {
  gl.enable(gl.BLEND);
  gl.useProgram(spriteProgram);
  for (let i = from; i < to; i++) drawRange(i);
}

function blitScene() {
  gl.bindFramebuffer(gl.READ_FRAMEBUFFER, scene.fbo);
  gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null);
  gl.blitFramebuffer(0, 0, scene.w, scene.h, 0, 0, canvas.width, canvas.height, gl.COLOR_BUFFER_BIT, gl.NEAREST);
  gl.bindFramebuffer(gl.READ_FRAMEBUFFER, null);
}

// ---- sizing (exact device pixels when the browser reports them) ----

new ResizeObserver(([entry]) => {
  const dpr = window.devicePixelRatio || 1;
  const box = entry.devicePixelContentBoxSize?.[0];
  canvas.width = box ? box.inlineSize : Math.round(entry.contentRect.width * dpr);
  canvas.height = box ? box.blockSize : Math.round(entry.contentRect.height * dpr);
  wasm.resize(canvas.width, canvas.height, dpr);
}).observe(canvas, { box: "device-pixel-content-box" });

// ---- render loop ----

function frame(t) {
  const r = wasm.frame(t);
  if (r & 2) {
    if (r & 16) uploadRange(0);
    if (r & 32) uploadRange(1);
    if (r & 64) uploadRange(2);
    if (r & 128) uploadRange(3);
  }
  if (r & 1) {
    gl.bindBuffer(gl.UNIFORM_BUFFER, ubo);
    gl.bufferSubData(gl.UNIFORM_BUFFER, 0, bytes(wasm.uniformsPtr(), wasm.uniformsSize()));
    gl.viewport(0, 0, canvas.width, canvas.height);
    const cached = (r & 4) && ensureScene();
    if (cached) {
      blitScene();
      drawSprites(2, 4);
    } else if (ensureScene()) {
      gl.bindFramebuffer(gl.FRAMEBUFFER, scene.fbo);
      gl.viewport(0, 0, canvas.width, canvas.height);
      drawGrid();
      drawSprites(0, 2);
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      blitScene();
      drawSprites(2, 4);
    } else {
      drawGrid();
      drawSprites(0, 4);
    }
  }
  requestAnimationFrame(frame);
}
requestAnimationFrame(frame);

// ---- input ----

const mods = (e) => (e.shiftKey ? 1 : 0) | (e.ctrlKey ? 2 : 0) | (e.altKey ? 4 : 0) | (e.metaKey ? 8 : 0);
const pos = (e) => {
  const r = canvas.getBoundingClientRect();
  return [(e.clientX - r.left) * (canvas.width / r.width), (e.clientY - r.top) * (canvas.height / r.height)];
};

// Middle-click is pan. Without this, Firefox and Chrome start autoscroll
// on mousedown and hold the gesture until that mode gives up.
canvas.addEventListener("mousedown", (e) => {
  if (e.button === 1) e.preventDefault();
});
canvas.addEventListener("auxclick", (e) => {
  if (e.button === 1) e.preventDefault();
});
canvas.addEventListener("pointerdown", (e) => {
  canvas.focus();
  canvas.setPointerCapture(e.pointerId);
  wasm.pointerDown(...pos(e), e.button, mods(e), e.timeStamp);
  e.preventDefault();
});
canvas.addEventListener("pointermove", (e) => {
  // Feed every coalesced sample so drag velocity (momentum) is accurate.
  for (const c of e.getCoalescedEvents?.() ?? [e]) wasm.pointerMove(...pos(c), mods(c), c.timeStamp);
});
canvas.addEventListener("pointerup", (e) => wasm.pointerUp(...pos(e), e.button, mods(e), e.timeStamp));
canvas.addEventListener("pointercancel", (e) => wasm.pointerUp(...pos(e), e.button, mods(e), e.timeStamp));
canvas.addEventListener("pointerleave", () => wasm.pointerLeave());
canvas.addEventListener("contextmenu", (e) => e.preventDefault());
canvas.addEventListener("wheel", (e) => {
  const dpr = canvas.width / canvas.getBoundingClientRect().width;
  const unit = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? canvas.clientHeight : 1;
  wasm.wheel(...pos(e), e.deltaX * unit * dpr, e.deltaY * unit * dpr, mods(e));
  e.preventDefault();
}, { passive: false });

function sendKey(e, down) {
  const buf = new Uint8Array(wasm.memory.buffer, wasm.keyBuffer(), wasm.keyBufferLen());
  const { written } = encoder.encodeInto(e.key, buf);
  const handled = down ? wasm.keyDown(written, mods(e), e.repeat) : wasm.keyUp(written, mods(e));
  if (handled) e.preventDefault();
}
window.addEventListener("keydown", (e) => sendKey(e, true));
window.addEventListener("keyup", (e) => sendKey(e, false));

// ---- network ----

function connect() {
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  ws = new WebSocket(`${proto}//${location.host}/ws`);
  ws.binaryType = "arraybuffer";
  ws.onopen = () => wasm.onConnected();
  ws.onmessage = (e) => {
    const data = new Uint8Array(e.data);
    const ptr = wasm.alloc(data.length);
    if (!ptr) return;
    bytes(ptr, data.length).set(data);
    wasm.onMessage(ptr, data.length, performance.now());
  };
  ws.onclose = () => {
    wasm.onDisconnected();
    setTimeout(connect, 1000);
  };
}
connect();
