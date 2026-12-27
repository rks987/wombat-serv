// client/wombat_live.js -- Zero-dependency ~120-line Wombat4 LiveView browser shim.
// Connects over WebSocket (to BEAM/Bandit or a local dev server), forwards DOM
// events (`data-w-click`, `data-w-submit`, `data-w-change`, `data-w-key`), and
// applies `VPatch` frames emitted by `wlib/serv/diff.wh` + `wlib/serv/live.wh`.

(function () {
  "use strict";

  function buildNode(spec) {
    if (!spec || typeof spec !== "object") return document.createTextNode("");
    if (spec.t === "text") return document.createTextNode(spec.v || "");
    if (spec.t === "raw") {
      const tpl = document.createElement("template");
      tpl.innerHTML = spec.v || "";
      return tpl.content.firstChild || document.createTextNode("");
    }
    const el = document.createElement(spec.tag || "div");
    if (spec.k) el.setAttribute("data-w-key", spec.k);
    const attrs = spec.a || {};
    for (const k of Object.keys(attrs)) {
      el.setAttribute(k, attrs[k]);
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
      target.setAttribute(op.k, op.v);
    } else if (op.op === "rmAttr") {
      target.removeAttribute(op.k);
    } else if (op.op === "ins") {
      const fresh = buildNode(op.node);
      const ref = target.childNodes[op.i] || null;
      target.insertBefore(fresh, ref);
    } else if (op.op === "rm") {
      const child = target.childNodes[op.i];
      if (child) target.removeChild(child);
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
      const msg = JSON.parse(ev.data);
      if (msg.type === "patch" && Array.isArray(msg.ops)) {
        for (let i = 0; i < msg.ops.length; i++) {
          applyOp(root, msg.ops[i]);
        }
        const fxs = msg.effects || [];
        for (let j = 0; j < fxs.length; j++) {
          if (fxs[j].kind === "redirect" && fxs[j].url) {
            window.location.assign(fxs[j].url);
          }
        }
      }
    };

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

    return { ws: ws, sendEvent: sendEvent, applyOp: applyOp };
  }

  window.WombatLive = { connect: connect, applyOp: applyOp, buildNode: buildNode };
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", function () { connect(); });
  } else {
    connect();
  }
})();
