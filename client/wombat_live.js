// client/wombat_live.js -- Hardened Zero-Dependency Wombat4 LiveView Browser Shim.
// Supports BOTH:
//   1. Server-driven LiveView over WebSocket (`WombatLive.connect`), and
//   2. Client-side WebAssembly LiveView (`WombatLive.connectWasm`) compiled via Emscripten!
//
// Security hardening:
//   - Rejects inline `on*` event attributes during DOM construction & patching.
//   - Validates redirect URLs strictly (allows relative `/...` excluding `//...`, `https://`, `http://`;
//     rejects `javascript:`, `data:`, `vbscript:`).

(function () {
  "use strict";

  function isSafeAttrName(name) {
    if (typeof name !== "string" || name.length === 0 || name.length > 64) return false;
    if (/^on/i.test(name)) return false;
    return /^[a-zA-Z][a-zA-Z0-9_-]*$/.test(name);
  }

  function isSafeRedirectUrl(url) {
    if (typeof url !== "string") return false;
    const s = url.trim();
    if (s.length === 0 || s.length > 2048) return false;
    if (s.startsWith("//")) return false;
    return s.startsWith("/") || s.startsWith("https://") || s.startsWith("http://");
  }

  function buildNode(spec) {
    if (!spec || typeof spec !== "object") return document.createTextNode("");
    if (spec.t === "text") return document.createTextNode(spec.v || "");
    if (spec.t === "raw") {
      const tpl = document.createElement("template");
      tpl.innerHTML = spec.v || "";
      return tpl.content.firstChild || document.createTextNode("");
    }
    const tag = typeof spec.tag === "string" && /^[a-z][a-z0-9-]{0,31}$/.test(spec.tag) ? spec.tag : "span";
    const el = document.createElement(tag);
    if (spec.k) el.setAttribute("data-w-key", spec.k);
    const attrs = spec.a || {};
    for (const k of Object.keys(attrs)) {
      if (isSafeAttrName(k)) {
        el.setAttribute(k, attrs[k]);
      }
    }
    const children = spec.c || [];
    for (let i = 0; i < children.length; i++) {
      el.appendChild(buildNode(children[i]));
    }
    return el;
  }

  function resolvePath(root, path) {
    let cur = root;
    for (let i = 0; i < path.length; i++) {
      if (!cur || !cur.childNodes) return null;
      cur = cur.childNodes[path[i]];
    }
    return cur;
  }

  function applyOp(rootContainer, op) {
    const viewRoot = rootContainer.firstChild;
    if (!viewRoot) return;
    const p = op.p || [];

    if (op.op === "replace") {
      const fresh = buildNode(op.node);
      if (p.length === 0) {
        rootContainer.replaceChild(fresh, viewRoot);
      } else {
        const target = resolvePath(viewRoot, p);
        if (target && target.parentNode) target.parentNode.replaceChild(fresh, target);
      }
      return;
    }

    const target = resolvePath(viewRoot, p);
    if (!target) return;

    if (op.op === "text") {
      target.nodeValue = op.v || "";
    } else if (op.op === "attr") {
      if (isSafeAttrName(op.k)) target.setAttribute(op.k, op.v);
    } else if (op.op === "rmAttr") {
      if (isSafeAttrName(op.k)) target.removeAttribute(op.k);
    } else if (op.op === "ins") {
      const fresh = buildNode(op.node);
      const ref = target.childNodes[op.i] || null;
      target.insertBefore(fresh, ref);
    } else if (op.op === "rm") {
      const child = target.childNodes[op.i];
      if (child) target.removeChild(child);
    }
  }

  function applyFrame(root, msg) {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "patch" && Array.isArray(msg.ops)) {
      for (let i = 0; i < msg.ops.length; i++) {
        applyOp(root, msg.ops[i]);
      }
      const fxs = msg.effects || [];
      for (let j = 0; j < fxs.length; j++) {
        if (fxs[j].kind === "redirect" && isSafeRedirectUrl(fxs[j].url)) {
          window.location.assign(fxs[j].url);
        }
      }
    }
  }

  function collectParams(el) {
    const params = {};
    if (el && el.attributes) {
      for (let i = 0; i < el.attributes.length; i++) {
        const attr = el.attributes[i];
        if (attr.name.startsWith("data-w-val-")) {
          params[attr.name.slice("data-w-val-".length)] = attr.value;
        }
      }
    }
    return params;
  }

  function bindDelegatedEvents(root, sendEvent) {
    root.addEventListener("click", function (e) {
      const el = e.target.closest("[data-w-click]");
      if (el) {
        e.preventDefault();
        sendEvent(el.getAttribute("data-w-click"), collectParams(el));
      }
    });

    root.addEventListener("submit", function (e) {
      const form = e.target.closest("[data-w-submit]");
      if (!form) return;
      e.preventDefault();
      const params = collectParams(form);
      const fd = new FormData(form);
      fd.forEach(function (v, k) { params[k] = String(v); });
      sendEvent(form.getAttribute("data-w-submit"), params);
    });

    root.addEventListener("input", function (e) {
      const el = e.target.closest("[data-w-change]");
      if (el) {
        const params = collectParams(el);
        params.value = el.value;
        sendEvent(el.getAttribute("data-w-change"), params);
      }
    });
  }

  function connect(rootId, wsUrl) {
    const root = document.getElementById(rootId || "wombat-live-root");
    if (!root) return null;
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const url = wsUrl || (proto + "//" + location.host + "/live/ws" + (location.search || ""));
    const ws = new WebSocket(url);

    function sendEvent(name, params) {
      if (ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: "event", name: name, params: params || {} }));
      }
    }

    ws.onmessage = function (ev) {
      applyFrame(root, JSON.parse(ev.data));
    };

    bindDelegatedEvents(root, sendEvent);
    return { ws: ws, sendEvent: sendEvent, applyOp: applyOp };
  }

  // Client-side WebAssembly LiveView transport (runs pure Wombat4 LiveApp in browser!)
  function connectWasm(rootId, wasmModule, initialParams) {
    const root = document.getElementById(rootId || "wombat-live-root");
    if (!root || !wasmModule) return null;

    const initJson = wasmModule.ccall(
      "w_wasm_live_init",
      "string",
      ["string"],
      [JSON.stringify(initialParams || {})]
    );
    const mounted = JSON.parse(initJson);
    if (mounted && typeof mounted.body === "string") {
      root.innerHTML = mounted.body;
    }

    function sendEvent(name, params) {
      const frame = JSON.stringify({ op: "event", name: name, params: params || {} });
      const respJson = wasmModule.ccall("w_wasm_live_step", "string", ["string"], [frame]);
      const msg = JSON.parse(respJson);
      applyFrame(root, msg);
      return msg;
    }

    bindDelegatedEvents(root, sendEvent);
    return { mounted: mounted, sendEvent: sendEvent, applyOp: applyOp };
  }

  window.WombatLive = {
    connect: connect,
    connectWasm: connectWasm,
    applyOp: applyOp,
    applyFrame: applyFrame,
    buildNode: buildNode,
    isSafeRedirectUrl: isSafeRedirectUrl
  };

  function autoStart() {
    const root = document.getElementById("wombat-live-root");
    if (root && root.getAttribute("data-w-mode") !== "wasm") {
      connect();
    }
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", autoStart);
  } else {
    autoStart();
  }
})();
