import Foundation

public enum ControlPage {
    public static func html(token: String) -> String { template.replacingOccurrences(of: "__TOKEN__", with: token) }

    private static let template = #"""
    <!doctype html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>sim-relay</title>
    <style>
    :root { color-scheme: light dark; --line: light-dark(#d9dce1, #363a42); --muted: light-dark(#5d6470, #9aa2af); --panel: light-dark(#fff, #1d2026); --ok: light-dark(#1a7f45, #5fcf8b); --bad: light-dark(#b3261e, #ff8a80); --warn: light-dark(#8a5a00, #f0bd5a); }
    * { box-sizing: border-box; }
    body { margin: 0; font: 14px/1.5 -apple-system, "PingFang SC", sans-serif; background: light-dark(#f4f5f7, #14161a); color: light-dark(#1c1f24, #e8eaed); }
    main { max-width: 1080px; margin: 0 auto; padding: 24px 16px 48px; }
    header { display: flex; align-items: baseline; gap: 12px; margin-bottom: 16px; }
    h1 { font-size: 20px; margin: 0; }
    h2 { font-size: 15px; margin: 0; overflow-wrap: anywhere; }
    .muted { color: var(--muted); }
    .ok { color: var(--ok); } .bad { color: var(--bad); } .warn { color: var(--warn); }
    .panel { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 16px; margin-bottom: 16px; }
    .sides { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 16px; margin: 12px 0; }
    .side strong { display: block; }
    .side span { display: block; overflow-wrap: anywhere; }
    .actions { display: flex; flex-wrap: wrap; gap: 8px; }
    button { font: inherit; padding: 5px 12px; border: 1px solid var(--line); border-radius: 6px; background: transparent; color: inherit; cursor: pointer; }
    button:hover:enabled { border-color: var(--muted); }
    button:disabled { opacity: .45; cursor: not-allowed; }
    button:focus-visible { outline: 2px solid #3b82f6; outline-offset: 2px; }
    .scroll { overflow-x: auto; }
    table { width: 100%; border-collapse: collapse; font-variant-numeric: tabular-nums; }
    th, td { text-align: left; padding: 6px 10px; border-bottom: 1px solid var(--line); white-space: nowrap; }
    th { font-weight: 600; color: var(--muted); }
    td.num, th.num { text-align: right; }
    #problems:empty { display: none; }
    </style>
    </head>
    <body>
    <main>
    <header><h1>sim-relay</h1><span id="meta" class="muted">连接中</span></header>
    <div id="problems" class="panel bad" role="status"></div>
    <section id="sessions"></section>
    <section class="panel"><h2>最近的消息</h2><div class="scroll"><table>
    <thead><tr><th class="num">序号</th><th>时间</th><th>方向</th><th>类型</th><th>path</th><th class="num">大小</th><th class="num">耗时</th><th>结果</th></tr></thead>
    <tbody id="events"></tbody></table></div></section>
    </main>
    <script>
    const token = "__TOKEN__";
    const $ = id => document.getElementById(id);
    const make = (tag, text, cls) => { const e = document.createElement(tag); if (text !== undefined) e.textContent = text; if (cls) e.className = cls; return e; };
    const call = async (method, path, query = {}) => {
      const r = await fetch(path + "?" + new URLSearchParams(query), { method, headers: { "X-Sim-Relay-Token": token } });
      const body = await r.json();
      if (!r.ok) throw new Error(body.error);
      return body;
    };
    const results = { pending: "发送中", queued: "排队", delivered: "送达", replied: "已回复", failed: "失败", superseded: "被覆盖", cancelled: "已取消" };
    let notice = "";
    const act = (path, query) => async () => {
      try { await call("POST", path, query); notice = ""; } catch (e) { notice = e.message; }
      refresh();
    };
    function side(title, s) {
      const box = make("div", undefined, "side");
      const [text, cls] = !s.connected ? ["未连接", "muted"] : s.active ? ["在线", "ok"] : ["已挂起", "warn"];
      box.append(make("strong", title + "：" + (s.name || s.udid || "-")), make("span", text, cls), make("span", s.bundleId, "muted"));
      box.append(make("span", "排队传输 " + s.queuedTransfers + (s.wakeRequests === undefined ? "" : "，剩余唤醒请求 " + s.wakeRequests), "muted"));
      return box;
    }
    function session(d) {
      const target = { device: d.phone.udid || d.watch.udid, bundleId: d.companionBundleId };
      const box = make("div", undefined, "panel");
      box.append(make("h2", d.companionBundleId));
      box.append(make("span", (d.paired ? "已配对" : "未配对") + "，模拟状态 " + d.simulation + "，游标 " + d.mark, "muted"));
      const sides = make("div", undefined, "sides");
      sides.append(side("手机", d.phone), side("手表", d.watch));
      const actions = make("div", undefined, "actions");
      for (const [label, path, query] of [
        ["重置", "/api/reset", {}], ["打 mark", "/api/mark", {}],
        ["打开手机 App", "/api/launch", { target: "phone" }], ["打开手表 App", "/api/launch", { target: "watch" }],
        [d.autoWake ? "关闭自动唤醒" : "开启自动唤醒", "/api/auto-wake", { value: d.autoWake ? "off" : "on" }],
        ["正常", "/api/simulate", { mode: "online" }], ["断线", "/api/simulate", { mode: "offline" }],
        ["延迟 1 秒", "/api/simulate", { mode: "delay", ms: 1000 }],
      ]) { const b = make("button", label); b.dataset.key = d.id + label; b.onclick = act(path, { ...target, ...query }); actions.append(b); }
      const remove = make("button", "删除", "bad");
      remove.dataset.key = d.id + "删除";
      remove.disabled = d.phone.connected || d.watch.connected || d.phone.wakeRequests > 0;
      remove.title = remove.disabled ? "仍在使用，请先关闭两端模拟器" : "从 relay 中删除，不影响模拟器配对";
      remove.onclick = () => confirm("删除 " + d.companionBundleId + "（" + (d.phone.name || d.phone.udid) + "）？\n排队的传输会一并清除，模拟器配对不受影响。") && act("/api/delete", target)();
      actions.append(remove);
      box.append(sides, actions);
      return box;
    }
    let drawn = "";
    async function refresh() {
      try {
        const status = await call("GET", "/api/status");
        const log = await call("GET", "/api/log", { afterSeq: Math.max(0, status.lastSeq - 100) }).catch(() => ({ events: [] }));
        $("meta").textContent = "版本 " + status.build + "，协议 " + status.protocolVersion;
        const problems = status.rejected.map(r => r.bundleId + "：" + r.reason);
        for (const d of status.domains) if (d.phone.connected !== d.watch.connected) problems.push(d.companionBundleId + "：只有" + (d.phone.connected ? "手机" : "手表") + "端接入");
        if (!status.pairs.length) problems.push("没有找到有效的模拟器配对");
        if (notice) problems.push(notice);
        $("problems").replaceChildren(...problems.map(p => make("div", p)));
        const now = JSON.stringify(status.domains);
        if (now !== drawn) {
          const focus = document.activeElement?.dataset?.key;
          $("sessions").replaceChildren(...(status.domains.length ? status.domains.map(session) : [make("div", "还没有 App 接入", "panel muted")]));
          if (focus) [...document.querySelectorAll("button")].find(b => b.dataset.key === focus)?.focus();
          drawn = now;
        }
        $("events").replaceChildren(...log.events.slice().reverse().map(e => {
          const row = make("tr");
          const cls = e.status === "failed" ? "bad" : ["delivered", "replied"].includes(e.status) ? "ok" : "muted";
          row.append(make("td", e.seq, "num"), make("td", new Date(e.time * 1000).toLocaleTimeString()),
            make("td", e.direction === "phone-to-watch" ? "手机 → 手表" : "手表 → 手机"), make("td", e.type), make("td", e.path || "-"),
            make("td", e.bytes + " B", "num"), make("td", e.durationMs === undefined ? "-" : e.durationMs + " ms", "num"),
            make("td", results[e.status] + (e.errorCode ? " " + e.errorCode : ""), cls));
          return row;
        }));
      } catch (e) {
        $("meta").textContent = "无法连接 relay";
        $("problems").replaceChildren(make("div", e.message));
      }
    }
    setInterval(refresh, 1500);
    refresh();
    </script>
    </body>
    </html>
    """#
}
