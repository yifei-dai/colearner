// Chat panel. Swift drives it through window.CL.*; it talks back with post({type, ...}).
(function () {
  "use strict";

  const $ = (s) => document.querySelector(s);
  const log = $("#log");
  const input = $("#input");
  const sendBtn = $("#btn-send");
  const voiceBtn = $("#btn-voice");
  const replyBtn = $("#reply-btn");

  // One click = the whole slide. The same buttons mean what else goes with the question, in this order: a selected
  // area, a quoted walkthrough passage, attached screenshots.
  const VIS_RULES =
    "Make ONE self-contained interactive visual as a single ```html code block (inline SVG or canvas + vanilla JS, " +
    "sliders or buttons where they help, no external files). After the block, say in 2-3 sentences what to look at and what to try.";
  function quick(action) {
    const explain = action === "explain";
    const unit = isWeb() ? "page" : "slide";
    if (state.area) {
      return explain
        ? { display: "Explain this area", prompt:
            "Explain the selected area of this " + unit + " (the attached crop). Start with the one-sentence takeaway. Then go through " +
            "it piece by piece: define every symbol and say in words what each equation or figure means. Relate it to the rest " +
            "of the " + unit + " only where that helps." }
        : { display: "Visualize this area", prompt: "Visualize the idea in the selected area of this " + unit + " (the attached crop). " + VIS_RULES };
    }
    const q = quoted();
    if (q && q.kind === "reply") {
      return explain
        ? { display: "Explain this part", prompt:
            "Explain the part of the answer I quoted in more depth. Start with the one-sentence takeaway. Then go through it " +
            "step by step: define every symbol and say in words what each equation means." }
        : { display: "Visualize this part", prompt: "Visualize the idea in the part of the answer I quoted. " + VIS_RULES };
    }
    if (q) {
      const from = q.kind === "notes" ? "the notes" : "the walkthrough";
      return explain
        ? { display: "Explain this passage", prompt:
            "Explain the passage I quoted from " + from + ". Start with the one-sentence takeaway. Then go through it piece by " +
            "piece: define every symbol and say in words what each equation means. Connect it to the slides where that helps, " +
            "and say so if it disagrees with them." }
        : { display: "Visualize this passage", prompt: "Visualize the idea in the passage I quoted from " + from + ". " + VIS_RULES };
    }
    const n = pics().length;
    if (n) {
      const shot = n > 1 ? "screenshots" : "screenshot", it = n > 1 ? "them" : "it";
      return explain
        ? { display: "Explain the " + shot, prompt:
            "Explain the attached " + shot + ". Start with the one-sentence takeaway. Then go through " + it + " piece by piece: " +
            "define every symbol and say in words what each equation or figure means. Relate " + it +
            (isWeb() ? " to the page I'm reading " : " to this deck's slides ") + "where that helps." }
        : { display: "Visualize the " + shot, prompt: "Visualize the key idea in the attached " + shot + ". " + VIS_RULES };
    }
    if (isWeb()) {
      return explain
        ? { display: "Explain what’s shown", prompt:
            "Explain the part of this page I have on screen. Start with the one-sentence takeaway. Then go through it piece by " +
            "piece: define every symbol, say in words what each equation or figure means, and connect it to the rest of the " +
            "page when that helps." }
        : { display: "Visualize what’s shown", prompt: "Visualize the key idea of the part of this page I have on screen. " + VIS_RULES };
    }
    return explain
      ? { display: "Explain this slide", prompt:
          "Explain this slide to me. Start with the one-sentence takeaway. Then go through it piece by piece: define every " +
          "symbol, say in words what each equation or figure means, and connect it to the slides just before and after when that helps." }
      : { display: "Visualize this slide", prompt: "Visualize the key idea of this slide. " + VIS_RULES };
  }

  const NAMES = { claude: "Claude", codex: "ChatGPT" };

  // messages = the whole conversation about the deck; each carries the slide it was asked on.
  // images/quote: what waits in the chat box for the next question ([{id, label, thumb}], {id, source, section?, text, kind}).
  let state = { hasDeck: false, kind: "slides", deckTitle: "", deckPath: "", page: 0, pageCount: 0, messages: [], pages: [], provider: "claude",
                conversation: null, history: [], area: null, images: [], quote: null, processing: 0 };
  // Voice input (see "voice input" below). voice: what the app is doing, {supported, phase: "off" | "starting" |
  // "listening" | "finishing" (the last words settle), session}. dictation: where a session's words go in the box:
  // value[start, start + len) is the transcript as last written (with the spaces that set it off from the text around
  // it) and `end` where the cursor was left after it; null when nothing is being written (no session, or typing or
  // sending took the box back: what the session reports after that is dropped). anchored: the newest session that
  // got a place in the box.
  // sendAfter: the session whose words Enter or Send is waiting for (asked as soon as they are settled).
  let voice = { supported: false, phase: "off", session: 0 };
  let dictation = null;
  let anchored = 0;
  let sendAfter = 0;
  let viewAll = false;   // "This slide" (default) or "All"
  function visible(m) { return viewAll || m.page == null || m.page === state.page; }
  // A web tab (state.kind "web"): pages instead of slides. Questions keep the page's number in the book; its title
  // comes in state.pageLabels.
  function isWeb() { return state.kind === "web"; }
  /// "slide 4"; in a web tab the page's title ("page 4" until it has one).
  function pageName(p) {
    if (!isWeb()) return "slide " + p;
    const t = state.pageLabels && state.pageLabels[String(p)];
    return typeof t === "string" && t.trim() ? t.trim() : "page " + p;
  }
  function clip(s, n) { return s.length > n ? s.slice(0, n - 1).trimEnd() + "…" : s; }
  // The app owns the pictures and the quote (by id); the page shows them and says which ones a question took.
  function pics() {
    return Array.isArray(state.images) ? state.images.filter((i) => i && typeof i.id === "string") : [];
  }
  function quoted() {
    const q = state.quote;
    return q && typeof q === "object" && typeof q.id === "string" && typeof q.text === "string" && q.text ? q : null;
  }
  // {claude: {models:[{id,label}], model, efforts:[...], effort}, codex: {...}} — from Swift
  let config = {};
  // Signing an assistant in again after its login expired: {claude: "idle"|"waiting"|"signedIn"|"failed", codex: …}.
  let signIn = {};
  const elById = new Map();
  const pendingRender = new Map();
  let rafQueued = false;
  let pendingReveal = null, highlightedMessageID = null, highlightTimer = null;

  // Page errors go to the app's log (Console.app / stderr) instead of disappearing.
  window.addEventListener("error", (e) => post({ type: "jsError", message: String(e.message) + " @" + e.lineno + ":" + e.colno }));

  function post(msg) {
    try {
      window.webkit.messageHandlers.cl.postMessage(msg);
    } catch (e) {
      console.log("[post]", JSON.stringify(msg));
    }
  }

  // ---------- rendering ----------
  // Whether the conversation follows its end: near the bottom when it last scrolled up, or back at it since. A taller
  // chat box (a quote, pictures, which take their width only once loaded, the area, a longer question) or a shorter
  // window shortens the conversation without scrolling it, so one that was following is pinned again. Only a scroll up
  // stops it: the scroll event of the last pin can arrive after the chat box grew.
  let following = true, lastTop = 0;
  function nearBottom() {
    return log.scrollHeight - log.scrollTop - log.clientHeight < 80;
  }
  function toBottom() {
    log.scrollTop = log.scrollHeight;
    following = true;
  }
  log.addEventListener("scroll", () => {
    following = log.scrollTop < lastTop ? nearBottom() : following || nearBottom();
    lastTop = log.scrollTop;
  }, { passive: true });
  new ResizeObserver(() => { if (following) toBottom(); }).observe(log);

  // Busy = an assistant you are about to ask is still answering. In Both mode Claude usually finishes
  // first; a follow-up to Claude alone shouldn't have to wait for ChatGPT.
  function asking() {
    return state.provider === "both" ? ["claude", "codex"] : [state.provider];
  }
  function busy() {
    const who = asking();
    return state.messages.some((m) => m.role === "assistant" && m.status === "streaming" && who.includes(m.provider));
  }
  /// "Claude is answering on slide 7" ("Claude and ChatGPT are answering on slide 7") when that answer isn't on screen.
  function busyNote() {
    const away = state.messages.filter((m) => m.role === "assistant" && m.status === "streaming" && !visible(m));
    const byPage = new Map();
    for (const m of away) byPage.set(m.page, (byPage.get(m.page) || new Set()).add(NAMES[m.provider]));
    return Array.from(byPage, ([page, who]) => Array.from(who).join(" and ") + (who.size > 1 ? " are" : " is") + " answering on "
      + (isWeb() ? "“" + clip(pageName(page), 40) + "”" : "slide " + page)).join(" · ");
  }

  function renderHeader() {
    // The deck and slide are on the tab and in the window title, plan usage in the app's Usage menu: the header has only
    // the view toggle (left) and History, New chat and Search (right).
    for (const b of document.querySelectorAll("#viewseg button")) {
      b.classList.toggle("on", (b.dataset.v === "all") === viewAll);
      if (b.dataset.v === "slide") {
        b.textContent = isWeb() ? "This page" : "This slide";
        b.title = isWeb() ? "Messages asked on this page" : "Messages asked on this slide";
      } else {
        b.title = isWeb() ? "The whole conversation about this web book" : "The whole conversation about this deck";
      }
    }
    $(".others-label").textContent = isWeb() ? "Also asked on pages:" : "Also asked on slides:";
    $("#viewseg").hidden = $("#head-actions").hidden = !state.hasDeck;
    const others = viewAll ? [] : (state.pages || []).filter((p) => p !== state.page);
    const box = $("#others");
    const list = $("#others-list");
    const sig = (isWeb() ? "w" : "s") + others.map((p) => p + (isWeb() ? ":" + pageName(p) : "")).join(",");
    if (list.dataset.sig !== sig) {
      list.dataset.sig = sig;
      list.textContent = "";
      for (const p of others) {
        const b = document.createElement("button");
        b.className = "pg";
        b.textContent = isWeb() ? clip(pageName(p), 28) : p;
        b.title = isWeb() ? "Go back to “" + pageName(p) + "”" : "Go to slide " + p;
        b.onclick = () => post({ type: "gotoSlide", page: p });
        list.appendChild(b);
      }
    }
    box.hidden = !others.length;
    // An answer running where it isn't on screen is named next to Stop (what goes with a question is in the box's
    // placeholder and above it, so there is no line for that).
    const note = state.hasDeck ? busyNote() : "";
    const away = $("#away");
    if (away.textContent !== note) { away.textContent = note; away.title = note; }
    $("#btn-area").title = isWeb() ? "Drag a box over part of the page (or hold ⌥ and drag on the page; ⌘⇧A)"
      : "Drag a box over part of the slide (or hold ⌥ and drag on the slide; ⌘⇧A)";
    for (const b of document.querySelectorAll("#providers button")) {
      const on = b.dataset.p === state.provider;
      b.classList.toggle("on", on);
      b.setAttribute("aria-checked", on ? "true" : "false");
    }
    renderPickers();
    const isBusy = busy();
    sendBtn.textContent = isBusy ? "Stop" : "Send";
    sendBtn.classList.toggle("stop", isBusy);
    sendBtn.disabled = !state.hasDeck;
    // Picking an area or a picture for the next question is fine while an answer streams.
    for (const c of document.querySelectorAll("#quick .chip"))
      c.disabled = !state.hasDeck || (isBusy && c.id !== "btn-area" && c.id !== "btn-attach");
    const ex = document.querySelector('.chip[data-action="explain"]'), vi = document.querySelector('.chip[data-action="visualize"]');
    ex.textContent = quick("explain").display;
    vi.textContent = quick("visualize").display;
    const ph = placeholder();
    if (input.placeholder !== ph) input.placeholder = ph;
    renderVoice();
    const ab = $("#areabox");
    if (state.area) {
      $("#area-img").src = state.area.thumb;
      $("#area-label").textContent = isWeb() ? "Area of this page" : "Area of slide " + state.area.page;
      ab.hidden = false;
    } else ab.hidden = true;
    renderAttachments();
    syncButtonsPop();
    fitAway();   // once the model buttons and Send are as they will be
  }

  /// The note about an answer running elsewhere: next to Stop where the bar has room for it, else on a line of its own
  /// under the bar (both model buttons in a narrow chat).
  function fitAway() {
    const away = $("#away");
    away.classList.remove("below");
    if (away.textContent && away.scrollWidth > away.clientWidth + 1) away.classList.add("below");
  }
  function placeholder() {
    const n = pics().length;
    const q = quoted();
    const what = state.area ? "the selected area" : q ? (q.kind === "reply" ? "the quoted part" : "the passage")
      : n > 1 ? "the screenshots" : n ? "the screenshot" : isWeb() ? "this page" : "this slide";
    if (voice.phase === "listening") return "Listening… ask about " + what + " out loud  (Enter to send)";
    return "Ask about " + what + "…  (Enter to send, Shift+Enter for a new line)";
  }

  // ---------- pictures and a quoted passage waiting in the chat box ----------
  /// "From Lecture 3 Walkthrough › Topic 2 › Rotation matrices" (a notes quote names the notes).
  function quoteFrom(q) {
    const source = String(q.source || "").trim() || (q.kind === "notes" ? "the notes" : "the walkthrough");
    const section = String(q.section || "").trim();
    return "From " + source + (section ? " › " + section : "");
  }
  // Previews come from the app as data URLs; anything else (a web address in an edited chat file) is not loaded.
  function safeThumb(t) { return typeof t === "string" && /^data:image\//i.test(t); }

  let attachSig = null;
  function renderAttachments() {
    const box = $("#attachbox");
    const list = pics(), q = quoted(), waiting = preparing();
    // Rebuilt only when they change: renderHeader runs with every streamed update.
    const sig = JSON.stringify([list.map((i) => [i.id, i.label, String(i.thumb).length]), q, waiting]);
    if (sig === attachSig) return;
    attachSig = sig;
    // Removing pictures one after another from the keyboard keeps the focus on the x buttons.
    const xs0 = Array.from(box.querySelectorAll(".att-x")), at = xs0.indexOf(document.activeElement);
    const focusKey = at >= 0 ? xs0[at].dataset.key : null;
    box.textContent = "";
    if (list.length) {
      const row = el("div", "att-pics");
      for (const i of list) {
        const label = String(i.label || "Picture");
        const chip = el("span", "att-pic");
        chip.title = label;
        if (safeThumb(i.thumb)) {
          const img = el("img");
          img.src = i.thumb;
          img.alt = "";
          img.draggable = false;   // dragging it would bring up the drop layer and attach it again
          chip.appendChild(img);
        }
        chip.appendChild(el("span", "att-label", label));
        chip.appendChild(removeButton("Remove", "Remove " + label, () => post({ type: "removeImage", id: i.id }), "img:" + i.id));
        row.appendChild(chip);
      }
      box.appendChild(row);
    }
    if (waiting) {
      const chip = el("span", "att-pic att-wait", waiting === 1 ? "Preparing a picture…" : "Preparing " + waiting + " pictures…");
      (box.querySelector(".att-pics") || box.appendChild(el("div", "att-pics"))).appendChild(chip);
    }
    if (q) {
      const card = el("div", "att-quote");
      const main = el("div", "att-q-main");
      const from = el("div", "att-q-from", quoteFrom(q));
      from.title = quoteFrom(q);
      main.append(from, el("div", "att-q-text", q.text));
      card.append(main, removeButton("Remove the quoted passage", "Remove the quoted passage", () => post({ type: "clearQuote" }), "quote:" + q.id));
      box.appendChild(card);
    }
    box.hidden = !list.length && !q && !waiting;
    if (at >= 0) {
      const xs = Array.from(box.querySelectorAll(".att-x"));
      (xs.find((x) => x.dataset.key === focusKey) || xs[Math.min(at, xs.length - 1)] || input).focus();
    }
    fitLog();
  }
  /// While something waits it gives way first and scrolls (chat.css): the conversation keeps a quarter of the window, but
  /// not at the cost of the chat box's own rows (chips, area, question box, buttons, a note); where both don't fit,
  /// it gets what the rows leave. A window under 520 px has no room for a quarter and what waits: there the conversation
  /// gets what the whole chat box leaves, as before.
  function fitLog() {
    const box = $("#attachbox"), composer = $("#composer");
    let min = 0;
    if (!box.hidden && innerHeight >= 520) {
      const c = getComputedStyle(composer);
      // the chat box's first row on screen: the buttons, unless every one of them is hidden
      const first = [$("#quick"), $("#areabox"), box].find((n) => !n.hidden);
      const rows = $("#note").getBoundingClientRect().bottom - first.getBoundingClientRect().top - box.getBoundingClientRect().height
        + parseFloat(c.paddingTop) + parseFloat(c.paddingBottom) + parseFloat(c.borderTopWidth);
      const room = composer.getBoundingClientRect().bottom - log.getBoundingClientRect().top;
      min = Math.max(0, Math.min(innerHeight / 4, Math.floor(room - rows)));
    }
    const px = min ? min + "px" : "";
    if (log.style.minHeight !== px) log.style.minHeight = px;
  }
  // Measured again when the window or a row changes size (a longer question, the area, a note, the other-slides row);
  // a row's change on the next frame, since resizing the conversation inside the observer would be a resize loop.
  let fitQueued = false;
  const rowsObserver = new ResizeObserver(() => {
    if (fitQueued) return;
    fitQueued = true;
    requestAnimationFrame(() => { fitQueued = false; fitLog(); });
  });
  for (const s of ["#head", "#others", "#quick", "#areabox", "#inputwrap", "#bar", "#note"]) rowsObserver.observe($(s));
  // The header's height (its bottom line included), so the bar above a web page next to the chat ends on the same line.
  let headHeight = 0;
  new ResizeObserver(() => {
    const h = Math.round($("#head").getBoundingClientRect().height * 2) / 2;
    if (h > 0 && h !== headHeight) { headHeight = h; post({ type: "headHeight", height: h }); }
  }).observe($("#head"));
  window.addEventListener("resize", () => { fitAway(); fitLog(); });

  /// Pictures the app is still decoding (dropped, pasted or chosen a moment ago).
  function preparing() { return Number.isInteger(state.processing) && state.processing > 0 ? state.processing : 0; }
  function removeButton(title, label, onclick, key) {
    const x = el("button", "att-x", "✕");
    x.type = "button";
    x.dataset.key = key;
    x.title = title;
    x.setAttribute("aria-label", label);
    x.onclick = onclick;
    return x;
  }

  // ---------- model menu and history (popovers) ----------
  let pop = null; // {kind:'model', provider} | {kind:'history'} | {kind:'buttons'}
  const popEl = document.createElement("div");
  popEl.className = "pop";
  popEl.hidden = true;
  document.body.appendChild(popEl);

  function closePop() {
    pop = null;
    popEl.hidden = true;
    document.querySelectorAll(".pickbtn.open").forEach((b) => b.classList.remove("open"));
  }
  function placePop(anchor, alignRight) {
    const r = anchor.getBoundingClientRect();
    popEl.hidden = false;
    const w = popEl.offsetWidth, h = popEl.offsetHeight;
    let left = alignRight ? r.right - w : r.left;
    left = Math.max(8, Math.min(left, window.innerWidth - w - 8));
    let top = r.top - h - 6;
    if (top < 8) top = Math.min(r.bottom + 6, window.innerHeight - h - 8);
    popEl.style.left = left + "px";
    popEl.style.top = Math.max(8, top) + "px";
  }
  document.addEventListener("mousedown", (e) => {
    if (!pop) return;
    if (popEl.contains(e.target) || e.target.closest(".pickbtn") || e.target.closest("#btn-history")) return;
    closePop();
  });
  document.addEventListener("keydown", (e) => { if (e.key === "Escape" && pop) { closePop(); e.stopPropagation(); } }, true);

  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  // ---------- which buttons show above the question box ----------
  // Explain, Visualize, Select area and Screenshot (the chips' data-quick ids). Which of them show is the user's choice,
  // like a toolbar's: a right-click on the row, or View › Customize Chat Buttons…, opens the chooser. The app keeps the
  // choice (CL.setButtons); a hidden button's shortcut and menu command still work. With all four hidden the row is gone.
  let hiddenQuick = new Set();
  function quickChips() { return Array.from(document.querySelectorAll("#quick .chip[data-quick]")); }
  function applyQuick() {
    let shown = 0;
    for (const c of quickChips()) {
      c.hidden = hiddenQuick.has(c.dataset.quick);
      if (!c.hidden) shown += 1;
    }
    $("#quick").hidden = !shown;
  }
  /// Above the row, or above the question box when the row is hidden.
  function placeButtonsPop() { placePop($("#quick").hidden ? $("#inputwrap") : $("#quick"), false); }
  function openButtonsPop() {
    closePop();
    pop = { kind: "buttons" };
    popEl.textContent = "";
    popEl.appendChild(el("div", "pop-title", "Buttons above the question box"));
    for (const c of quickChips()) {
      const id = c.dataset.quick;
      const row = el("label", "chk");
      const box = el("input");
      box.type = "checkbox";
      box.dataset.quick = id;
      box.checked = !hiddenQuick.has(id);
      box.onchange = () => {
        if (box.checked) hiddenQuick.delete(id); else hiddenQuick.add(id);
        applyQuick();
        post({ type: "setQuickButton", button: id, visible: box.checked });
        placeButtonsPop();   // the row got shorter or taller
      };
      row.append(box, el("span", "", c.textContent));
      popEl.appendChild(row);
    }
    const foot = el("div", "pop-foot");
    foot.appendChild(el("span", "", "Also in View › Customize Chat Buttons…"));
    const done = el("button", "link", "Done");
    done.onclick = closePop;
    foot.appendChild(done);
    popEl.appendChild(foot);
    placeButtonsPop();
  }
  /// An open chooser follows the buttons: their names change with what goes with the question ("Explain this area").
  function syncButtonsPop() {
    if (!pop || pop.kind !== "buttons") return;
    for (const box of popEl.querySelectorAll("input[data-quick]")) {
      const c = quickChips().find((x) => x.dataset.quick === box.dataset.quick);
      box.checked = !hiddenQuick.has(box.dataset.quick);
      const name = box.nextSibling;
      if (c && name && name.textContent !== c.textContent) name.textContent = c.textContent;
    }
  }
  $("#quick").addEventListener("contextmenu", (e) => { e.preventDefault(); openButtonsPop(); });

  // ---------- search across saved chats ----------
  const searchLayer = $("#search-layer"), searchInput = $("#search-input"), searchResults = $("#search-results");
  const searchState = { open: false, query: "", requestID: 0, timer: null, returnFocus: null, opening: false };

  function searchStatus(text, error) {
    const status = $("#search-status");
    status.textContent = text;
    status.classList.toggle("error", !!error);
  }
  function setSearchBackground(inert) {
    for (const id of ["#head", "#others", "#log", "#composer"]) $(id).inert = inert;
  }
  function closeSearch(restoreFocus = true) {
    if (!searchState.open) return;
    searchState.open = false;
    searchState.opening = false;
    searchInput.disabled = false;
    searchState.requestID += 1;
    clearTimeout(searchState.timer);
    searchLayer.hidden = true;
    setSearchBackground(false);
    post({ type: "searchState", open: false });
    if (restoreFocus) {
      const target = searchState.returnFocus;
      (target && target.isConnected ? target : $("#btn-search")).focus();
    }
  }
  function queueSearch() {
    clearTimeout(searchState.timer);
    const requestID = ++searchState.requestID;
    const query = searchInput.value.trim();
    searchState.query = query;
    searchState.opening = false;
    searchInput.disabled = false;
    searchResults.textContent = "";
    if (!query) { searchStatus("Type to search your saved chats."); return; }
    searchStatus("Searching…");
    searchState.timer = setTimeout(() => {
      if (searchState.open && searchState.requestID === requestID)
        post({ type: "searchChats", query, requestID });
    }, 200);
  }
  function openSearch() {
    closePop();
    if (!searchState.open) {
      const active = document.activeElement;
      searchState.returnFocus = active && active !== document.body ? active : $("#btn-search");
    }
    searchState.open = true;
    searchLayer.hidden = false;
    post({ type: "searchState", open: true });
    setSearchBackground(true);
    queueSearch();
    searchInput.focus();
    searchInput.select();
  }
  function searchSnippet(text, query) {
    const span = el("span", "search-result-snippet");
    text = String(text || "");
    const at = text.toLocaleLowerCase().indexOf(query.toLocaleLowerCase());
    if (at < 0) { span.textContent = text; return span; }
    span.append(document.createTextNode(text.slice(0, at)), el("mark", "", text.slice(at, at + query.length)),
                document.createTextNode(text.slice(at + query.length)));
    return span;
  }
  function setSearchResults(payload) {
    if (!payload || !searchState.open || payload.requestID !== searchState.requestID || payload.query !== searchState.query) return;
    if (payload.error) {
      searchState.opening = false;
      searchInput.disabled = false;
      searchResults.querySelectorAll("button").forEach((button) => { button.disabled = false; });
      searchStatus(String(payload.error), true);
      return;
    }
    searchResults.textContent = "";
    const results = Array.isArray(payload.results) ? payload.results : [];
    searchStatus(results.length >= 100 ? "Showing the 100 newest matches" : results.length
      ? results.length + (results.length === 1 ? " result" : " results") : "No matches. Try another word or phrase.");
    for (const result of results) {
      if (!result || typeof result.id !== "string") continue;
      const button = el("button", "search-result");
      button.type = "button";
      button.appendChild(el("span", "search-result-title", result.deckTitle || "Lecture deck"));
      const metadata = [result.courseName, typeof result.pageLabel === "string" && result.pageLabel ? result.pageLabel
                        : Number.isInteger(result.page) && result.page > 0 ? "slide " + result.page : null,
                        result.role === "user" ? "You" : NAMES[result.provider] || "Assistant"];
      if (Number.isFinite(result.created)) {
        const date = new Date(result.created * 1000);
        if (!Number.isNaN(date.getTime())) metadata.push(date.toLocaleDateString([], { month: "short", day: "numeric", year: "numeric" }));
      }
      button.appendChild(el("span", "search-result-meta", metadata.filter(Boolean).join(" · ")));
      button.appendChild(searchSnippet(result.snippet, searchState.query));
      button.onclick = () => {
        if (searchState.opening) return;
        searchState.opening = true;
        searchInput.disabled = true;
        searchResults.querySelectorAll("button").forEach((row) => { row.disabled = true; });
        searchStatus("Opening chat…");
        post({ type: "openSearchResult", id: result.id });
      };
      searchResults.appendChild(button);
    }
  }
  function revealPendingMessage() {
    if (!pendingReveal || !state.messages.some((m) => m.id === pendingReveal)) return;
    const id = pendingReveal;
    pendingReveal = null;
    log.querySelectorAll(".search-highlight").forEach((node) => node.classList.remove("search-highlight"));
    highlightedMessageID = id;
    clearTimeout(highlightTimer);
    closeSearch(false);
    if (!viewAll) { viewAll = true; pendingRender.clear(); renderAll(); }
    const target = elById.get(id);
    if (!target) return;
    target.classList.add("search-highlight");
    requestAnimationFrame(() => {
      if (elById.get(id) !== target || highlightedMessageID !== id) return;
      target.tabIndex = -1;
      target.focus({ preventScroll: true });
      target.scrollIntoView({ block: "center", behavior: "auto" });
      following = nearBottom();   // stays on the found message when the chat box changes too
    });
    highlightTimer = setTimeout(() => {
      if (highlightedMessageID !== id) return;
      highlightedMessageID = null;
      elById.get(id)?.classList.remove("search-highlight");
    }, 5000);
  }
  $("#btn-search").onclick = openSearch;
  $("#search-close").onclick = () => closeSearch();
  searchInput.addEventListener("input", queueSearch);
  searchLayer.addEventListener("mousedown", (e) => { if (e.target === searchLayer) closeSearch(); });
  searchLayer.addEventListener("keydown", (e) => {
    if (e.key !== "Tab") return;
    const focusable = Array.from($("#search-dialog").querySelectorAll("input:not(:disabled), button:not(:disabled)"));
    const first = focusable[0], last = focusable[focusable.length - 1];
    if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
    else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
  });
  document.addEventListener("keydown", (e) => {
    if (searchState.open && e.key === "Escape") { e.preventDefault(); e.stopImmediatePropagation(); closeSearch(); }
  }, true);

  // While the effort slider is being dragged, redraws wait until the mouse is released.
  let dragging = false, redrawAfterDrag = null;
  document.addEventListener("pointerup", () => {
    if (!dragging) return;
    dragging = false;
    const q = redrawAfterDrag;
    redrawAfterDrag = null;
    if (q && pop && pop.kind === "model" && pop.provider === q) renderModelPop(q);
  }, true);

  function renderModelPop(p) {
    const c = config[p];
    if (!c) return;
    // The model buttons are redrawn often; always anchor to the one on screen now.
    const anchor = () => document.querySelector(".pickbtn." + p);
    if (dragging) { redrawAfterDrag = p; return; }
    // Preserve keyboard focus when native settings redraw the menu.
    const focused = popEl.contains(document.activeElement) ? document.activeElement : null;
    const hadSliderFocus = focused && focused.type === "range";
    const hadFastFocus = focused && focused.id === "fast-mode";
    popEl.textContent = "";
    if (pop && pop.edit) {
      // Choose which models appear in the menu. The list itself comes from the tool and refreshes at launch.
      popEl.appendChild(el("div", "pop-title", "Show in the " + NAMES[p] + " menu"));
      for (const m of c.models) {
        const row = el("label", "chk");
        const box = el("input");
        box.type = "checkbox";
        box.checked = !m.hidden;
        box.onchange = () => post({ type: "setModelVisible", provider: p, model: m.id, visible: box.checked });
        row.appendChild(box);
        row.appendChild(el("span", "", m.label));
        if (m.isNew) row.appendChild(el("span", "badge", "New"));
        popEl.appendChild(row);
      }
      const foot = el("div", "pop-foot");
      const when = c.updated ? new Date(c.updated * 1000).toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" }) : "not yet";
      foot.appendChild(el("span", "", "List from " + (p === "claude" ? "Claude Code" : "Codex") + ", updated " + when));
      const refresh = el("button", "refresh", c.refreshing ? "Refreshing…" : "↻ Refresh list");
      refresh.disabled = !!c.refreshing;
      refresh.title = "Ask Claude Code and Codex for their current models (also done at every launch)";
      refresh.onclick = () => post({ type: "refreshModels" });
      foot.appendChild(refresh);
      const done = el("button", "link", "Done");
      done.onclick = () => { pop.edit = false; renderModelPop(p); };
      foot.appendChild(done);
      popEl.appendChild(foot);
      if (anchor()) placePop(anchor(), false);
      return;
    }
    popEl.appendChild(el("div", "pop-title", NAMES[p] + " model"));
    for (const m of c.models) {
      if (m.hidden && m.id !== c.model) continue;
      const b = el("button", "opt" + (m.id === c.model ? " on" : ""));
      b.appendChild(el("span", "check", m.id === c.model ? "✓" : ""));
      b.appendChild(el("span", "opt-name", m.label));
      if (m.isNew) b.appendChild(el("span", "badge", "New"));
      b.onclick = () => post({ type: "setModel", provider: p, model: m.id });
      popEl.appendChild(b);
    }
    const edit = el("button", "link more", "Choose models…");
    edit.onclick = () => { pop.edit = true; renderModelPop(p); };
    popEl.appendChild(edit);

    // Effort: a slider with one stop per level.
    const n = c.efforts.length;
    let idx = Math.max(0, c.efforts.findIndex((e) => e.id === c.effort));
    const head = el("div", "pop-title effort-title");
    const name = el("span", "effort-now", c.efforts[idx] ? c.efforts[idx].label : "");
    head.append(el("span", "", "Effort"), name);
    popEl.appendChild(head);
    if (n > 1) {
      const wrap = el("div", "slider");
      const range = el("input");
      range.type = "range";
      range.min = "0";
      range.max = String(n - 1);
      range.step = "1";
      range.value = String(idx);
      range.oninput = () => { name.textContent = c.efforts[+range.value].label; ticks.querySelectorAll("span").forEach((t, i) => t.classList.toggle("on", i === +range.value)); };
      range.onchange = () => post({ type: "setEffort", provider: p, effort: c.efforts[+range.value].id });
      const ticks = el("div", "ticks");
      c.efforts.forEach((e, i) => {
        const t = el("span", i === idx ? "on" : "", e.label);
        t.onclick = () => { range.value = String(i); range.oninput(); range.onchange(); };
        ticks.appendChild(t);
      });
      range.addEventListener("pointerdown", () => { dragging = true; });
      wrap.append(range, ticks);
      popEl.appendChild(wrap);
      if (hadSliderFocus) range.focus();
    }
    if (p === "codex") {
      const row = el("label", "chk fast-mode");
      const box = el("input");
      box.type = "checkbox";
      box.id = "fast-mode";
      box.checked = !!c.fastMode;
      box.onchange = () => post({ type: "setFastMode", provider: p, enabled: box.checked });
      row.append(box, el("span", "", "Fast mode"));
      popEl.appendChild(row);
      if (hadFastFocus) box.focus();
    }
    if (anchor()) placePop(anchor(), false);
  }

  function renderHistoryPop() {
    popEl.textContent = "";
    popEl.appendChild(el("div", "pop-title", "Chats about this deck"));
    const fmt = (t) => {
      const d = new Date(t * 1000), now = new Date();
      return d.toDateString() === now.toDateString()
        ? "Today " + d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })
        : d.toLocaleString([], { weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    };
    // The open chat's row is counted from the messages on screen (the list itself is sent with the slide).
    const asked = (state.messages || []).filter((m) => m.role === "user");
    for (const h of state.history || []) {
      const count = h.current ? asked.length : h.count;
      const first = h.current && asked.length ? asked[0].display || asked[0].text.slice(0, 60) : h.first;
      const row = el("div", "hist");
      row.appendChild(el("span", "check", h.current ? "✓" : ""));
      const main = el("span", "hmain");
      main.appendChild(el("span", "hwhen", (h.legacy ? "Per-slide chats (before v0.1.5)" : fmt(h.created)) + " · " + count + (count === 1 ? " question" : " questions")));
      if (first) main.appendChild(el("span", "hfirst", first));
      row.appendChild(main);
      const del = el("button", "hdel", "Delete");
      del.onclick = (e) => { e.stopPropagation(); post({ type: "deleteChat", id: h.id }); };
      row.appendChild(del);
      row.onclick = () => { if (!h.current) post({ type: "openChat", id: h.id }); closePop(); };
      popEl.appendChild(row);
    }
    const foot = el("div", "pop-foot");
    foot.appendChild(el("span", "", "Each chat covers the whole deck."));
    const nb = el("button", "link", "New chat");
    nb.onclick = () => { post({ type: "newChat" }); closePop(); };
    foot.appendChild(nb);
    popEl.appendChild(foot);
    placePop($("#btn-history"), true);
  }

  // `refreshPop`: redraw an open model menu too (when the choices changed), not on every chat update.
  let pickSig = null;
  function renderPickers(refreshPop) {
    const box = $("#pickers");
    const sig = JSON.stringify(asking().map((p) => {
      const c = config[p];
      if (!c) return null;
      const m = c.models.find((x) => x.id === c.model), e = c.efforts.find((x) => x.id === c.effort);
      return [p, m ? m.label : c.model, e ? e.label : c.effort, p === "codex" && !!c.fastMode];
    }));
    if (sig === pickSig) {
      // Same buttons: only update which one is open (a rebuilt button would swallow a click in progress).
      for (const b of box.querySelectorAll(".pickbtn")) b.classList.toggle("open", !!(pop && pop.kind === "model" && b.classList.contains(pop.provider)));
    } else {
    pickSig = sig;
    box.textContent = "";
    for (const p of asking()) {
      const c = config[p];
      if (!c) continue;
      const m = c.models.find((x) => x.id === c.model);
      const e = c.efforts.find((x) => x.id === c.effort);
      const b = el("button", "pickbtn " + p + (pop && pop.kind === "model" && pop.provider === p ? " open" : ""));
      b.appendChild(el("span", "dot"));
      b.appendChild(el("span", "pk-model", m ? m.label : c.model));
      b.appendChild(el("span", "pk-effort", e ? e.label : c.effort));
      if (p === "codex" && c.fastMode) b.appendChild(el("span", "pk-fast", "Fast"));
      b.appendChild(el("span", "chev", "⌄"));
      b.title = NAMES[p] + (p === "codex" ? ": choose model, effort and fast mode" : ": choose model and effort");
      b.onclick = () => {
        if (pop && pop.kind === "model" && pop.provider === p) { closePop(); return; }
        closePop();
        pop = { kind: "model", provider: p, edit: false };
        renderPickers();
        renderModelPop(p);
      };
      box.appendChild(b);
    }
    }
    if (pop && pop.kind === "model") {
      const anchor = box.querySelector(".pickbtn." + pop.provider);
      if (!anchor || !config[pop.provider]) closePop();
      else if (refreshPop) renderModelPop(pop.provider);
    }
  }

  /// One line; how the chat works is in its tooltip.
  function emptyState() {
    const d = document.createElement("div");
    d.className = "empty";
    if (!state.hasDeck) {
      d.innerHTML = "Open a lecture from the bar above the slides.";
    } else if (isWeb() && !state.messages.length) {
      d.innerHTML = "Ask anything about <b>the page you’re reading</b>.";
      d.title = "This chat covers the whole web book: follow links, move between pages and keep asking; the assistants remember " +
        "the conversation, get each page’s text and see what’s on screen. Use ✂︎ Select area to ask about part of the page; " +
        "paste, drop or 📎 attach a screenshot to ask about that.";
    } else if (isWeb()) {
      d.innerHTML = "Nothing asked on this page yet in this chat.";
      d.title = "Ask away: the assistants remember what you asked on the other pages.";
    } else if (!state.messages.length) {
      d.innerHTML = "Ask anything about <b>slide " + state.page + "</b>.";
      d.title = "This chat covers the whole deck: move between slides and keep asking; the assistants remember the conversation " +
        "and see each slide you ask on. Use ✂︎ Select area to ask about part of a slide; paste, drop or 📎 attach a " +
        "screenshot to ask about that.";
    } else {
      d.innerHTML = "Nothing asked on <b>slide " + state.page + "</b> yet in this chat.";
      d.title = "Ask away: the assistants remember what you asked on the other slides.";
    }
    return d;
  }

  function legacyBanner() {
    const b = document.createElement("div");
    b.className = "banner";
    b.append("These are your per-slide chats from before v0.1.5. New questions continue here, and the assistants get them as context. ");
    const n = document.createElement("button");
    n.textContent = "Start a new chat";
    n.onclick = () => post({ type: "newChat" });
    b.appendChild(n);
    return b;
  }

  function makeVisual(code, lang, id) {
    const wrap = document.createElement("div");
    wrap.className = "visual";
    const bar = document.createElement("div");
    bar.className = "vbar";
    const bView = document.createElement("button");
    bView.textContent = "Visual";
    bView.className = "on";
    const bCode = document.createElement("button");
    bCode.textContent = "Code";
    const bPop = document.createElement("button");
    bPop.textContent = "Open in window";
    const grow = document.createElement("span");
    grow.className = "grow";
    bar.append(bView, bCode, grow, bPop);
    const frame = document.createElement("iframe");
    frame.setAttribute("sandbox", "allow-scripts allow-modals");
    frame.dataset.fid = id;
    frame.style.height = "200px";
    const doc = visualDoc(code, lang, id);
    frame.srcdoc = doc;
    const pre = document.createElement("pre");
    const c = document.createElement("code");
    c.textContent = code;
    pre.appendChild(c);
    pre.hidden = true;
    bView.onclick = () => { frame.hidden = false; pre.hidden = true; bView.classList.add("on"); bCode.classList.remove("on"); };
    bCode.onclick = () => { frame.hidden = true; pre.hidden = false; bCode.classList.add("on"); bView.classList.remove("on"); };
    bPop.onclick = () => post({ type: "openVisual", html: doc });
    wrap.append(bar, frame, pre);
    return wrap;
  }

  function visualDoc(code, lang, id) {
    // Reports the content height to the chat so the frame fits it. Layouts sized to the viewport
    // (100vh, innerHeight) would grow with every report, so after a few growth steps the size freezes.
    const reporter =
      "<script>(function(){var last=0,grows=0;function h(){var b=document.body;if(!b)return 0;" +
      "var r=b.getBoundingClientRect(),cs=getComputedStyle(b);" +
      "return Math.ceil(r.height+parseFloat(cs.marginTop)+parseFloat(cs.marginBottom));}" +
      "function r(){var v=h();if(!v||Math.abs(v-last)<=4)return;if(v>last&&last>0&&++grows>6)return;" +
      "last=v;parent.postMessage({clFrame:" + JSON.stringify(id) + ",h:v},'*');}" +
      "addEventListener('load',r);setTimeout(r,50);setTimeout(r,400);setTimeout(r,1500);" +
      "if(window.ResizeObserver){addEventListener('load',function(){new ResizeObserver(r).observe(document.body);});}})();<\/script>";
    const base = "<style>html,body{margin:0;height:auto}body{padding:8px;font:14px -apple-system,Helvetica,sans-serif;background:#fff;color:#111}</style>";
    let body = code;
    if (lang === "svg" && !/<html[\s>]/i.test(code)) body = "<!doctype html><html><head>" + base + "</head><body>" + code + "</body></html>";
    if (!/<html[\s>]/i.test(body)) body = "<!doctype html><html><head><meta charset='utf-8'>" + base + "</head><body>" + body + "</body></html>";
    else if (body.indexOf(base) === -1) body = body.replace(/<head(\s[^>]*)?>/i, (m) => m + base);
    if (/<head(\s[^>]*)?>/i.test(body)) body = body.replace(/<head(\s[^>]*)?>/i, (m) => m + "<meta charset='utf-8'>" + reporter);
    else body = reporter + body;
    return body;
  }

  function enhance(bodyEl, m) {
    const blocks = bodyEl.querySelectorAll("pre > code");
    let k = 0;
    for (const code of blocks) {
      const cls = code.className || "";
      const lm = /language-(html|svg|visual)\b/.exec(cls);
      const pre = code.parentElement;
      if (lm) {
        if (m.status === "streaming") {
          const ph = document.createElement("div");
          ph.className = "visual";
          ph.innerHTML = '<div class="vbar">Building a visual… ' + code.textContent.split("\n").length + " lines</div>";
          pre.replaceWith(ph);
        } else {
          pre.replaceWith(makeVisual(code.textContent, lm[1], m.id + ":" + k++));
        }
      }
    }
    for (const a of bodyEl.querySelectorAll("a[href]")) {
      a.addEventListener("click", (e) => {
        e.preventDefault();
        post({ type: "openLink", url: a.getAttribute("href") });
      });
    }
    // Dragging a picture in an answer would bring up the drop layer and attach it.
    for (const img of bodyEl.querySelectorAll("img")) img.draggable = false;
  }

  // A passage quoted in a question: about six lines, and the rest on click when there is more (selecting text to copy
  // doesn't toggle it). Stays open across redraws.
  const openQuotes = new Set();
  function quoteBlock(m) {
    const box = document.createElement("div");
    box.className = "q-block" + (openQuotes.has(m.id) ? " open" : "");
    const from = document.createElement("div");
    from.className = "q-from";
    from.textContent = from.title = quoteFrom(m.quote);
    const text = document.createElement("div");
    text.className = "q-text";
    text.textContent = m.quote.text;
    box.append(from, text);
    const toggle = () => {
      if (!box.classList.contains("more")) return;
      const open = !box.classList.contains("open");
      box.classList.toggle("open", open);
      if (open) openQuotes.add(m.id); else openQuotes.delete(m.id);
      fitQuote(box);
    };
    box.addEventListener("click", () => { if (!String(window.getSelection() || "")) toggle(); });
    box.addEventListener("keydown", (e) => {
      if (e.target === box && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); toggle(); }
    });
    requestAnimationFrame(() => fitQuote(box));   // measured once it is on the page
    return box;
  }
  function fitQuote(box) {
    if (!box.isConnected) return;
    const open = box.classList.contains("open"), text = box.querySelector(".q-text");
    const more = open || text.scrollHeight > text.clientHeight + 1;
    box.classList.toggle("more", more);
    if (more) {
      box.tabIndex = 0;
      box.setAttribute("role", "button");
      box.setAttribute("aria-expanded", open ? "true" : "false");
      box.title = open ? "Show less of the passage" : "Show the whole passage";
    } else {
      for (const a of ["tabindex", "role", "aria-expanded", "title"]) box.removeAttribute(a);
    }
  }
  // A narrower panel can clamp a passage that fitted before.
  window.addEventListener("resize", () => log.querySelectorAll(".q-block").forEach(fitQuote));

  function fillMessage(el, m) {
    el.className = "msg " + m.role + (m.provider ? " " + m.provider : "") + (m.status === "streaming" ? " streaming" : "")
      + (m.id === highlightedMessageID ? " search-highlight" : "");
    el.dataset.messageId = m.id;
    el.textContent = "";
    if (m.role === "user") {
      if (viewAll && m.page != null) {
        const tag = document.createElement("button");
        tag.className = "slidetag";
        tag.textContent = isWeb() ? clip(pageName(m.page), 40) : "slide " + m.page;
        tag.title = isWeb() ? "Go back to “" + pageName(m.page) + "”" : "Go to slide " + m.page;
        tag.onclick = () => post({ type: "gotoSlide", page: m.page });
        el.appendChild(tag);
      }
      const b = document.createElement("div");
      b.className = "bubble";
      if (m.areaThumb) {
        const img = document.createElement("img");
        img.className = "area";
        img.draggable = false;
        img.src = m.areaThumb;
        img.alt = "selected area";
        b.appendChild(img);
      }
      if (Array.isArray(m.images)) {
        const row = document.createElement("div");
        row.className = "shots";
        for (const p of m.images) {
          if (!p || !safeThumb(p.thumb)) continue;
          const img = document.createElement("img");
          img.className = "shot";
          img.draggable = false;
          img.src = p.thumb;
          img.alt = String(p.label || "attached picture");
          img.title = String(p.label || "");
          row.appendChild(img);
        }
        if (row.firstChild) b.appendChild(row);
      }
      if (m.quote && typeof m.quote === "object" && typeof m.quote.text === "string" && m.quote.text) b.appendChild(quoteBlock(m));
      b.appendChild(document.createTextNode(m.display || m.text));
      el.appendChild(b);
      return;
    }
    const who = document.createElement("div");
    who.className = "who";
    const dot = document.createElement("span");
    dot.className = "dot";
    const name = document.createElement("span");
    name.textContent = NAMES[m.provider] || m.provider || "Assistant";
    who.append(dot, name);
    if (m.model) {
      const md = document.createElement("span");
      md.className = "model";
      md.textContent = m.model;
      who.appendChild(md);
    }
    if (m.status === "streaming") {
      const act = document.createElement("span");
      act.className = "activity";
      act.textContent = m.activity || (m.text ? "" : "thinking…");
      who.appendChild(act);
    } else if (m.status === "stopped") {
      const act = document.createElement("span");
      act.className = "activity";
      act.textContent = "stopped";
      who.appendChild(act);
    }
    el.appendChild(who);
    const body = document.createElement("div");
    body.className = "body";
    if (m.text) {
      body.innerHTML = window.CLRender.renderMarkdown(m.text);
      enhance(body, m);
      if (window.CLSlideLinks && !isWeb()) window.CLSlideLinks.decorate(body, {
        pageCount: state.pageCount, deckPath: state.deckPath, conversationID: state.conversation?.id,
      });
    }
    el.appendChild(body);
    if (m.error) {
      const er = document.createElement("div");
      er.className = "err";
      er.textContent = m.error;
      el.appendChild(er);
    }
    if (m.role === "assistant" && m.status === "error" && isLatestAnswer(m)) el.appendChild(retryRow(m));
    if (m.status !== "streaming" && m.text) {
      const tools = document.createElement("div");
      tools.className = "tools";
      const cp = document.createElement("button");
      cp.textContent = "Copy";
      cp.onclick = () => { post({ type: "copy", text: m.text }); cp.textContent = "Copied"; setTimeout(() => (cp.textContent = "Copy"), 1200); };
      tools.appendChild(cp);
      el.appendChild(tools);
    }
  }

  // ---------- after a failed answer: Sign in (expired login) / Ask again ----------
  function isLatestAnswer(m) {
    const i = state.messages.findIndex((x) => x.id === m.id);
    return i >= 0 && !state.messages.slice(i + 1).some((x) => x.role === "assistant" && x.provider === m.provider);
  }
  function answering(p) {
    return state.messages.some((x) => x.role === "assistant" && x.status === "streaming" && x.provider === p);
  }
  function retryRow(m) {
    const p = m.provider || "claude";
    const phase = signIn[p] || "idle";
    const row = el("div", "retry");
    const again = el("button", "", "Ask again");
    again.title = "Ask " + NAMES[p] + " the same question again";
    again.onclick = () => askAgain(m);
    if (m.needsSignIn && phase !== "signedIn") {
      const b = el("button", "primary", phase === "waiting" ? "Open sign-in again" : "Sign in to " + NAMES[p]);
      b.title = "Opens Terminal and your browser with " + NAMES[p] + "'s own sign-in";
      b.onclick = () => post({ type: "signIn", provider: p });
      row.appendChild(b);
      row.appendChild(again);
      row.appendChild(el("span", "hint", phase === "waiting"
        ? "Finish in your browser (click Authorize); this updates by itself."
        : phase === "failed" ? "That sign-in didn't finish. Try again." : "Opens Terminal and your browser: click Authorize there."));
    } else {
      if (m.needsSignIn) row.appendChild(el("span", "ok", "Signed in to " + NAMES[p] + "."));
      again.className = m.needsSignIn ? "primary" : "";
      row.appendChild(again);
    }
    return row;
  }
  /// The same question to the same assistant (Swift turns to its slide), with what the chat box holds now.
  function askAgain(m) {
    const p = m.provider || "claude";
    if (answering(p)) return;
    const i = state.messages.findIndex((x) => x.id === m.id);
    let q = null;
    for (let j = i - 1; j >= 0; j--) if (state.messages[j].role === "user") { q = state.messages[j]; break; }
    if (!q) return;
    if (q.areaThumb && !state.area) {
      showNote({ text: "That question was about an area of the " + (isWeb() ? "page" : "slide") + ": select it again (" + (hiddenQuick.has("area") ? "⇧⌘A" : "✂︎ Select area") + "), then press Ask again.", error: false });
      return;
    }
    if (preparing()) {
      showNote({ text: "A picture is still being prepared. Ask again in a moment.", error: false });
      return;
    }
    const quote = quoted();
    post({ type: "askAgain", messageID: m.id, useArea: !!state.area, imageIDs: pics().map((x) => x.id),
           quoteID: quote ? quote.id : null });
  }
  /// Failed answers on screen get their buttons redrawn (a newer answer replaces them; sign-in moved on).
  function refreshRetryRows() {
    for (const [id, node] of elById) {
      const m = state.messages.find((x) => x.id === id);
      if (m && m.role === "assistant" && m.status === "error") fillMessage(node, m);
    }
  }

  function renderAll() {
    hideReply();   // the selection it stood by is gone
    elById.clear();
    log.textContent = "";
    if (state.conversation && state.conversation.legacy && state.messages.length) log.appendChild(legacyBanner());
    const shown = state.messages.filter(visible);
    if (!shown.length) {
      log.appendChild(emptyState());
    } else {
      for (const m of shown) {
        const el = document.createElement("div");
        fillMessage(el, m);
        elById.set(m.id, el);
        log.appendChild(el);
      }
    }
    renderHeader();
    toBottom();
  }

  function flushPending() {
    rafQueued = false;
    const stick = nearBottom();
    for (const [id, m] of pendingRender) {
      const el = elById.get(id);
      if (el) fillMessage(el, m);
    }
    pendingRender.clear();
    renderHeader();
    if (stick) toBottom();
  }

  // ---------- API for Swift ----------
  window.CL = {
    setThread(s) {
      // A question's pictures and quote are fixed once it is sent, so the messages' ids, status and text say whether
      // anything needs redrawing. The pictures and quote waiting in the chat box are redrawn by renderHeader.
      const sig = (x) => (x.conversation ? x.conversation.id : "") + "|" + (x.hasDeck ? x.deckPath : "") + "|" + x.pageCount + "|"
        + (x.hasDeck ? x.deckTitle : "") + "|" + (x.kind || "") + "|" + JSON.stringify(x.pageLabels || {}) + "|"
        + (x.messages || []).map((m) => m.id + ":" + m.status + ":" + (m.text || "").length).join(",");
      const same = viewAll && (s.messages || []).length > 0 && sig(state) === sig(s);
      state = Object.assign({}, state, s);
      if (same) {   // "All" shows every slide's messages: only the header changes with the slide
        renderHeader();   // (an update queued for the next frame still lands)
        if (pop && pop.kind === "history") { if (state.hasDeck) renderHistoryPop(); else closePop(); }
        revealPendingMessage();
        return;
      }
      pendingRender.clear();
      renderAll();
      if (pop && pop.kind === "history") { if (state.hasDeck) renderHistoryPop(); else closePop(); }
      revealPendingMessage();
    },
    upsertMessage(m) {
      const i = state.messages.findIndex((x) => x.id === m.id);
      if (m.page != null && !(state.pages || []).includes(m.page)) state.pages = (state.pages || []).concat([m.page]).sort((a, b) => a - b);
      if (i === -1) {
        state.messages.push(m);
        if (m.role === "user" && pop && pop.kind === "history") renderHistoryPop();
        if (!visible(m)) { renderHeader(); return; }   // asked on another slide: kept, shown there
        const stick = nearBottom();
        if (!elById.size) { const keep = log.querySelector(".banner"); log.textContent = ""; if (keep) log.appendChild(keep); }
        const el = document.createElement("div");
        fillMessage(el, m);
        elById.set(m.id, el);
        log.appendChild(el);
        if (m.role === "assistant") refreshRetryRows();
        renderHeader();
        if (stick || m.role === "user") toBottom();
        return;
      }
      state.messages[i] = m;
      if (!elById.has(m.id)) { renderHeader(); return; }
      pendingRender.set(m.id, m);
      if (!rafQueued) {
        rafQueued = true;
        requestAnimationFrame(flushPending);
      }
    },
    setArea(a) {
      state.area = a || null;
      renderHeader();
    },
    /// {images: [{id, label, thumb}], quote: {id, source, section?, text, kind} | null}: what waits in the chat box.
    setAttachments(a) {
      state.images = a && Array.isArray(a.images) ? a.images : [];
      state.quote = a && a.quote && typeof a.quote === "object" ? a.quote : null;
      state.processing = a && Number.isInteger(a.processing) && a.processing > 0 ? a.processing : 0;
      renderHeader();
    },
    showNote,
    setProvider(p) {
      state.provider = p;
      renderHeader();
    },
    setConfig(c) {
      config = c || {};
      renderPickers(true);
    },
    setSignIn(s) {
      signIn = s || {};
      refreshRetryRows();
    },
    /// {hidden: ["area", …]}: the buttons above the question box the user chose not to show.
    setButtons(b) {
      hiddenQuick = new Set(b && Array.isArray(b.hidden) ? b.hidden.filter((id) => typeof id === "string") : []);
      applyQuick();
      syncButtonsPop();
      if (pop && pop.kind === "buttons") placeButtonsPop();
    },
    customizeButtons: openButtonsPop,
    focusInput() {
      input.focus();
    },
    openSearch,
    setSearchResults,
    revealMessage(payload) {
      if (!payload || typeof payload.messageID !== "string") return;
      pendingReveal = payload.messageID;
      revealPendingMessage();
    },
    insertText(t) {
      endDictation();
      input.value = (input.value ? input.value + "\n" : "") + t;
      autoGrow();
      input.focus();
    },
    setVoice,
    voiceText,
    voiceLevel,
  };

  // ---------- events ----------
  function send(text, action) {
    if (!state.hasDeck) return;
    if (busy()) return;
    // Enter or Send while the microphone is on: the last words are still a guess (it trails the voice by about a
    // second, without punctuation). Listening stops, and the question is asked once they are settled (setVoice).
    if (!action && dictation && (voice.phase === "listening" || voice.phase === "finishing")) {
      const waiting = sendAfter === dictation.session;   // a second, impatient Enter
      sendAfter = dictation.session;
      if (voice.phase === "listening" && !waiting) post({ type: "voice", action: "stop" });
      return;
    }
    // An empty box with an area, a quote or pictures waiting (or one still being prepared): Enter or Send asks to
    // explain them.
    if (!action && !text.trim() && (state.area || quoted() || pics().length || preparing())) action = "explain";
    const q = action ? quick(action) : null;
    const prompt = q ? q.prompt : text.trim();
    if (!prompt) return;
    // A picture still being prepared would miss this question: wait for it.
    if (preparing()) {
      showNote({ text: "A picture is still being prepared. Send again in a moment.", error: false });
      return;
    }
    // The pictures and quote on screen now go with it.
    const quote = quoted();
    // A quick button asks its own question: the microphone goes off, and what was said stays in the box (its last
    // words still settle there). A microphone that hasn't heard anything yet just goes off.
    if (action && dictation && voice.phase === "listening") post({ type: "voice", action: "stop" });
    else if (voice.phase !== "finishing") endDictation();
    post({ type: "send", text: prompt, display: q ? q.display : null, provider: state.provider, useArea: !!state.area,
           imageIDs: pics().map((i) => i.id), quoteID: quote ? quote.id : null });
    if (!q) {
      input.value = "";
      autoGrow();
    }
  }

  sendBtn.onclick = () => {
    if (busy()) post({ type: "stop", providers: asking() });
    else send(input.value);
  };
  // ← → turn slides unless a text box, menu or visual has the keys (decided here, synchronously).
  document.addEventListener("keydown", (e) => {
    if (searchState.open) return;
    if ((e.key !== "ArrowLeft" && e.key !== "ArrowRight") || e.metaKey || e.altKey || e.ctrlKey || e.shiftKey) return;
    const a = document.activeElement;
    if (a && ["TEXTAREA", "INPUT", "SELECT", "IFRAME"].includes(a.tagName)) return;
    e.preventDefault();
    post({ type: "turn", delta: e.key === "ArrowLeft" ? -1 : 1 });
  });
  log.addEventListener("click", (e) => {
    const button = e.target.closest("button.slide-ref");
    if (!button || !log.contains(button)) return;
    e.preventDefault();
    const request = { type: "gotoSlide", page: Number(button.dataset.slide), deckPath: button.dataset.deckPath,
                      conversationID: button.dataset.conversationId };
    // Keep the cited answer on screen when its source slide differs from the slide the question was asked on.
    if (!viewAll) {
      const message = button.closest(".msg"), id = message?.dataset.messageId;
      const top = message?.getBoundingClientRect().top;
      viewAll = true;
      pendingRender.clear();
      renderAll();
      const replacement = id && elById.get(id);
      if (replacement && top != null) {
        log.scrollTop += replacement.getBoundingClientRect().top - top;
        following = nearBottom();   // "All" hides the other-slides row and the conversation grows: the answer stays put
        const link = Array.from(replacement.querySelectorAll("button.slide-ref")).find((node) => Number(node.dataset.slide) === request.page);
        link?.focus({ preventScroll: true });
      }
    }
    post(request);
  });

  input.addEventListener("keydown", (e) => {
    if (e.key === "Escape") {
      // The first Esc stops the microphone (the words stay); the next one leaves the box.
      if (voice.phase === "starting" || voice.phase === "listening") { e.preventDefault(); post({ type: "voice", action: "stop" }); return; }
      input.blur();
      return;
    }
    if (e.key === "Enter" && !e.shiftKey && !e.isComposing && e.keyCode !== 229) {
      e.preventDefault();
      send(input.value);
    }
  });
  function autoGrow() {
    input.style.height = "auto";
    input.style.height = Math.min(input.scrollHeight, 180) + "px";
  }
  input.addEventListener("input", autoGrow);
  for (const c of document.querySelectorAll(".chip[data-action]")) c.onclick = () => send("", c.dataset.action);

  // ---------- voice input ----------
  // The microphone button (or ⌘D) has the app listen and turn speech into text on this Mac. The app reports what it is
  // doing (setVoice) and, while it listens, the whole transcript so far (voiceText), revised as the transcriber settles
  // on the words; this page writes it into the question box.
  // (voice, dictation and anchored are declared at the top, with the page's other state.)

  function renderVoice() {
    const on = voice.phase === "starting" || voice.phase === "listening";
    voiceBtn.hidden = !voice.supported;
    $("#inputwrap").classList.toggle("voice", !!voice.supported);
    $("#inputwrap").classList.toggle("listening", voice.phase === "listening");
    for (const c of ["starting", "listening", "finishing"]) voiceBtn.classList.toggle(c, voice.phase === c);
    voiceBtn.disabled = !state.hasDeck;
    voiceBtn.setAttribute("aria-pressed", on ? "true" : "false");
    const title = voice.phase === "listening" ? "Listening: click to stop (⌘D or Esc). Enter sends the question."
      : voice.phase === "starting" ? "Starting the microphone… (click to cancel)"
      : voice.phase === "finishing" ? "Finishing the last words…"
      : "Voice input: click and ask out loud (⌘D). Your speech becomes text on this Mac.";
    if (voiceBtn.title !== title) voiceBtn.title = title;
    if (voice.phase !== "listening") voiceBtn.style.removeProperty("--level");
  }
  function setVoice(v) {
    const before = voice.phase;
    voice = { supported: !!(v && v.supported), phase: v && typeof v.phase === "string" ? v.phase : "off",
              session: v && Number.isInteger(v.session) ? v.session : 0 };
    if ((voice.phase === "starting" || voice.phase === "listening") && voice.session > anchored) {
      // A new session: its words go where the cursor is (in place of a selection), or at the end of the box.
      anchored = voice.session;
      const focused = document.activeElement === input;
      const a = focused ? input.selectionStart : input.value.length, b = focused ? input.selectionEnd : input.value.length;
      dictation = { session: voice.session, start: a, len: b - a, end: b, fresh: true };
    }
    if (voice.phase === "off") dictation = null;
    renderVoice();
    // The words Enter or Send waited for are settled: the question goes now, as it stands in the box.
    if (voice.phase === "off" && sendAfter) {
      const due = sendAfter === voice.session;
      sendAfter = 0;
      if (due) send(input.value);
    }
    if (voice.phase !== before) {
      const ph = placeholder();
      if (input.placeholder !== ph) input.placeholder = ph;
      // Enter should send what was said: the box has the keys while it listens, and again once it has stopped unless
      // something else took them meanwhile.
      const free = !document.activeElement || document.activeElement === document.body || document.activeElement === voiceBtn;
      if (state.hasDeck && !searchState.open && (voice.phase === "listening" || (voice.phase === "off" && before !== "off" && free)))
        input.focus();
    }
  }
  /// The transcript of a session so far, in place of what was written for it before. The cursor stays at its end
  /// (or wherever else it was put); text before and after it is kept, set off by a space.
  function voiceText(t) {
    if (!dictation || !t || t.session !== dictation.session || typeof t.text !== "string") return;
    const v = input.value, a = Math.min(dictation.start, v.length), b = Math.min(a + dictation.len, v.length);
    // A selection the session started on is replaced by the first words, not by nothing.
    const said = t.text.replace(/\s+/g, " ").trim();
    if (dictation.fresh && !said) return;
    const before = v.slice(0, a), after = v.slice(b);
    const text = said ? (before && !/\s$/.test(before) ? " " : "") + said + (after && !/^\s/.test(after) ? " " : "") : "";
    const ss = input.selectionStart, se = input.selectionEnd, grew = text.length - (b - a);
    const moved = (p) => (p >= b ? p + grew : p > a ? Math.min(p, a + text.length) : p);
    // A cursor left at the end of the words follows them (before the space that sets off what comes after); one put
    // somewhere else stays with its text.
    const follows = dictation.fresh || (ss === se && ss === dictation.end);
    const end = a + text.length - (said && after && !/^\s/.test(after) ? 1 : 0);
    input.value = before + text + after;
    if (follows) input.setSelectionRange(end, end); else input.setSelectionRange(moved(ss), moved(se));
    dictation = { session: dictation.session, start: a, len: text.length, end, fresh: false };
    autoGrow();
    if (follows && !after.trim()) input.scrollTop = input.scrollHeight;   // a long question: the newest words stay in view
  }
  function voiceLevel(x) {
    if (voice.phase !== "listening") return;
    const level = Math.max(0, Math.min(1, Number(x) || 0));
    voiceBtn.style.setProperty("--level", level.toFixed(2));
  }
  /// The box is the student's again (typing, sending, text put in by the app): what is there stays, the microphone
  /// goes off, and nothing more is written.
  function endDictation() {
    const live = voice.phase !== "off" || dictation;
    dictation = null;
    sendAfter = 0;   // typing after Enter: the question is being changed, so it isn't sent by itself
    if (live && voice.phase !== "off") post({ type: "voice", action: "cancel" });
  }
  input.addEventListener("input", endDictation);   // only real typing fires it (not the words written above)
  voiceBtn.addEventListener("mousedown", (e) => e.preventDefault());   // the cursor stays where the words will go
  voiceBtn.onclick = () => {
    if (!state.hasDeck || voice.phase === "finishing") return;
    post({ type: "voice", action: voice.phase === "off" ? "start" : "stop" });
  };
  $("#btn-area").onclick = () => post({ type: "selectArea" });
  $("#area-clear").onclick = () => post({ type: "clearArea" });
  $("#btn-attach").onclick = () => post({ type: "chooseImages" });

  // A short line by the status line for a few seconds ("Only pictures can be attached"); warn color for problems.
  let noteTimer = null;
  function showNote(n) {
    const box = $("#note");
    clearTimeout(noteTimer);
    box.textContent = n && n.text ? String(n.text) : "";
    box.classList.toggle("error", !!(n && n.error));
    noteTimer = setTimeout(() => { box.textContent = ""; box.classList.remove("error"); }, 5000);
  }

  // A paste that reaches the page with pictures on it (the context menu's Paste; ⌘V and Edit › Paste with a picture
  // are taken by the app first): the pictures are read here, like dropped ones. Text pastes as usual.
  document.addEventListener("paste", (e) => {
    const cd = e.clipboardData;
    if (!cd || !state.hasDeck || searchState.open) return;
    if (!Array.from(cd.types || []).includes("Files") || (cd.getData("text/plain") || "").trim()) return;
    const files = Array.from(cd.files || []);
    if (!files.length) return;
    e.preventDefault();
    addPictures(files, "pasted");
  }, true);

  // ---------- dropping pictures on the chat ----------
  const dropLayer = $("#drop-layer");
  const PICTURE_NAME = /\.(png|jpe?g|gif|heic|heif|tiff?|webp|bmp)$/i;
  const MAX_PICTURES = 8;                     // per question, as in the app (ImageAttachments.maxPending)
  const MAX_DROP_BYTES = 40 * 1024 * 1024;
  let dragDepth = 0;   // dragenter/dragleave pairs of nested elements: the overlay stays up until the drag leaves the page
  function carriesFiles(e) { return !!e.dataTransfer && Array.from(e.dataTransfer.types || []).includes("Files"); }
  function showDrop() {
    $("#drop-text").textContent = state.hasDeck ? "Drop screenshots or pictures to attach" : "Open a lecture first";
    dropLayer.classList.toggle("off", !state.hasDeck);
    dropLayer.hidden = false;
  }
  function hideDrop() {
    dragDepth = 0;
    dropLayer.hidden = true;
  }
  // Text dragged into the chat box keeps the browser's own handling; only files are taken here.
  document.addEventListener("dragenter", (e) => {
    if (!carriesFiles(e)) return;
    e.preventDefault();
    dragDepth++;
    showDrop();
  });
  document.addEventListener("dragover", (e) => {
    if (!carriesFiles(e)) return;
    e.preventDefault();   // otherwise WebKit takes the drop and tries to open the file
    e.dataTransfer.dropEffect = "copy";
    if (dropLayer.hidden) showDrop();
  });
  document.addEventListener("dragleave", (e) => {
    if (!carriesFiles(e)) return;
    if (--dragDepth <= 0) hideDrop();
  });
  document.addEventListener("drop", (e) => {
    if (!carriesFiles(e)) return;
    e.preventDefault();
    hideDrop();
    if (state.hasDeck) dropPictures(e.dataTransfer);
  });
  document.addEventListener("dragend", hideDrop);
  // No mouse moves reach the page during a drag: one means a drag that ended without telling the page is over.
  document.addEventListener("mousemove", () => { if (!dropLayer.hidden) hideDrop(); });

  function fileNames(names) {
    const q = names.slice(0, 2).map((n) => "“" + n + "”");
    return names.length <= 2 ? q.join(" and ") : q.join(", ") + " and " + (names.length - 2) + " more";
  }
  function dropPictures(dt) {
    const files = Array.from(dt.files || []);
    // Files promised by the app they come from (a browser, Photos) can't be read here: the app reads the drag.
    if (!files.length) { post({ type: "dropImages" }); return; }
    addPictures(files, false);
  }
  /// Dropped or pasted files: the pictures are read (as many as one question still takes), the rest skipped with a note.
  function addPictures(files, pasted) {
    const pictures = [], skipped = [], large = [];
    for (const f of files) {
      const name = String(f.name || "");
      if (!/^image\//i.test(f.type || "") && !PICTURE_NAME.test(name)) skipped.push(name);
      else if (f.size > MAX_DROP_BYTES) large.push(name);
      else pictures.push(f);
    }
    const room = Math.max(0, MAX_PICTURES - pics().length);
    const notes = [];
    if (skipped.length) notes.push("Only pictures can be attached (skipped " + fileNames(skipped) + ").");
    if (large.length) notes.push(fileNames(large) + (large.length === 1 ? " is" : " are") + " too large to attach.");
    if (pictures.length > room) notes.push("At most " + MAX_PICTURES + " pictures go with one question.");
    if (notes.length) showNote({ text: notes.join(" "), error: true });
    readPictures(pictures.slice(0, room), pasted);
  }
  // One file at a time, in order; the app decodes and scales each. A copied picture has no name of its own
  // (WebKit calls it image.png), so it is a "Pasted image".
  function readPictures(files, pasted) {
    const f = files.shift();
    if (!f) return;
    const name = pasted && /^image\.\w+$/i.test(f.name || "image.png") ? "Pasted image" : f.name;
    const r = new FileReader();
    r.onload = () => {
      if (typeof r.result === "string" && r.result.startsWith("data:")) post({ type: "attachImageData", name, data: r.result });
      readPictures(files, pasted);
    };
    r.onerror = () => {
      showNote({ text: "Couldn’t read “" + name + "”.", error: true });
      readPictures(files, pasted);
    };
    r.readAsDataURL(f);
  }

  // ---------- Reply: ask about part of an answer ----------
  // Select part of a finished answer and a Reply button appears by it; the part goes into the chat box as a quote
  // (formulas as their TeX) for the next question.
  /// The selection, when it starts in a finished answer and ends in the same answer, as the part of the answer it
  /// highlights (see trimmed). A triple-click on the answer's last paragraph, or a drag that overshoots it, ends on the
  /// answer's own Copy row: that counts as the end of the answer.
  function replySelection() {
    const sel = window.getSelection();
    if (!sel || !sel.rangeCount || sel.isCollapsed || !String(sel).trim()) return null;
    let range = sel.getRangeAt(0);
    const up = (n) => n && (n.nodeType === 1 ? n : n.parentElement);
    const body = (n) => { const e = up(n); return e ? e.closest(".msg.assistant > .body") : null; };
    const b = body(range.startContainer);
    if (!b) return null;
    const msg = b.closest(".msg");
    if (!msg || msg.classList.contains("streaming") || !msg.dataset.messageId) return null;
    if (body(range.endContainer) !== b) {
      const e = up(range.endContainer);
      if (!e || e.closest(".msg") !== msg) return null;
      range = range.cloneRange();
      range.setEnd(b, b.childNodes.length);
    }
    range = trimmed(range, b);
    if (!range.toString().trim()) return null;   // it only touches a block or formula: nothing of the answer is highlighted
    return { sel, range, body: b, id: msg.dataset.messageId };
  }
  /// The range without what it only touches: an end at the very start of a node moves out of it, and so does a start at
  /// the very end of one, so a block or formula it touches adds nothing (no stray list marker, no formula that was never
  /// highlighted). A triple-click ends at the first position of the next block or of a formula's hidden MathML; a drag
  /// that stops by a formula ends at the first position of the formula as shown, after the MathML and an empty strut.
  function trimmed(range, body) {
    const r = range.cloneRange();
    // what the reader does not see: the line breaks between blocks, a formula's hidden MathML and its empty struts
    const blank = (n) => n.nodeType === 3 ? !/\S/.test(n.nodeValue)
      : n.nodeType === 1 && (n.classList.contains("katex-mathml") || (n.tagName === "SPAN" && !n.firstChild));
    const atStart = (n, o) => n.nodeType === 3 ? o === 0 : Array.prototype.slice.call(n.childNodes, 0, o).every(blank);
    const atEnd = (n, o) => n.nodeType === 3 ? o === n.length : Array.prototype.slice.call(n.childNodes, o).every(blank);
    while (r.endContainer !== body && body.contains(r.endContainer) && atStart(r.endContainer, r.endOffset)) r.setEndBefore(r.endContainer);
    while (r.startContainer !== body && body.contains(r.startContainer) && atEnd(r.startContainer, r.startOffset)) r.setStartAfter(r.startContainer);
    return r;
  }
  /// The selected part as the reader sees it: one line per block, formulas as $…$ / $$…$$ from KaTeX's TeX annotation,
  /// code as written; visuals and buttons left out.
  function answerText(range) {
    const formula = (k) => {
      const a = k.querySelector('annotation[encoding="application/x-tex"]');
      const t = (a ? a.textContent : k.textContent).trim();
      return k.closest(".katex-display") ? "$$" + t + "$$" : "$" + t + "$";
    };
    let root = range.commonAncestorContainer;
    if (root.nodeType !== 1) root = root.parentElement;
    const inFormula = root && root.closest(".katex");
    if (inFormula) return formula(inFormula);   // a selection inside one formula takes all of it
    let out = "";
    const br = () => {
      if (/(^|\n)(-|\d+\.) $/.test(out)) return;   // a list marker just written: the item's paragraph goes on its line
      out = out.replace(/[ \t]+$/, "");
      if (out && !out.endsWith("\n")) out += "\n";
    };
    const walk = (node) => {
      for (let ch = node.firstChild; ch; ch = ch.nextSibling) {
        if (!range.intersectsNode(ch)) continue;
        if (ch.nodeType === 3) {
          let t = ch.nodeValue;
          if (ch === range.endContainer) t = t.slice(0, range.endOffset);
          if (ch === range.startContainer) t = t.slice(range.startOffset);
          out += ch.parentElement.closest("pre") ? t : t.replace(/\s+/g, " ");
          continue;
        }
        if (ch.nodeType !== 1) continue;
        const tag = ch.tagName.toUpperCase();
        if (tag === "BR") { out += "\n"; continue; }
        if (ch.classList.contains("katex")) {
          const display = !!ch.closest(".katex-display");
          if (display) br();
          out += formula(ch);
          if (display) br();
          continue;
        }
        if (ch.classList.contains("slide-ref")) { out += ch.textContent; continue; }
        if (/^(SCRIPT|STYLE|IFRAME|SVG|CANVAS|IMG|BUTTON)$/.test(tag) || ch.classList.contains("visual")) continue;
        const block = /^(P|DIV|LI|UL|OL|PRE|H[1-6]|TABLE|TR|BLOCKQUOTE)$/.test(tag);
        if (block) br();
        if (tag === "LI") out += ch.parentElement && ch.parentElement.tagName === "OL"
          ? (Array.prototype.indexOf.call(ch.parentElement.children, ch) + (Number(ch.parentElement.getAttribute("start")) || 1)) + ". " : "- ";
        if ((tag === "TD" || tag === "TH") && ch.previousElementSibling) out += " | ";
        walk(ch);
        if (block) br();
      }
    };
    walk(root);
    return out.replace(/[ \t]+\n/g, "\n").replace(/\n{3,}/g, "\n\n").trim().slice(0, 8000);
  }
  function hideReply() { replyBtn.hidden = true; }
  /// Below the end of the selection (the right end of its lowest line), inside the conversation; hidden while that
  /// line is scrolled out of view.
  function placeReply() {
    const s = replySelection();
    if (!s) { hideReply(); return; }
    const rects = Array.from(s.range.getClientRects()).filter((r) => r.width > 0.5 && r.height > 0.5);
    if (!rects.length) { hideReply(); return; }
    let last = rects[0];
    for (const r of rects) if (r.bottom > last.bottom + 1 || (Math.abs(r.bottom - last.bottom) <= 1 && r.right > last.right)) last = r;
    const lr = log.getBoundingClientRect();
    replyBtn.hidden = false;
    replyBtn.style.visibility = last.bottom < lr.top || last.top > lr.bottom ? "hidden" : "";
    const w = replyBtn.offsetWidth, h = replyBtn.offsetHeight;
    let y = last.bottom + 6;
    if (y + h > lr.bottom - 4) y = last.top - h - 6;
    replyBtn.style.left = Math.round(Math.max(lr.left + 6, Math.min(last.right - w + 10, lr.right - w - 6))) + "px";
    replyBtn.style.top = Math.round(Math.max(lr.top + 4, y)) + "px";
  }
  // A triple-click selects a paragraph as WebKit sees it, which a line break, a nested list or a display formula also
  // ends, but WebKit stops it at a formula's hidden MathML. An end it left at a formula moves on to the end of that
  // paragraph, within its P (or list item, heading, cell), and the highlight follows, so it shows what Reply quotes.
  const BLOCK = /^(P|DIV|LI|UL|OL|PRE|H[1-6]|TABLE|THEAD|TBODY|TR|TD|TH|BLOCKQUOTE|DL|DT|DD)$/;
  function paragraphOf(node, body) {
    for (let e = node.parentElement; e && e !== body; e = e.parentElement)
      if (BLOCK.test(e.tagName)) return /^(P|LI|H[1-6]|TD|TH|DT|DD)$/.test(e.tagName) ? e : null;
    return null;
  }
  function wholeParagraphs() {
    const s = replySelection();
    if (!s) return;
    const raw = s.sel.getRangeAt(0), r = s.range, texts = [];
    const walker = document.createTreeWalker(s.body, NodeFilter.SHOW_TEXT);
    for (let t = walker.nextNode(); t; t = walker.nextNode()) if (/\S/.test(t.nodeValue) && r.intersectsNode(t)) texts.push(t);
    if (!texts.length) return;
    const first = paragraphOf(texts[0], s.body), last = paragraphOf(texts[texts.length - 1], s.body);
    const atFormula = (n) => { const e = n.nodeType === 1 ? n : n.parentElement; return !!(e && e.closest(".katex")); };
    // what ends WebKit's paragraph inside a P or list item: a line break, a nested block, a display formula
    const ends = (n) => n.nodeType === 1 && (BLOCK.test(n.tagName) || n.tagName === "BR" || n.classList.contains("katex-display"));
    // The nearest of those before (back) or after text t in p, also a line break inside bold or a link; or the display
    // formula t is in (inside: its line is the formula itself).
    const lineEnd = (t, p, back) => {
      const step = (n) => back ? n.previousSibling : n.nextSibling;
      for (let n = t; n !== p; n = n.parentNode) {
        if (n !== t && ends(n)) return { node: n, inside: true };
        for (let sib = step(n); sib; sib = step(sib)) {
          if (ends(sib)) return { node: sib };
          const brs = sib.nodeType === 1 ? sib.querySelectorAll("br") : [];
          if (brs.length) return { node: brs[back ? brs.length - 1 : 0] };
        }
      }
      return null;
    };
    if (first && atFormula(raw.startContainer) && r.comparePoint(first, 0) < 0) {
      const e = lineEnd(texts[0], first, true);   // back to the start of the first text's line
      if (!e) r.setStart(first, 0); else if (e.inside) r.setStartBefore(e.node); else r.setStartAfter(e.node);
    }
    if (last && atFormula(raw.endContainer) && r.comparePoint(last, last.childNodes.length) > 0) {
      const e = lineEnd(texts[texts.length - 1], last, false);   // on to the end of the last text's line
      if (!e) r.setEnd(last, last.childNodes.length); else if (e.inside) r.setEndAfter(e.node); else r.setEndBefore(e.node);
    }
    s.sel.removeAllRanges();
    s.sel.addRange(r);
  }
  // After the selection settles (double and triple clicks too).
  document.addEventListener("mouseup", (e) => {
    if (e.target === replyBtn) return;
    const paragraphs = e.detail >= 3;
    setTimeout(() => { if (paragraphs) wholeParagraphs(); placeReply(); }, 0);
  });
  document.addEventListener("keyup", (e) => { if (e.shiftKey) setTimeout(placeReply, 0); });
  document.addEventListener("selectionchange", () => { if (!replyBtn.hidden) placeReply(); });
  document.addEventListener("keydown", (e) => { if (e.key === "Escape") hideReply(); }, true);
  document.addEventListener("mousedown", (e) => { if (e.target !== replyBtn) hideReply(); }, true);
  log.addEventListener("scroll", () => { if (!replyBtn.hidden) placeReply(); }, { passive: true });
  window.addEventListener("resize", () => { if (!replyBtn.hidden) placeReply(); });
  replyBtn.addEventListener("mousedown", (e) => e.preventDefault());   // keeps the selection until the click
  replyBtn.onclick = () => {
    const s = replySelection();
    hideReply();
    if (!s || !state.hasDeck) return;
    const text = answerText(s.range);
    if (!text) return;
    post({ type: "quoteReply", messageID: s.id, text });
    s.sel.removeAllRanges();
    input.focus();
  };

  for (const b of document.querySelectorAll("#viewseg button"))
    b.onclick = () => { viewAll = b.dataset.v === "all"; renderAll(); };
  $("#btn-new").onclick = () => post({ type: "newChat" });
  $("#btn-history").onclick = () => {
    if (pop && pop.kind === "history") { closePop(); return; }
    closePop();
    pop = { kind: "history" };
    renderHistoryPop();
  };
  for (const b of document.querySelectorAll("#providers button"))
    b.onclick = () => {
      state.provider = b.dataset.p;
      renderHeader();
      post({ type: "setProvider", provider: b.dataset.p });
    };

  window.addEventListener("message", (e) => {
    const d = e.data;
    if (!d || typeof d !== "object" || !d.clFrame) return;
    const stick = nearBottom();
    for (const f of document.querySelectorAll("iframe[data-fid]")) {
      if (f.dataset.fid === d.clFrame) f.style.height = Math.min(Math.max(d.h, 60), 900) + "px";
    }
    if (stick) toBottom();
  });

  renderAll();
  post({ type: "ready" });
})();
