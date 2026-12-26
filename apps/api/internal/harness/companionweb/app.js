const $ = (selector) => document.querySelector(selector);
const notice = $("#notice"),
  input = $("#composer input"),
  send = $("#composer button");
let session;
const post = (body) => ({ method: "POST", body: JSON.stringify(body) });

async function request(s, path, options = {}) {
  const headers = { "Content-Type": "application/json" };
  if (s) headers.Authorization = "Bearer " + s.token;
  const response = await fetch(path, {
    ...options,
    headers,
    cache: "no-store",
    redirect: "error",
    signal: AbortSignal.timeout(30000),
  });
  if (s && session !== s) throw Error("Signed out");
  if (response.status === 401 && s) signOut("Session expired. Sign in again.");
  if (!response.ok)
    throw Error(
      response.status === 409 ? "Task changed. Refreshing…" : "Unable to sync. Retrying…",
    );
  return response.status === 204 ? null : response.json();
}

function signOut(message = "") {
  const previous = session;
  session = null;
  clearTimeout(previous?.timer);
  $("#messages").replaceChildren();
  $("#schedules").replaceChildren();
  input.value = "";
  input.readOnly = false;
  send.disabled = true;
  $("main").hidden = $("#logout").hidden = true;
  $("#login").hidden = false;
  notice.textContent = message;
}
$("#logout").onclick = async () => {
  const old = session;
  const revoke = fetch("/auth/v1/logout", {
    method: "POST",
    redirect: "error",
    headers: { Authorization: "Bearer " + old.token },
  });
  signOut();
  if (!(await revoke.catch(() => null))?.ok && !session)
    notice.textContent = "Signed out here. Could not confirm server logout.";
};
$("#login").onsubmit = async (event) => {
  event.preventDefault();
  const form = event.target;
  if (form.querySelector("button").disabled) return;
  form.querySelector("button").disabled = true;
  notice.textContent = "Signing in…";
  try {
    const payload = post(Object.fromEntries(new FormData(form)));
    form.elements.password.value = "";
    const result = await request(null, "/auth/v1/token?grant_type=password", payload);
    session = {
      token: result.access_token,
      cursor: 0,
      rows: new Map(),
      expires: Date.now() + result.expires_in * 1000,
      refresh: result.refresh_token,
    };
    form.hidden = true;
    $("main").hidden = $("#logout").hidden = false;
    notice.textContent = "Restoring conversation…";
    sync(session);
  } catch {
    notice.textContent = "Sign-in failed. Check your account and connection.";
  } finally {
    form.querySelector("button").disabled = false;
  }
};
function element(name, text) {
  const node = document.createElement(name);
  node.textContent = text;
  return node;
}
function render(s) {
  const list = $("#messages");
  const follow = list.scrollHeight - list.scrollTop - list.clientHeight < 60;
  const rows = [...s.rows.values()].sort(
    (a, b) => Date.parse(a.created_at) - Date.parse(b.created_at),
  );
  list.replaceChildren(
    ...rows.map((row) => {
      const box = element("div", "");
      box.className = row.role;
      box.append(
        element("p", row.text),
        element("small", new Date(row.created_at).toLocaleString()),
      );
      return box;
    }),
  );
  if (!rows.length) list.append(element("p", "Where would you like to go?"));
  if (follow) list.scrollTop = list.scrollHeight;
}
function schedules(s, items) {
  const list = $("#schedules");
  list.replaceChildren(
    ...items.map((item) => {
      const row = element("article", ""),
        detail = element("div", "");
      detail.append(
        element("p", item.goal),
        element(
          "small",
          item.next
            ? "Next · " + new Date(item.next).toLocaleString()
            : item.enabled
              ? "Monitoring"
              : "Inactive",
        ),
      );
      row.append(detail);
      if (item.mode !== "once" || Date.parse(item.at) > Date.now()) {
        const toggle = element("button", item.enabled ? "Pause" : "Resume");
        toggle.onclick = async () => {
          toggle.disabled = true;
          const keys =
            "id conversation revision goal mode zone clock minutes at enabled notify routes travelTime regions nearby calendar web reminder locale".split(
              " ",
            );
          const rule = Object.fromEntries(keys.map((k) => [k, item[k]]));
          rule.enabled = !item.enabled;
          try {
            await request(s, "/v1/harness/companion-checks", {
              method: "PUT",
              body: JSON.stringify(rule),
            });
          } catch (e) {
            if (session === s) notice.textContent = e.message;
          }
          if (session === s) {
            s.lastTasks = 0;
            sync(s);
          }
        };
        row.append(toggle);
      }
      return row;
    }),
  );
  if (!items.length) list.append(element("p", "No schedules yet."));
}
async function sync(s) {
  if (s !== session || s.busy) return;
  s.busy = true;
  clearTimeout(s.timer);
  try {
    if (Date.now() + 60000 > s.expires) {
      const result = await request(
        s,
        "/auth/v1/token?grant_type=refresh_token",
        post({ refresh_token: s.refresh }),
      );
      if (s !== session) return;
      Object.assign(s, {
        token: result.access_token,
        refresh: result.refresh_token,
        expires: Date.now() + result.expires_in * 1000,
      });
    }
    let page;
    do {
      page = await request(
        s,
        "/v1/harness/companion-conversations/sync",
        post({ cursor: s.cursor }),
      );
      if (s !== session) return;
      s.home = page.home;
      for (const row of page.messages) s.rows.set(row.id, row);
      s.cursor = page.cursor;
      if (page.messages.length || !$("#messages").childElementCount) render(s);
    } while (page.more);
    if (s.pending && s.rows.has(s.pending.message_id)) {
      if (input.value.trim() === s.pending.text) input.value = "";
      s.pending = null;
    }
    send.disabled = Boolean(page.active || s.sending);
    notice.textContent = page.active
      ? "Roamorrow is working…"
      : s.pending
        ? "Send again to retry the same message."
        : "";
    if (!s.lastTasks || Date.now() - s.lastTasks > 20000) {
      const feed = await request(
        s,
        "/v1/harness/companion-checks?scope=account&conversation=" + s.home,
      );
      if (s !== session) return;
      schedules(s, feed.items);
      s.lastTasks = Date.now();
    }
  } catch (e) {
    if (session === s) notice.textContent = e.message;
  } finally {
    s.busy = false;
    if (session === s) s.timer = setTimeout(() => sync(s), document.hidden ? 30000 : 4000);
  }
}
$("#composer").onsubmit = async (event) => {
  event.preventDefault();
  const s = session,
    text = input.value.trim();
  if (!s?.home || send.disabled || !text) return;
  if (s.pending?.text !== text) {
    const history = [...s.rows.values()]
      .filter((row) => row.conversation === s.home)
      .sort((a, b) => Date.parse(a.created_at) - Date.parse(b.created_at))
      .slice(-19)
      .map((row) => ({ role: row.role, text: Array.from(row.text).slice(0, 600).join("") }));
    s.pending = {
      conversation_id: s.home,
      run_id: crypto.randomUUID(),
      message_id: crypto.randomUUID(),
      text,
      context: {
        history,
        locale: navigator.language,
        time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone,
      },
    };
  }
  s.sending = send.disabled = input.readOnly = true;
  try {
    await request(s, "/v1/harness/companion-runs", post(s.pending));
    if (s === session) {
      input.value = "";
      s.pending = null;
    }
  } catch {
    if (session === s) notice.textContent = "Checking delivery…";
  } finally {
    if (session === s) {
      s.sending = input.readOnly = false;
      sync(s);
    }
  }
};
document.addEventListener("visibilitychange", () => {
  if (!document.hidden && session) sync(session);
});
