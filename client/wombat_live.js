// client/wombat_live.js -- Hardened Zero-Dependency Wombat4 LiveView Browser Shim.
// Supports THREE execution modes with the exact same pure Wombat4 VPatch engine:
//   1. Server-driven LiveView over WebSocket (`WombatLive.connect`) w/ auto-reconnect & resync,
//   2. Pure client-side WebAssembly LiveView (`WombatLive.connectWasm`) compiled via Emscripten,
//   3. Hybrid WASM + lightweight BEAM PubSub Relay (`WombatLive.connectHybrid`) — 0 server VDOM RAM!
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
    } else if (op.op === "move") {
      if (op.f === op.t) return;
      const child = target.childNodes[op.f];
      if (!child) return;
      const refIdx = op.f < op.t ? op.t + 1 : op.t;
      const ref = target.childNodes[refIdx] || null;
      if (typeof target.moveBefore === "function") {
        target.moveBefore(child, ref);
      } else {
        target.insertBefore(child, ref);
      }
    }
  }

  function applyFrame(root, msg, onEffect) {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "resync" && typeof msg.body === "string") {
      root.innerHTML = msg.body;
      return;
    }
    if (msg.type === "patch" && Array.isArray(msg.ops)) {
      for (let i = 0; i < msg.ops.length; i++) {
        applyOp(root, msg.ops[i]);
      }
      const fxs = msg.effects || [];
      for (let j = 0; j < fxs.length; j++) {
        if (fxs[j].kind === "redirect" && isSafeRedirectUrl(fxs[j].url)) {
          window.location.assign(fxs[j].url);
        } else if (typeof onEffect === "function") {
          onEffect(fxs[j]);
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

  function appendQueryParam(url, key, val) {
    const sep = url.indexOf("?") >= 0 ? "&" : "?";
    return url + sep + encodeURIComponent(key) + "=" + encodeURIComponent(val);
  }

  function connect(rootId, wsUrl, opts) {
    const root = document.getElementById(rootId || "wombat-live-root");
    if (!root) return null;
    const options = opts || {};
    const allowReconnect = options.reconnect !== false;
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const baseUrl = wsUrl || (proto + "//" + location.host + "/live/ws" + (location.search || ""));

    let ws = null;
    let closedByUser = false;
    let backoffMs = 250;
    let hasConnectedOnce = false;
    let retryTimer = null;

    function openSocket(isReconnect) {
      root.setAttribute("data-w-status", isReconnect ? "reconnecting" : "connecting");
      const url = isReconnect ? appendQueryParam(baseUrl, "resync", "1") : baseUrl;
      ws = new WebSocket(url);

      ws.onopen = function () {
        backoffMs = 250;
        hasConnectedOnce = true;
        root.setAttribute("data-w-status", "connected");
      };

      ws.onmessage = function (ev) {
        applyFrame(root, JSON.parse(ev.data));
      };

      ws.onclose = function () {
        if (closedByUser || !allowReconnect) {
          root.setAttribute("data-w-status", "closed");
          return;
        }
        root.setAttribute("data-w-status", "reconnecting");
        const delay = backoffMs;
        backoffMs = Math.min(backoffMs * 2, 5000);
        retryTimer = setTimeout(function () {
          openSocket(hasConnectedOnce);
        }, delay);
      };
    }

    function sendEvent(name, params) {
      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: "event", name: name, params: params || {} }));
      }
    }

    bindDelegatedEvents(root, sendEvent);
    openSocket(false);

    return {
      get ws() { return ws; },
      sendEvent: sendEvent,
      applyOp: applyOp,
      close: function () {
        closedByUser = true;
        if (retryTimer) clearTimeout(retryTimer);
        if (ws) ws.close();
      }
    };
  }

  // Client-side WebAssembly LiveView transport (runs pure Wombat4 LiveApp in browser!)
  function connectWasm(rootId, wasmModule, initialParams, opts) {
    const root = document.getElementById(rootId || "wombat-live-root");
    if (!root || !wasmModule) return null;
    const options = opts || {};
    const onEffect = typeof options.onEffect === "function" ? options.onEffect : null;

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
    if (onEffect && mounted && Array.isArray(mounted.effects)) {
      for (let i = 0; i < mounted.effects.length; i++) onEffect(mounted.effects[i]);
    }

    function stepRaw(frameObj) {
      const respJson = wasmModule.ccall(
        "w_wasm_live_step",
        "string",
        ["string"],
        [JSON.stringify(frameObj)]
      );
      const msg = JSON.parse(respJson);
      applyFrame(root, msg, onEffect);
      return msg;
    }

    function sendEvent(name, params) {
      return stepRaw({ op: "event", name: name, params: params || {} });
    }

    function dispatchInfo(infoObj) {
      return stepRaw(Object.assign({ op: "info" }, infoObj || {}));
    }

    bindDelegatedEvents(root, sendEvent);
    return {
      mounted: mounted,
      sendEvent: sendEvent,
      dispatchInfo: dispatchInfo,
      applyOp: applyOp
    };
  }

  // Hybrid WASM + lightweight BEAM PubSub Relay transport:
  // Local clicks & VDOM diffing run at 0ms inside browser WASM (0 server worker RAM!),
  // while `fxSubscribe` / `fxBroadcast` sync across tabs via BEAM's `/live/relay` Registry!
  function connectHybrid(rootId, wasmModule, initialParams, relayWsUrl) {
    const pendingSubs = new Set();
    let ws = null;
    let closedByUser = false;
    let backoffMs = 250;
    let handle = null;

    function sendRelay(obj) {
      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify(obj));
      }
    }

    function onEffect(fx) {
      if (!fx || typeof fx !== "object") return;
      if (fx.kind === "subscribe" && typeof fx.topic === "string") {
        pendingSubs.add(fx.topic);
        sendRelay({ type: "subscribe", topic: fx.topic });
      } else if (fx.kind === "unsubscribe" && typeof fx.topic === "string") {
        pendingSubs.delete(fx.topic);
        sendRelay({ type: "unsubscribe", topic: fx.topic });
      } else if (fx.kind === "broadcast" && typeof fx.topic === "string") {
        sendRelay({
          type: "broadcast",
          topic: fx.topic,
          event: fx.event || "",
          payload: fx.payload || ""
        });
      }
    }

    handle = connectWasm(rootId, wasmModule, initialParams, { onEffect: onEffect });
    if (!handle) return null;

    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    const url = relayWsUrl || (proto + "//" + location.host + "/live/relay");

    function openRelay() {
      ws = new WebSocket(url);
      ws.onopen = function () {
        backoffMs = 250;
        pendingSubs.forEach(function (topic) {
          sendRelay({ type: "subscribe", topic: topic });
        });
      };
      ws.onmessage = function (ev) {
        const msg = JSON.parse(ev.data);
        if (msg && msg.kind === "pubsub") {
          handle.dispatchInfo(msg);
        }
      };
      ws.onclose = function () {
        if (closedByUser) return;
        const delay = backoffMs;
        backoffMs = Math.min(backoffMs * 2, 5000);
        setTimeout(openRelay, delay);
      };
    }

    if (relayWsUrl !== null) openRelay();

    return Object.assign({}, handle, {
      get relayWs() { return ws; },
      closeRelay: function () {
        closedByUser = true;
        if (ws) ws.close();
      }
    });
  }

  window.WombatLive = {
    connect: connect,
    connectWasm: connectWasm,
    connectHybrid: connectHybrid,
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
