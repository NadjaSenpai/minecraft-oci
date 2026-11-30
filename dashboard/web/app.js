"use strict";

const $ = (s) => document.querySelector(s);

let toastTimer = null;
function toast(msg, ok = true) {
  const t = $("#toast");
  t.textContent = msg;
  t.style.borderColor = ok ? "#3a3f4d" : "#b03a3a";
  t.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => t.classList.remove("show"), 4000);
}

// 状態を変えるリクエストには X-Dashboard-Request を付ける (サーバー側の CSRF 対策)。
async function api(method, path, body) {
  const opt = { method, headers: {} };
  if (method !== "GET") opt.headers["X-Dashboard-Request"] = "1";
  if (body !== undefined) {
    opt.headers["Content-Type"] = "application/json";
    opt.body = JSON.stringify(body);
  }
  const res = await fetch(path, opt);
  let data = null;
  try { data = await res.json(); } catch (_) {}
  if (!res.ok) throw new Error((data && data.error) || ("HTTP " + res.status));
  return data;
}

function el(tag, props = {}, ...children) {
  const e = document.createElement(tag);
  Object.assign(e, props);
  e.append(...children);
  return e;
}

// --- status / power ----------------------------------------------------------

async function refreshStatus() {
  try {
    const s = await api("GET", "/api/status");
    const dot = $("#dot");
    dot.classList.toggle("on", s.running);
    dot.classList.toggle("off", !s.running);
    $("#state").textContent = (s.state || "") + (s.version ? " · " + s.version : "");
    $("#user").textContent = s.user || "";
  } catch (e) {
    $("#state").textContent = "(状態取得失敗: " + e.message + ")";
  }
}

const POWER_CONFIRM = {
  stop: "サーバーを停止します。プレイ中の人は切断されます。よろしいですか?",
  restart: "サーバーを再起動します。プレイ中の人は切断されます。よろしいですか?",
};

document.querySelectorAll("[data-power]").forEach((btn) => {
  btn.addEventListener("click", async () => {
    const action = btn.getAttribute("data-power");
    if (POWER_CONFIRM[action] && !confirm(POWER_CONFIRM[action])) return;
    btn.disabled = true;
    try {
      await api("POST", "/api/power/" + action);
      toast(action + " を指示しました (反映まで少しかかります)");
    } catch (e) {
      toast(e.message, false);
    } finally {
      btn.disabled = false;
      setTimeout(refreshStatus, 1500);
    }
  });
});

// --- console -----------------------------------------------------------------

function initConsole() {
  const box = $("#console");
  const es = new EventSource("/api/console/stream");
  es.onmessage = (ev) => {
    const atBottom = box.scrollTop + box.clientHeight >= box.scrollHeight - 30;
    box.appendChild(el("div", { className: "l", textContent: ev.data }));
    while (box.childElementCount > 1000) box.removeChild(box.firstChild);
    if (atBottom) box.scrollTop = box.scrollHeight;
  };
  es.onerror = () => {}; // EventSource は自動再接続する

  const history = [];
  let hpos = 0;
  async function send() {
    const inp = $("#cmd");
    const cmd = inp.value.trim();
    if (!cmd) return;
    try {
      await api("POST", "/api/console", { command: cmd });
      history.push(cmd);
      hpos = history.length;
      inp.value = "";
    } catch (e) {
      toast(e.message, false);
    }
  }
  $("#send").addEventListener("click", send);
  $("#cmd").addEventListener("keydown", (e) => {
    if (e.key === "Enter") send();
    else if (e.key === "ArrowUp" && hpos > 0) { e.preventDefault(); e.target.value = history[--hpos]; }
    else if (e.key === "ArrowDown" && hpos < history.length) { e.preventDefault(); e.target.value = history[++hpos] || ""; }
  });
}

// --- config ------------------------------------------------------------------

const ENUMS = {
  difficulty: ["peaceful", "easy", "normal", "hard"],
  gamemode: ["survival", "creative", "adventure", "spectator"],
  pvp: ["true", "false"],
  hardcore: ["true", "false"],
};
const NUMS = ["max-players", "view-distance", "simulation-distance"];

