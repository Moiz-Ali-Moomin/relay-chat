"use strict";

const $ = (id) => document.getElementById(id);
const ui = Object.fromEntries([
  "shell", "sidebar", "menu", "new-chat", "history", "connection", "connection-label",
  "signal", "reconnect", "chat-title", "model", "thinking", "scroll", "empty", "messages",
  "notice", "notice-text", "retry", "composer", "message", "send", "stop", "video-mode",
].map((id) => [id, $(id)]));

const storageKey = "relay-chat-v1";
const defaultModel = "qwen3:8b";
const state = loadState();
let connected = false;
let models = [state.model];
let running = null;
let notice = null;
let storageWarning = "";
let frame = 0;
let videoSubmitting = false;
let checkingVideo = false;
const terminalVideo = new Set(["done", "failed"]);

function loadState() {
  const defaults = {chats: [], current: null, model: defaultModel, think: false};
  try {
    const saved = JSON.parse(localStorage.getItem(storageKey));
    if (saved && Array.isArray(saved.chats)) {
      return {
        chats: saved.chats.filter((chat) => chat && typeof chat.id === "string" &&
          typeof chat.title === "string" && Array.isArray(chat.messages)),
        current: saved.current,
        model: typeof saved.model === "string" && saved.model ? saved.model : defaultModel,
        think: saved.think === true,
      };
    }
  } catch {
    // An unavailable storage area still allows an in-memory conversation.
  }
  return defaults;
}

function saveState() {
  try {
    localStorage.setItem(storageKey, JSON.stringify(state));
    storageWarning = "";
  } catch {
    storageWarning = "Your browser could not save chat history. Current chats are still open in this tab.";
  }
}

function node(tag, className, value) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (value !== undefined) element.textContent = value;
  return element;
}

function mark() {
  const icon = node("span", "mark");
  icon.setAttribute("aria-hidden", "true");
  icon.append(node("i"), node("i"), node("i"));
  return icon;
}

function activeChat() {
  return state.chats.find((chat) => chat.id === state.current);
}

function openNav(on) {
  ui.shell.dataset.navOpen = String(on);
  ui.menu.setAttribute("aria-expanded", String(on));
}

function chooseChat(id) {
  state.current = id;
  openNav(false);
  saveState();
  render();
  ui.scroll.scrollTop = ui.scroll.scrollHeight;
}

function drawHistory() {
  const items = state.chats.map((chat) => {
    const row = node("div", "history-row");
    const open = node("button", "open-chat", chat.title);
    open.type = "button";
    open.title = chat.title;
    if (chat.id === state.current) open.setAttribute("aria-current", "true");
    open.addEventListener("click", () => chooseChat(chat.id));

    const remove = node("button", "delete-chat", "×");
    remove.type = "button";
    remove.setAttribute("aria-label", "Delete " + chat.title);
    remove.disabled = running?.chatId === chat.id;
    remove.addEventListener("click", () => {
      if (!window.confirm('Delete "' + chat.title + '" from this browser?')) return;
      state.chats = state.chats.filter((saved) => saved.id !== chat.id);
      if (state.current === chat.id) state.current = null;
      if (notice?.chatId === chat.id) notice = null;
      saveState();
      render();
    });
    row.append(open, remove);
    return row;
  });
  ui.history.replaceChildren(...(items.length ? items : [node("p", "no-history", "No saved chats")]));
}

