// A shared walk is an explicit portable copy. No analytics, cookies, account,
// location permission, remote storage or background requests on this page.
(() => {
  "use strict";
  const zh = navigator.language.toLowerCase().startsWith("zh");
  const t = (en, cn) => (zh ? cn : en);
  const get = (id) => document.getElementById(id);
  const el = (tag, text, cls) => {
    const node = document.createElement(tag);
    if (text) node.textContent = text;
    if (cls) node.className = cls;
    return node;
  };
  const button = (label, handler, cls) => {
    const node = el("button", label, cls);
    node.onclick = handler;
    return node;
  };
  const panel = get("panel");
  const status = (text) => {
    const message = get("status");
    message.textContent = text;
    if (text) message.scrollIntoView({ block: "nearest" });
  };
  const key = "roamorrow.walks.v1";
  const dayValue = (date) =>
    [
      date.getFullYear(),
      String(date.getMonth() + 1).padStart(2, "0"),
      String(date.getDate()).padStart(2, "0"),
    ].join("-");
  const next = new Date();
  next.setDate(next.getDate() + ((6 - next.getDay() + 7) % 7 || 7));
  function valid(data) {
    return (
      data?.v === 1 &&
      Array.isArray(data.stops) &&
      data.stops.length >= 2 &&
      data.stops.length <= 6 &&
      data.stops.every(
        (name) =>
          typeof name === "string" && name.trim() && name.length <= 90 && !/[\r\n]/.test(name),
      ) &&
      new Set(data.stops.map((name) => name.trim().toLowerCase())).size === data.stops.length &&
      typeof data.note === "string" &&
      data.note.length <= 240 &&
      Object.keys(data).every((k) => ["v", "stops", "note"].includes(k))
    );
  }
  function readLink() {
    try {
      let raw = location.hash.slice(1);
      if (!/^[a-zA-Z0-9_-]{1,3200}$/.test(raw)) return null;
      raw = atob(raw.replaceAll("-", "+").replaceAll("_", "/"));
      const data = JSON.parse(
        new TextDecoder("utf-8", { fatal: true }).decode(
          Uint8Array.from(raw, (c) => c.charCodeAt(0)),
        ),
      );
      return valid(data) ? data : null;
    } catch {
      return null;
    }
  }
  function link(walk) {
    const bytes = new TextEncoder().encode(JSON.stringify(walk));
    if (bytes.length > 2400) return null;
    return (
      location.origin +
      location.pathname +
      "#" +
      btoa(String.fromCharCode(...bytes))
        .replaceAll("+", "-")
        .replaceAll("/", "_")
        .replaceAll("=", "")
    );
  }
  function reset(title) {
    panel.replaceChildren();
    status("");
    get("title").textContent = title;
    window.scrollTo(0, 0);
  }
  function load() {
    const parsed = JSON.parse(localStorage.getItem(key) || "[]");
    if (!Array.isArray(parsed)) throw new Error();
    return parsed.filter(
      (item) =>
        valid(item?.walk) && typeof item.date === "string" && /^\d{4}-\d\d-\d\d$/.test(item.date),
    );
  }
  const storageError = t(
    "Couldn’t save or read plans. Check browser storage.",
    "无法保存或读取计划，请检查浏览器存储权限。",
  );
  function list() {
    let saved;
    try {
      saved = load();
    } catch {
      status(storageError);
      return;
    }
    reset(t("My walks", "我的散步计划"));
    if (!saved.length)
      panel.append(
        el("p", t("No saved walks in this browser yet.", "这个浏览器里还没有保存的散步。")),
      );
    for (const [i, item] of saved.entries()) {
      const card = el("article");
      const origin =
        item.own === true ? t("Your edition", "你的散步版本") : t("Received", "收到的散步");
      card.append(el("small", item.date + " · " + origin), el("h3", item.walk.stops.join(" → ")));
      const actions = el("div", null, "actions");
      actions.append(
        button(t("Open", "查看"), () => show(item.walk, item.date, item.own === true)),
        button(
          t("Remove", "移除"),
          () => {
            if (!confirm(t("Remove this saved walk?", "移除这份散步计划？"))) return;
            try {
              const fresh = load();
              if (JSON.stringify(fresh[i]) === JSON.stringify(item)) {
                fresh.splice(i, 1);
                localStorage.setItem(key, JSON.stringify(fresh));
              }
              list();
            } catch {
              status(storageError);
            }
          },
          "light",
        ),
      );
      card.append(actions);
      panel.append(card);
    }
    if (readLink()) panel.append(button(t("Back to shared walk", "返回收到的散步"), boot));
  }
  function stops(walk) {
    if (walk.note) panel.append(el("blockquote", walk.note));
    const route = el("ol");
    for (const stop of walk.stops) {
      const li = el("li");
      const map = el("a", t("Maps ↗", "地图 ↗"));
      map.href = "https://maps.apple.com/?q=" + encodeURIComponent(stop);
      map.target = "_blank";
      map.rel = "noopener noreferrer";
      map.setAttribute("aria-label", t("Search Maps for ", "在地图中搜索 ") + stop);
      li.append(el("span", stop), map);
      route.append(li);
    }
    panel.append(route);
  }
  function show(walk, date = dayValue(next), own = false) {
    reset(own ? t("Your edition", "你的散步版本") : t("A walk for you", "送你一段散步"));
    stops(walk);
    panel.append(
      el(
        "small",
        t(
          "Maps searches by name. Check the city and branch before navigating.",
          "地图按名称搜索，出发前请核对城市和门店。",
        ),
      ),
    );
    const label = el("label", t("Plan a day", "放进哪一天？"));
    label.htmlFor = "day";
    const day = el("input");
    day.type = "date";
    day.id = "day";
    day.value = date;
    day.required = true;
    const row = el("div", null, "row");
    row.append(
      day,
      button(
        t("Save plan", "保存计划"),
        () => {
          if (!day.reportValidity()) return;
          try {
            const saved = load();
            // Edition state stays in this browser, outside the share payload.
            const existing = saved.find(
              (item) =>
                (item.own === true) === own &&
                item.date === day.value &&
                item.walk.note === walk.note &&
                JSON.stringify(item.walk.stops) === JSON.stringify(walk.stops),
            );
            if (!existing) saved.unshift({ date: day.value, walk, own });
            localStorage.setItem(key, JSON.stringify(saved));
            status(t("Saved in My walks on this browser.", "已存到当前浏览器的「我的散步」。"));
          } catch {
            status(storageError);
          }
        },
        "primary",
      ),
    );
    panel.append(label, row);
    const actions = el("div", null, "actions");
    actions.append(button(t("Adapt this walk", "改编这段散步"), () => edit(walk, day.value, own)));
    if (own)
      actions.append(
        button(
          t("Copy link", "复制分享链接"),
          async () => {
            const url = link(walk);
            try {
              await navigator.clipboard.writeText(url);
              status(t("Link copied.", "分享链接已复制。"));
            } catch {
              const field = el("input");
              field.value = url;
              field.readOnly = true;
              field.setAttribute("aria-label", t("Share link", "分享链接"));
              panel.append(field);
              field.select();
              status(t("Select and copy this link.", "选中并复制这条链接。"));
            }
          },
          "primary",
        ),
      );
    panel.append(actions);
    if (own)
      panel.append(
        el(
          "small",
          t(
            "Anyone with the link can view, save and adapt this copy. It cannot be recalled.",
            "拿到链接的人都能查看、保存和改编这份副本，发出后无法撤回。",
          ),
        ),
      );
  }
  function edit(walk, date, own) {
    reset(t("Make it yours", "改成你喜欢的走法"));
    panel.append(
      el("h2", t("Your stops", "你的停靠点")),
      el(
        "p",
        t(
          "Use public names. Confirm each stop before sharing. The original note stays behind.",
          "只填公开地点，逐站核对后再分享。原作者的留言不会自动转发。",
        ),
        "muted",
      ),
    );
    const rows = el("div");
    const add = button(t("＋ Add a stop", "＋ 加一站"), () => {
      addRow("");
      rows.lastElementChild.firstElementChild.focus();
    });
    function refresh() {
      add.disabled = rows.children.length >= 6;
      [...rows.children].forEach((node, index) => {
        node.firstElementChild.setAttribute(
          "aria-label",
          t("Stop ", "第 ") + (index + 1) + t("", " 站"),
        );
        node.lastElementChild.disabled = rows.children.length <= 2;
      });
    }
    function addRow(name) {
      const node = el("div", null, "edit");
      const field = el("input");
      field.value = name;
      field.maxLength = 90;
      field.required = true;
      const remove = button("−", () => {
        node.remove();
        refresh();
      });
      remove.setAttribute("aria-label", t("Remove stop", "移除此站"));
      node.append(field, remove);
      rows.append(node);
      refresh();
    }
    walk.stops.forEach(addRow);
    const note = el("textarea");
    note.maxLength = 240;
    note.id = "note";
    note.value = own ? walk.note : "";
    const label = el("label", t("Your own tip (optional)", "写下自己的建议（选填）"));
    label.htmlFor = "note";
    const actions = el("div", null, "actions");
    actions.append(
      button(t("Cancel", "取消"), () => show(walk, date, own)),
      button(
        t("Preview copy", "预览新版本"),
        () => {
          const stops = [...rows.querySelectorAll("input")].map((input) => input.value.trim());
          const copy = { v: 1, stops, note: note.value.trim() };
          if (!valid(copy) || !link(copy)) {
            status(
              t(
                "Use 2–6 distinct stops and a shorter note.",
                "请填写 2 至 6 个不同的地点，并缩短留言。",
              ),
            );
            return;
          }
          show(copy, date, true);
        },
        "primary",
      ),
    );
    panel.append(rows, add, label, note, actions);
  }
  function boot() {
    const walk = readLink();
    if (walk) {
      show(walk);
      return;
    }
    if (!location.hash) {
      list();
      return;
    }
    reset(t("Walk unavailable", "无法打开散步"));
    panel.append(
      el(
        "p",
        t(
          "The link is incomplete. Ask your friend for the full link.",
          "链接可能不完整，请朋友重新发送完整链接。",
        ),
      ),
    );
  }
  document.documentElement.lang = zh ? "zh-CN" : "en";
  get("library").textContent = t("My walks", "我的散步");
  get("library").onclick = list;
  get("privacy").textContent = t(
    "Saved on this browser only · No location needed",
    "计划仅保存在当前浏览器 · 无需定位",
  );
  window.addEventListener("hashchange", boot);
  boot();
})();