async function loadConfig() {
  const data = await api("GET", "/api/config");
  const grid = $("#cfg");
  grid.innerHTML = "";
  $("#cfg-note").textContent =
    "pvp はゲームルール (稼働中のみ設定可・world に保存されるため現在値は表示できません)。motd は &a 等でカラー。" +
    "motd / max-players / 距離 / hardcore は再起動で反映。online-mode / white-list は保護のため編集不可。";

  Object.keys(data.config).forEach((key) => {
    const val = data.config[key] || "";
    let input;
    if (ENUMS[key]) {
      input = el("select");
      if (!val) input.appendChild(el("option", { value: "", textContent: key === "pvp" ? "(ゲームルール)" : "(未設定)" }));
      ENUMS[key].forEach((o) => input.appendChild(el("option", { value: o, textContent: o, selected: o === val })));
    } else {
      input = el("input", { type: NUMS.includes(key) ? "number" : "text", value: val });
      if (key === "motd") input.maxLength = 256;
    }
    const save = el("button", { textContent: "保存" });
    save.addEventListener("click", async () => {
      if (input.value === "") { toast("値を入力・選択してください", false); return; }
      save.disabled = true;
      try {
        const r = await api("POST", "/api/config", { key, value: String(input.value) });
        toast(key + ": " + (r.note || "保存"));
      } catch (e) {
        toast(e.message, false);
      } finally {
        save.disabled = false;
      }
    });
    grid.append(el("div", { textContent: key }), input, save);
  });
}

// --- whitelist ---------------------------------------------------------------

async function loadWhitelist() {
  const list = await api("GET", "/api/whitelist");
  const tb = $("#wl-list");
  tb.innerHTML = "";
  (list || []).forEach((e) => {
    const del = el("button", { textContent: "削除", className: "small" });
    del.addEventListener("click", async () => {
      if (!confirm(e.name + " を whitelist から削除しますか?")) return;
      try {
        await api("DELETE", "/api/whitelist/" + encodeURIComponent(e.uuid));
        toast("削除: " + e.name);
        loadWhitelist();
      } catch (err) {
        toast(err.message, false);
      }
    });
    tb.appendChild(el("tr", {},
      el("td", { textContent: e.name }),
      el("td", { textContent: e.uuid, className: "muted" }),
      el("td", {}, del)));
  });
}

$("#wl-add").addEventListener("click", async () => {
  const name = $("#wl-name").value.trim();
  if (!name) return;
  const bedrock = $("#wl-bedrock").checked;
  $("#wl-add").disabled = true;
  try {
    const r = await api("POST", "/api/whitelist", { name, bedrock });
    toast("追加: " + r.name + (r.reloaded ? " (即反映)" : " (次回起動時)"));
    $("#wl-name").value = "";
    loadWhitelist();
  } catch (e) {
    toast(e.message, false);
  } finally {
    $("#wl-add").disabled = false;
  }
});

// --- backups -----------------------------------------------------------------

function fmtSize(n) {
  if (n > 1 << 30) return (n / (1 << 30)).toFixed(1) + " GB";
  if (n > 1 << 20) return (n / (1 << 20)).toFixed(1) + " MB";
  return (n / 1024).toFixed(0) + " KB";
}

async function loadBackups() {
  const list = await api("GET", "/api/backups");
  const tb = $("#bk-list");
  tb.innerHTML = "";
  (list || []).forEach((b) => {
    const del = el("button", { textContent: "削除", className: "small" });
    del.addEventListener("click", async () => {
      if (!confirm(b.name + " を削除しますか? (元に戻せません)")) return;
      try {
        await api("DELETE", "/api/backups/" + encodeURIComponent(b.name));
        toast("削除: " + b.name);
        loadBackups();
      } catch (e) {
        toast(e.message, false);
      }
    });
    tb.appendChild(el("tr", {},
      el("td", { textContent: b.name }),
      el("td", { textContent: fmtSize(b.size), className: "muted" }),
      el("td", {}, el("a", { href: "/api/backups/" + encodeURIComponent(b.name), textContent: "ダウンロード" })),
      el("td", {}, del)));
  });
}

$("#bk-run").addEventListener("click", async () => {
  const btn = $("#bk-run");
  btn.disabled = true;
  toast("バックアップ中... (world の大きさによっては数分かかります)");
  try {
    await api("POST", "/api/backup");
    toast("バックアップ完了");
    loadBackups();
  } catch (e) {
    toast(e.message, false);
  } finally {
    btn.disabled = false;
  }
});

// --- players -----------------------------------------------------------------

async function loadPlayers() {
  const box = $("#players");
  const count = $("#players-count");
  try {
    const p = await api("GET", "/api/players");
    box.innerHTML = "";
    if (!p.available) {
      count.textContent = "(サーバー停止中)";
      return;
    }
    count.textContent = p.online + " / " + p.max;
    const names = p.players || [];
    if (names.length === 0) {
      box.appendChild(el("span", { className: "muted", textContent: p.online > 0 ? "(名前サンプルなし)" : "誰もいません" }));
      return;
    }
    names.forEach((n) => box.appendChild(el("span", { className: "chip", textContent: n })));
  } catch (e) {
    count.textContent = "(取得失敗)";
  }
}

// --- boot --------------------------------------------------------------------

initConsole();
refreshStatus();
loadConfig().catch((e) => toast(e.message, false));
loadWhitelist().catch((e) => toast(e.message, false));
loadBackups().catch(() => {});
loadPlayers().catch(() => {});
setInterval(refreshStatus, 5000);
setInterval(loadPlayers, 10000);