function appendInline(parent, value) {
  const pattern = /(\x60[^\x60\n]+\x60|\*\*[^*\n]+\*\*|\*[^*\n]+\*|\[[^\]\n]+\]\(https?:\/\/[^ )]+\))/g;
  let offset = 0;
  for (const match of value.matchAll(pattern)) {
    parent.append(document.createTextNode(value.slice(offset, match.index)));
    const token = match[0];
    if (token.charCodeAt(0) === 96) {
      parent.append(node("code", null, token.slice(1, -1)));
    } else if (token.startsWith("**")) {
      parent.append(node("strong", null, token.slice(2, -2)));
    } else if (token.startsWith("*")) {
      parent.append(node("em", null, token.slice(1, -1)));
    } else {
      const split = token.lastIndexOf("](");
      const link = node("a", null, token.slice(1, split));
      try {
        const target = new URL(token.slice(split + 2, -1));
        if (target.protocol !== "http:" && target.protocol !== "https:") throw new Error();
        link.href = target.href;
        link.target = "_blank";
        link.rel = "noopener noreferrer";
        parent.append(link);
      } catch {
        parent.append(document.createTextNode(token));
      }
    }
    offset = match.index + token.length;
  }
  parent.append(document.createTextNode(value.slice(offset)));
}

function copyButton(value, label = "Copy") {
  const button = node("button", "secondary", label);
  button.type = "button";
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(value);
      button.textContent = "Copied";
    } catch {
      button.textContent = "Copy unavailable";
    }
    setTimeout(() => { button.textContent = label; }, 1500);
  });
  return button;
}

function codeBlock(language, value) {
  const block = node("div", "code-block");
  const header = node("div", "code-head");
  header.append(node("span", null, language || "Code"), copyButton(value, "Copy code"));
  const pre = node("pre");
  pre.append(node("code", null, value));
  block.append(header, pre);
  return block;
}

const fence = /^\s*\x60{3}([\w+.#-]*)\s*$/;
const listItem = /^\s*(?:([-+*])|(\d+)[.)])\s+(.*)$/;

function markdown(value) {
  const output = document.createDocumentFragment();
  const lines = value.replace(/\r\n?/g, "\n").split("\n");
  let paragraph = [];
  let list = null;

  function flushParagraph() {
    if (!paragraph.length) return;
    const block = node("p");
    appendInline(block, paragraph.join("\n"));
    output.append(block);
    paragraph = [];
  }

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    const opening = line.match(fence);
    const heading = line.match(/^\s*(#{1,6})\s+(.+)$/);
    const item = line.match(listItem);
    if (opening) {
      flushParagraph();
      list = null;
      const code = [];
      while (index + 1 < lines.length && !fence.test(lines[index + 1])) {
        code.push(lines[++index]);
      }
      if (index + 1 < lines.length) index += 1;
      output.append(codeBlock(opening[1], code.join("\n")));
    } else if (heading) {
      flushParagraph();
      list = null;
      const block = node("h" + Math.min(heading[1].length + 2, 5));
      appendInline(block, heading[2]);
      output.append(block);
    } else if (item) {
      flushParagraph();
      const tag = item[2] ? "OL" : "UL";
      if (!list || list.tagName !== tag) {
        list = node(tag.toLowerCase());
        if (item[2]) list.start = Number(item[2]);
        output.append(list);
      }
      const block = node("li");
      appendInline(block, item[3]);
      list.append(block);
    } else if (line.startsWith("> ")) {
      flushParagraph();
      list = null;
      const block = node("blockquote");
      appendInline(block, line.slice(2));
      output.append(block);
    } else if (line.trim()) {
      list = null;
      paragraph.push(line);
    } else {
      list = null;
      flushParagraph();
    }
  }
  flushParagraph();
  return output;
}

function messageElement(message, pending = false) {
  const human = message.role === "user";
  const article = node("article", "message message--" + message.role);
  const head = node("div", "message-head");
  if (!human) head.append(mark());
  head.append(node("strong", null, human ? "You" : message.model || "Qwen"));
  article.append(head);
  if (message.thinking) {
    const details = node("details", "thoughts");
    details.append(node("summary", null, "Reasoning"), node("p", null, message.thinking));
    article.append(details);
  }
  const body = node("div", "message-body");
  if (human) {
    body.textContent = message.content;
  } else if (message.content) {
    body.append(markdown(message.content));
  } else if (pending) {
    body.append(node("div", "waiting", message.thinking ? "Thinking…" : "Waiting for Qwen…"));
  }
  article.append(body);
  if (message.videoId && message.videoState === "done") {
    const link = node("a", "secondary video-download", "Download MP4");
    link.href = "/api/video/" + encodeURIComponent(message.videoId) + "/file";
    body.append(link);
  }
  if (!human && !pending && message.content) {
    const actions = node("div", "reply-actions");
    actions.append(copyButton(message.content, "Copy response"));
    article.append(actions);
  }
  return article;
}

function drawMessages() {
  const follow = ui.scroll.scrollHeight - ui.scroll.clientHeight - ui.scroll.scrollTop < 90;
  const chat = activeChat();
  const pending = chat && running?.chatId === chat.id;
  const openReasoning = Array.from(ui.messages.querySelectorAll(".thoughts"))
    .map((details) => details.open);
  document.title = chat ? chat.title + " · Relay Chat" : "Relay Chat";
  ui["chat-title"].textContent = chat?.title ?? "New chat";
  ui["chat-title"].title = ui["chat-title"].textContent;
  ui.empty.hidden = Boolean(chat?.messages.length || pending);
  const articles = (chat?.messages ?? []).map((message) => messageElement(message));
  if (pending) articles.push(messageElement(running.reply, true));
  ui.messages.replaceChildren(...articles);
  ui.messages.querySelectorAll(".thoughts").forEach((details, index) => {
    details.open = openReasoning[index] ?? false;
  });
  if (follow) ui.scroll.scrollTop = ui.scroll.scrollHeight;
}

function scheduleMessages() {
  if (frame) return;
  frame = requestAnimationFrame(() => {
    frame = 0;
    drawMessages();
  });
}

function drawControls() {
  ui.send.hidden = Boolean(running);
  const mode = ui["video-mode"].value;
  ui.send.disabled = videoSubmitting || (mode === "chat" && !connected) || !ui.message.value.trim();
  ui["video-mode"].disabled = Boolean(running) || videoSubmitting;
  const messaging = mode === "chat";
  ui.model.hidden = ui.thinking.parentElement.hidden = !messaging;
  ui.message.maxLength = messaging ? 120000 : 1800;
  ui.message.placeholder = messaging ? "Message Qwen…" :
    mode === "demo" ? "Ask to render the museum demo…" : "Describe the motion for the museum shot…";
  ui.message.setAttribute("aria-label", messaging ? "Message Qwen" : "Video prompt");
  ui.stop.hidden = !running;
  ui.stop.disabled = Boolean(running?.stopping);
  ui.model.disabled = Boolean(running);
  ui.thinking.disabled = Boolean(running);
  const relevant = notice && (notice.chatId === state.current || (notice.chatId === null && messaging));
  ui.notice.hidden = !relevant && !storageWarning;
  ui["notice-text"].textContent = relevant ? notice.text : storageWarning;
  ui.retry.hidden = !relevant || !notice.retry;
  ui.retry.disabled = Boolean(running);
}

function render() {
  drawHistory();
  drawMessages();
  drawControls();
}

function resizeComposer() {
  ui.message.style.height = "0";
  ui.message.style.height = Math.min(ui.message.scrollHeight + 1, 168) + "px";
  drawControls();
}

function renderModels() {
  ui.model.replaceChildren(...models.map((name) => {
    const option = node("option", null, name);
    option.value = name;
    return option;
  }));
  ui.model.value = state.model;
}

async function checkConnection() {
  ui.reconnect.disabled = true;
  ui.signal.dataset.state = "waiting";
  ui["connection-label"].textContent = "Checking connection…";
  try {
    const response = await fetch("/api/models");
    const payload = await response.json();
    if (!response.ok) throw new Error(payload.error);
    if (!payload.models.length) throw new Error("Ollama is reachable. No models are installed in this Kaggle session.");
    models = payload.models;
    if (!models.includes(state.model)) state.model = models.includes(defaultModel) ? defaultModel : models[0];
    renderModels();
    saveState();
    connected = true;
    ui.signal.dataset.state = "online";
    ui["connection-label"].textContent = "Kaggle connected";
    if (notice?.chatId === null) notice = null;
  } catch (error) {
    connected = false;
    ui.signal.dataset.state = "offline";
    ui["connection-label"].textContent = "Kaggle disconnected";
    if (notice?.chatId == null) {
      notice = {chatId: null, text: error.message || "Check your SSH connection."};
    }
  } finally {
    ui.reconnect.disabled = false;
    drawControls();
  }
  return connected;
}

function request(path, payload, signal) {
  return fetch(path, {
    method: "POST", headers: {"Content-Type": "application/json"},
    body: JSON.stringify(payload), signal,
  });
}

async function readEvents(response, run) {
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let finished = false;

  function consume(line) {
    if (!line.trim()) return;
    const event = JSON.parse(line);
    if (event.error) throw new Error(event.error);
    run.reply.content += event.message?.content ?? "";
    run.reply.thinking += event.message?.thinking ?? "";
    if (event.done) finished = true;
    if (state.current === run.chatId) scheduleMessages();
  }

  try {
    while (true) {
      const {done, value} = await reader.read();
      buffer += done ? decoder.decode() : decoder.decode(value, {stream: true});
      const lines = buffer.split("\n");
      buffer = lines.pop();
      lines.forEach(consume);
      if (done) break;
    }
    consume(buffer);
    if (!finished) throw new Error("The connection closed before Qwen finished.");
    if (!run.reply.content.trim()) throw new Error("The model returned an empty reply. Try again.");
  } finally {
    try { await reader.cancel(); } catch { /* The request is already closed. */ }
    reader.releaseLock();
  }
}

async function generate(chat) {
  if (running || !connected) return;
  const run = {
    id: crypto.randomUUID(), chatId: chat.id, controller: new AbortController(),
    reply: {role: "assistant", model: state.model, content: "", thinking: ""},
    stopping: false,
  };
  running = run;
  notice = null;
  render();
  ui.scroll.scrollTop = ui.scroll.scrollHeight;
  try {
    const response = await request("/api/chat", {
      requestId: run.id, model: state.model, think: state.think,
      messages: chat.messages.filter((message) => !message.partial && !message.video).map(({role, content}) => ({role, content})),
    }, run.controller.signal);
    if (!response.ok) {
      const payload = await response.json();
      throw new Error(payload.error || "Qwen could not start a reply.");
    }
    await readEvents(response, run);
    chat.messages.push(run.reply);
  } catch (error) {
    if (run.reply.content.trim()) chat.messages.push({...run.reply, partial: true});
    const text = run.stopping ? "Reply stopped." : error.message || "The reply could not finish.";
    notice = {chatId: chat.id, text, retry: true};
  } finally {
    running = null;
    saveState();
    render();
  }
}

function applyVideoStatus(message, job) {
  const content = job.notebook && job.state === "failed"
    ? job.message + " [Open the Kaggle notebook](" + job.notebook + ")"
    : job.message;
  if (message.videoState === job.state && message.content === content) return false;
  message.videoState = job.state;
  message.content = content;
  return true;
}

async function submitVideo(chat, mode, prompt) {
  const message = {
    role: "assistant", model: "Relay Video", video: true, videoId: crypto.randomUUID(),
    videoState: "queued", content: "Starting video job…",
  };
  chat.messages.push(message);
  notice = null;
  videoSubmitting = true;
  saveState();
  render();
  ui.scroll.scrollTop = ui.scroll.scrollHeight;
  try {
    const response = await request("/api/video", {id: message.videoId, mode, prompt});
    const job = await response.json();
    if (response.ok) {
      applyVideoStatus(message, job);
    } else {
      applyVideoStatus(message, {state: "failed", message: job.error || "The video could not start."});
    }
  } catch {
    message.content = "Checking whether the VPS accepted the video job…";
  } finally {
    videoSubmitting = false;
    saveState();
    render();
  }
}

async function checkVideos() {
  if (checkingVideo || videoSubmitting) return;
  const pending = state.chats.flatMap((chat) => chat.messages)
    .filter((message) => message.videoId && !terminalVideo.has(message.videoState));
  if (!pending.length) return;
  checkingVideo = true;
  let changed = false;
  try {
    for (const message of pending) {
      try {
        const response = await fetch("/api/video/" + encodeURIComponent(message.videoId));
        if (response.ok) changed = applyVideoStatus(message, await response.json()) || changed;
        if (response.status === 404) {
          changed = applyVideoStatus(message, {state: "failed", message: "The VPS did not find this video job. Send the prompt again to retry."}) || changed;
        }
      } catch { /* Try again at the next status check. */ }
    }
  } finally {
    checkingVideo = false;
    if (changed) {
      saveState();
      drawMessages();
    }
  }
}

async function setupVideoModes() {
  try {
    const response = await fetch("/api/video");
    if (!response.ok) return;
    const options = await response.json();
    for (const option of Array.from(ui["video-mode"].options).slice(1)) {
      option.disabled = options[option.value] !== true;
    }
    ui["video-mode"].hidden = !options.demo && !options.kaggle;
  } catch { /* Qwen remains available if video is disabled. */ }
}

ui["video-mode"].addEventListener("change", drawControls);
void setupVideoModes();
void checkVideos();
setInterval(checkVideos, 4000);

ui.composer.addEventListener("submit", (event) => {
  event.preventDefault();
  const content = ui.message.value.trim();
  const mode = ui["video-mode"].value;
  if (!content || running || videoSubmitting || (mode === "chat" && !connected)) return;
  let chat = activeChat();
  if (!chat) {
    const shortened = content.replace(/\s+/g, " ");
    const title = shortened.length > 44 ? shortened.slice(0, 43) + "…" : shortened;
    chat = {id: crypto.randomUUID(), title, messages: []};
    state.chats.unshift(chat);
    state.current = chat.id;
  }
  chat.messages.push({role: "user", content, ...(mode === "chat" ? {} : {video: true})});
  ui.message.value = "";
  resizeComposer();
  saveState();
  if (mode === "chat") void generate(chat);
  else void submitVideo(chat, mode, content);
});

ui.stop.addEventListener("click", async () => {
  const run = running;
  if (!run || run.stopping) return;
  run.stopping = true;
  drawControls();
  try {
    await request("/api/stop", {requestId: run.id}, AbortSignal.timeout(1500));
  } catch {
    // Also close the browser stream if the local server cannot acknowledge.
  } finally {
    run.controller.abort();
  }
});

ui.retry.addEventListener("click", async () => {
  const chat = activeChat();
  if (!chat || running) return;
  if (!await checkConnection() || state.current !== chat.id || running) {
    drawControls();
    return;
  }
  if (chat.messages.at(-1)?.partial) chat.messages.pop();
  saveState();
  void generate(chat);
});

ui.message.addEventListener("input", resizeComposer);
ui.message.addEventListener("keydown", (event) => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    if (!ui.send.disabled && !running) ui.composer.requestSubmit();
  }
});
ui["new-chat"].addEventListener("click", () => {
  chooseChat(null);
  ui.message.value = "";
  resizeComposer();
  ui.message.focus();
});
ui.menu.addEventListener("click", () => openNav(ui.shell.dataset.navOpen !== "true"));
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && ui.shell.dataset.navOpen === "true") {
    openNav(false);
    ui.menu.focus();
  }
});
ui.reconnect.addEventListener("click", checkConnection);
ui.model.addEventListener("change", () => { state.model = ui.model.value; saveState(); });
ui.thinking.addEventListener("change", () => { state.think = ui.thinking.checked; saveState(); });
document.querySelectorAll("[data-prompt]").forEach((button) => {
  button.addEventListener("click", () => {
    ui.message.value = button.dataset.prompt;
    resizeComposer();
    ui.message.focus();
  });
});

ui.thinking.checked = state.think;
renderModels();
render();
resizeComposer();
void checkConnection();
